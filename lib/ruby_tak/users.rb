# frozen_string_literal: true

require "json"
require "openssl"
require "securerandom"

module RubyTAK
  # Accounts for both the CoT port and the HTTPS APIs. The file is read on every
  # call, so changes made with `ruby_tak user` apply without a restart.
  module Users
    class InvalidUser < RubyTAK::Error; end

    DEFAULT_GROUP = "__ANON__" # the name TAK Server uses for its default group
    ADMIN_GROUP = "admin" # may use the web UI
    USERNAME = /\A[\w.@-]{1,64}\z/ # also a certificate CN, which allows 64 characters
    LOGINS = Logins.new
    PBKDF2_ITERATIONS = 210_000 # recommended by OWASP for SHA-512
    # Compared for unknown usernames, so that they take as long as known ones
    NO_USER = { "salt" => "00" * 16, "hash" => "00" * 32 }.freeze

    def authenticate?(username, password)
      return false if username.nil? || password.nil?

      user = all[username]
      credentials = user || NO_USER
      matches = OpenSSL.fixed_length_secure_compare(digest(password, credentials["salt"]), credentials["hash"])
      matches && !user.nil?
    end

    # Like authenticate?, for requests from the network
    def login?(username, password, address)
      return false if username.nil? || password.nil?

      LOGINS.check(address, username, password, all.dig(username, "hash")) { authenticate?(username, password) }
    end

    # Certificates only count while the account they were issued to exists. One with
    # the same name that is added later doesn't inherit them.
    def record_certificate(username, serial, expires_at)
      change(username) do |user|
        certificates = (user["certificates"] || {}).merge(serial.to_s => expires_at.to_i) #: Hash[String, Integer]
        { "certificates" => certificates.select { |_, expiry| expiry > Time.now.to_i } }
      end
    end

    def revoke_certificates(username)
      change(username) { { "certificates" => {} } }
    end

    # Identifies the password that a user has now
    def password_credential(username)
      all.dig(username, "hash")
    end

    # Whether what a client logged in with still works, given the user's entry
    def valid_credential?(user, credential)
      user["hash"] == credential || user["certificates"]&.key?(credential) || false
    end

    def certificate?(username, serial)
      all.dig(username, "certificates")&.key?(serial.to_s) || false
    end

    def exist?(username)
      all.key?(username)
    end

    def groups(username)
      all.dig(username, "groups") || [DEFAULT_GROUP]
    end

    def admin?(username)
      all.dig(username, "groups")&.include?(ADMIN_GROUP) || false
    end

    # The first user becomes an admin, or nobody could use the web UI
    def add(username, password, groups: [])
      raise InvalidUser, "Username must be 1 to 64 letters, digits or _ . @ -" unless USERNAME.match?(username.to_s)

      credentials = credentials(password)
      groups = normalize(groups)
      edit do |users|
        raise InvalidUser, "User '#{username}' already exists" if users.key?(username)

        groups |= [ADMIN_GROUP] if users.empty?
        users.merge(username.to_s => { **credentials, "groups" => groups })
      end
    end

    def change_password(username, password)
      changes = credentials(password)
      change(username) { changes }
    end

    def change_groups(username, groups)
      change(username) { { "groups" => normalize(groups) } }
    end

    def remove(username)
      edit do |users|
        raise InvalidUser, "User '#{username}' does not exist" unless users.key?(username)

        users.except(username)
      end
    end

    def all
      path = RubyTAK.configuration.users_path
      path.exist? ? JSON.parse(path.read(encoding: Encoding::UTF_8)) : {}
    rescue JSON::ParserError => e
      raise InvalidUser, "#{path} is not valid: #{e.message}"
    end

    # Merges the changes that the block returns into a user
    def change(username)
      edit do |users|
        user = users.fetch(username.to_s) { raise InvalidUser, "User '#{username}' does not exist" }
        users.merge(username.to_s => user.merge(yield(user)))
      end
    end

    # Saves the users that the block returns. The lock keeps the server and
    # `ruby_tak user` from undoing each other's changes.
    def edit
      path = RubyTAK.configuration.users_path
      File.open("#{path}.lock", File::RDWR | File::CREAT, 0o600) do |lock|
        lock.flock(File::LOCK_EX)
        SecureFile.write(path, JSON.pretty_generate(yield(all)))
      end
    end

    def credentials(password)
      raise InvalidUser, "Password must not be empty" if password.nil? || password.empty?

      salt = SecureRandom.hex(16)
      { "salt" => salt, "hash" => digest(password, salt) }
    end

    # Not scrypt: it needs 16 MB per login, which malloc keeps for each client thread
    def digest(password, salt)
      OpenSSL::KDF.pbkdf2_hmac(password, salt: [salt].pack("H*"), iterations: PBKDF2_ITERATIONS, length: 32, hash: "SHA512")
                  .unpack1("H*").to_s
    end

    def normalize(groups)
      groups.empty? ? [DEFAULT_GROUP] : groups.uniq
    end

    module_function :authenticate?, :login?, :record_certificate, :revoke_certificates, :password_credential,
                    :valid_credential?, :certificate?, :exist?, :groups, :admin?, :add, :change_password,
                    :change_groups, :remove, :all, :change, :edit, :credentials, :digest, :normalize
  end
end
