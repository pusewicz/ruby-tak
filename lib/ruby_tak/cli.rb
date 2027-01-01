# frozen_string_literal: true

require "optparse"

module RubyTAK
  class CLI
    USER_USAGE = "Usage: ruby_tak user <add|password|groups|revoke|remove> USERNAME [GROUP...] | user list"
    PACKAGE_USAGE = "Usage: ruby_tak package remove HASH | package list"

    def run(args = ARGV)
      options = {} #: Hash[Symbol, Integer]
      hosts = [] #: Array[String]
      force = false

      subcommands = {
        "server" => OptionParser.new do |opts|
          opts.banner = "Usage: ruby_tak server [options]"

          opts.on("-p", "--port PORT", Integer, "Port to listen on") do |port|
            options[:port] = port
          end

          opts.on("--protobuf", "Offer clients the more compact TAK Protocol version 1 (experimental)") do
            RubyTAK.configuration.protobuf = true
          end
        end,
        "certificate" => OptionParser.new do |opts|
          opts.banner = "Usage: ruby_tak certificate <ca|server> [options]"

          opts.on("--force", "Replace the server certificate if there is one") { force = true }
          opts.on("--host HOST", "Another name or address that clients use for the server (can be repeated)") { |host| hosts << host }
        end,
        "user" => OptionParser.new do |opts|
          opts.banner = USER_USAGE
        end,
        "package" => OptionParser.new do |opts|
          opts.banner = PACKAGE_USAGE
        end
      }

      global = OptionParser.new do |opts|
        opts.banner = "Usage: ruby_tak [options]"

        opts.on("-v", "--version", "Print version") do
          puts RubyTAK::VERSION
          exit
        end

        opts.on("-h", "--help", "Print help") do
          puts opts

          puts "\nSubcommands:"
          subcommands.each do |name, subcommand|
            puts "  #{name}\t#{subcommand.banner}"
          end

          exit
        end
      end

      args.unshift("-h") if args.empty?

      global.order!(args)
      command = args.shift

      unless subcommands.key?(command)
        puts "Error: Unknown command '#{command}'\n\n"
        puts global
        puts "\nSubcommands:"
        subcommands.each do |name, subcommand|
          puts "  #{name}\t#{subcommand.banner}"
        end
        exit 1
      end

      # Options of this command may come after its argument
      command == "certificate" ? subcommands[command].permute!(args) : subcommands[command].order!(args)

      case command
      when "server"
        RubyTAK.configuration.cot_ssl_port = options[:port] if options[:port]
        # systemd and containers stop services with SIGTERM. Treat it like Ctrl-C.
        Signal.trap("TERM") { raise Interrupt }
        create_missing_certificates
        RubyTAK::Server.start
      when "user"
        manage_users(*args)
      when "package"
        manage_packages(*args)
      when "certificate"
        cert_type = args.shift
        case cert_type
        when "ca"
          raise Error, "--force and --host are for the server certificate. Replacing the CA cuts off every client." if force || hosts.any?

          generate_ca_certificate
        when "server"
          generate_server_certificate(hosts, force: force)
        else
          puts "Error: Unknown certificate type '#{cert_type}'"
          puts "Usage: ruby_tak certificate <ca|server>"
          exit 1
        end
      end
    rescue OptionParser::ParseError, RubyTAK::Error, Configuration::ArgumentError, Errno::EADDRINUSE, Errno::EACCES => e
      puts "Error: #{e.message}"
      exit 1
    end

    private

    # Only on the first start. If just some are missing, someone has to decide what to do.
    def create_missing_certificates
      config = RubyTAK.configuration
      return if [config.ca_key_path, config.ca_crt_path, config.server_key_path, config.server_crt_path].any?(&:exist?)

      generate_ca_certificate
      generate_server_certificate([], force: false)
    end

    def manage_users(action = nil, username = nil, *groups)
      return list_users if action == "list"

      if username.nil? || !%w[add password groups revoke remove].include?(action)
        puts USER_USAGE
        exit 1
      end

      case action
      when "add" then Users.add(username, read_password, groups: groups)
      when "password" then Users.change_password(username, read_password)
      when "groups" then Users.change_groups(username, groups)
      when "revoke" then Users.revoke_certificates(username)
      when "remove" then Users.remove(username)
      end
      puts "Done. A running server applies this within a few seconds."
      puts "Anyone who knows the password can still get a new certificate. Change it if it was stored on a lost device." if action == "revoke"
    end

    def manage_packages(action = nil, hash = nil, *)
      packages = DataPackages.new
      case [action, hash]
      in ["list", nil]
        packages.all.each { puts it.values_at("hash", "size", "submitter", "submitted_at", "name").join("\t") }
      in ["remove", String]
        raise Error, "There is no package #{hash}" unless packages.remove(hash)

        puts "Done."
      else
        puts PACKAGE_USAGE
        exit 1
      end
    end

    def list_users
      Users.all.each { |name, user| puts "#{name}\t#{user["groups"].join(", ")}" }
    end

    def read_password
      require "io/console"
      $stdin.tty? ? $stdin.getpass("Password: ") : $stdin.gets&.chomp
    end

    def generate_ca_certificate
      require "openssl"

      config = RubyTAK.configuration
      ca_key_path = config.ca_key_path
      ca_crt_path = config.ca_crt_path

      if ca_key_path.exist? && ca_crt_path.exist?
        puts "CA certificate already exists at:"
        puts "  Key: #{ca_key_path}"
        puts "  Certificate: #{ca_crt_path}"
        puts "\nSkipping generation. Delete existing files to regenerate."
        return
      end

      puts "Generating CA certificate..."

      # Generate RSA key (2048-bit for TAK compatibility)
      key = OpenSSL::PKey::RSA.new(2048)

      # Create certificate
      cert = OpenSSL::X509::Certificate.new
      cert.version = 2
      # The macOS keychain identifies certificates by issuer and serial, and won't
      # add a regenerated CA next to an old one unless the serial differs
      cert.serial = OpenSSL::BN.rand(64).to_i
      cert.subject = OpenSSL::X509::Name.parse("/CN=RubyTAK CA/O=RubyTAK/C=US")
      cert.issuer = cert.subject # self-signed
      cert.public_key = key.public_key
      cert.not_before = Time.now
      cert.not_after = Time.now + (3652 * 24 * 60 * 60) # 10 years

      # Add extensions for CA
      ef = OpenSSL::X509::ExtensionFactory.new
      ef.subject_certificate = cert
      ef.issuer_certificate = cert
      cert.add_extension(ef.create_extension("basicConstraints", "CA:TRUE", true))
      cert.add_extension(ef.create_extension("keyUsage", "keyCertSign,cRLSign", true))
      cert.add_extension(ef.create_extension("subjectKeyIdentifier", "hash", false))
      cert.add_extension(ef.create_extension("authorityKeyIdentifier", "keyid:always", false))

      # Sign certificate
      cert.sign(key, OpenSSL::Digest.new("SHA256"))

      # Save PEM files
      SecureFile.write(ca_key_path, key.to_pem)
      File.write(ca_crt_path, cert.to_pem)

      puts "CA certificate generated successfully:"
      puts "  Key: #{ca_key_path}"
      puts "  Certificate: #{ca_crt_path}"
    end

    def generate_server_certificate(hosts, force:)
      require "openssl"

      config = RubyTAK.configuration
      ca_key_path = config.ca_key_path
      ca_crt_path = config.ca_crt_path
      server_key_path = config.server_key_path
      server_crt_path = config.server_crt_path

      # Verify CA exists
      unless ca_key_path.exist? && ca_crt_path.exist?
        puts "Error: CA certificate not found. Generate CA first with:"
        puts "  ruby_tak certificate ca"
        exit 1
      end

      if server_key_path.exist? && server_crt_path.exist? && !force
        puts "Server certificate already exists at:"
        puts "  Key: #{server_key_path}"
        puts "  Certificate: #{server_crt_path}"
        puts "\nSkipping generation. Use --force to replace it."
        return
      end

      san = ServerCertificate.subject_alt_name(hosts)
      puts "Generating server certificate..."

      # Load CA certificate and key
      ca_key = OpenSSL::PKey::RSA.new(File.read(ca_key_path))
      ca_cert = OpenSSL::X509::Certificate.new(File.read(ca_crt_path))

      # Generate RSA key (2048-bit for TAK compatibility)
      server_key = OpenSSL::PKey::RSA.new(2048)

      # Create certificate
      server_cert = OpenSSL::X509::Certificate.new
      server_cert.version = 2
      server_cert.serial = OpenSSL::BN.rand(64).to_i # Random 64-bit serial
      server_cert.subject = OpenSSL::X509::Name.parse("/CN=#{config.hostname}/O=RubyTAK/C=US")
      server_cert.issuer = ca_cert.subject
      server_cert.public_key = server_key.public_key
      server_cert.not_before = Time.now
      server_cert.not_after = Time.now + (365 * 24 * 60 * 60 * 2) # 2 years (730 days)

      # Add extensions for server certificate
      ef = OpenSSL::X509::ExtensionFactory.new
      ef.subject_certificate = server_cert
      ef.issuer_certificate = ca_cert
      server_cert.add_extension(ef.create_extension("basicConstraints", "CA:FALSE", true))
      server_cert.add_extension(ef.create_extension("keyUsage", "digitalSignature,keyEncipherment", true))
      server_cert.add_extension(
        ef.create_extension("extendedKeyUsage", "serverAuth,clientAuth", false)
      )
      server_cert.add_extension(ef.create_extension("subjectKeyIdentifier", "hash", false))
      server_cert.add_extension(ef.create_extension("authorityKeyIdentifier", "keyid:always", false))
      server_cert.add_extension(
        ef.create_extension("subjectAltName", san, false)
      )

      # Sign certificate with CA
      server_cert.sign(ca_key, OpenSSL::Digest.new("SHA256"))

      # Save PEM files
      SecureFile.write(server_key_path, server_key.to_pem)
      File.write(server_crt_path, server_cert.to_pem)

      puts "Server certificate generated successfully:"
      puts "  Key: #{server_key_path}"
      puts "  Certificate: #{server_crt_path}"
      puts "  Valid for: #{san}"
      puts "Restart the server if it is running."
    end
  end
end
