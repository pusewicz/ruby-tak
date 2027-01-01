# frozen_string_literal: true

require "test_helper"

class CLITest < Minitest::Test
  def setup
    @cli = RubyTAK::CLI.new
    RubyTAK.instance_variable_set(:@configuration, RubyTAK::Configuration.new)
    # Keeps `server` from creating certificates that change how other tests behave
    @cli.define_singleton_method(:create_missing_certificates) { nil }
  end

  def test_port_option_sets_configuration
    # Mock Server.start to avoid actually starting the server
    RubyTAK::Server.stub :start, nil do
      @cli.run(["server", "--port", "9999"])

      assert_equal 9999, RubyTAK.configuration.cot_ssl_port
    end
  end

  def test_port_option_short_form
    RubyTAK::Server.stub :start, nil do
      @cli.run(["server", "-p", "7777"])

      assert_equal 7777, RubyTAK.configuration.cot_ssl_port
    end
  end

  def test_protobuf_option
    refute RubyTAK.configuration.protobuf
    RubyTAK::Server.stub(:start, nil) { @cli.run(%w[server --protobuf]) }

    assert RubyTAK.configuration.protobuf
  end

  def test_port_out_of_range_shows_an_error
    output = capture_io { assert_raises(SystemExit) { @cli.run(%w[server --port 70000]) } }.first

    assert_match(/Error: .*between 1 and 65535/, output)
  end

  def test_port_option_validates_integer
    RubyTAK::Server.stub :start, nil do
      output = capture_io { assert_raises(SystemExit) { @cli.run(%w[server --port invalid]) } }.first

      assert_match(/Error: invalid argument: --port invalid/, output)
    end
  end

  def test_server_without_port_uses_default
    RubyTAK::Server.stub :start, nil do
      @cli.run(["server"])

      assert_equal 8089, RubyTAK.configuration.cot_ssl_port
    end
  end

  def test_certificate_ca_generates_files
    Dir.mktmpdir do |tmpdir|
      config = RubyTAK.configuration
      config.stub :certs_dir, Pathname.new(tmpdir) do
        ca_key_path = Pathname.new(tmpdir).join(config.ca_key)
        ca_crt_path = Pathname.new(tmpdir).join(config.ca_crt)

        capture_io do
          @cli.run(%w[certificate ca])
        end

        assert_predicate ca_key_path, :exist?, "CA key file should exist"
        assert_predicate ca_crt_path, :exist?, "CA certificate file should exist"

        # Verify key permissions
        assert_equal 0o100600, ca_key_path.stat.mode
      end
    end
  end

  def test_certificate_ca_generates_valid_x509
    Dir.mktmpdir do |tmpdir|
      config = RubyTAK.configuration
      config.stub :certs_dir, Pathname.new(tmpdir) do
        ca_crt_path = Pathname.new(tmpdir).join(config.ca_crt)

        capture_io do
          @cli.run(%w[certificate ca])
        end

        # Verify certificate is valid X.509
        cert = OpenSSL::X509::Certificate.new(File.read(ca_crt_path))

        assert_in_delta 3652, (cert.not_after - cert.not_before) / 86_400
        assert_equal "RubyTAK CA", cert.subject.to_a.find { |attr| attr[0] == "CN" }[1]
      end
    end
  end

  def test_certificate_ca_skips_if_exists
    Dir.mktmpdir do |tmpdir|
      config = RubyTAK.configuration
      config.stub :certs_dir, Pathname.new(tmpdir) do
        # Generate once
        capture_io { @cli.run(%w[certificate ca]) }

        # Try to generate again
        output = capture_io do
          @cli.run(%w[certificate ca])
        end

        assert_match(/already exists/, output[0])
        assert_match(/Skipping generation/, output[0])
      end
    end
  end

  def test_certificate_invalid_type_shows_error
    error = nil
    output = capture_io do
      error = assert_raises(SystemExit) do
        @cli.run(%w[certificate invalid])
      end
    end

    assert_equal 1, error.status
    assert_match(/Unknown certificate type 'invalid'/, output[0])
  end

  def test_certificate_server_requires_ca
    Dir.mktmpdir do |tmpdir|
      config = RubyTAK.configuration
      config.stub :certs_dir, Pathname.new(tmpdir) do
        error = nil
        output = capture_io do
          error = assert_raises(SystemExit) do
            @cli.run(%w[certificate server])
          end
        end

        assert_equal 1, error.status
        assert_match(/CA certificate not found/, output[0])
      end
    end
  end

  def test_certificate_server_generates_files
    Dir.mktmpdir do |tmpdir|
      config = RubyTAK.configuration
      config.stub :certs_dir, Pathname.new(tmpdir) do
        # Generate CA first
        capture_io { @cli.run(%w[certificate ca]) }

        server_key_path = Pathname.new(tmpdir).join(config.server_key)
        server_crt_path = Pathname.new(tmpdir).join(config.server_crt)

        capture_io do
          @cli.run(%w[certificate server])
        end

        assert_predicate server_key_path, :exist?
        assert_predicate server_crt_path, :exist?
        assert_equal 0o100600, server_key_path.stat.mode
      end
    end
  end

  def test_certificate_server_generates_valid_x509
    Dir.mktmpdir do |tmpdir|
      config = RubyTAK.configuration
      config.stub :certs_dir, Pathname.new(tmpdir) do
        # Generate CA first
        capture_io { @cli.run(%w[certificate ca]) }

        server_crt_path = Pathname.new(tmpdir).join(config.server_crt)

        capture_io do
          @cli.run(%w[certificate server])
        end

        # Verify certificate is valid X.509
        cert = OpenSSL::X509::Certificate.new(File.read(server_crt_path))

        assert_equal config.hostname, cert.subject.to_a.find { |attr| attr[0] == "CN" }[1]
      end
    end
  end

  def test_certificate_server_signed_by_ca
    Dir.mktmpdir do |tmpdir|
      config = RubyTAK.configuration
      config.stub :certs_dir, Pathname.new(tmpdir) do
        # Generate CA first
        capture_io { @cli.run(%w[certificate ca]) }

        ca_crt_path = Pathname.new(tmpdir).join(config.ca_crt)
        server_crt_path = Pathname.new(tmpdir).join(config.server_crt)

        capture_io do
          @cli.run(%w[certificate server])
        end

        # Verify certificate chain
        ca_cert = OpenSSL::X509::Certificate.new(File.read(ca_crt_path))
        server_cert = OpenSSL::X509::Certificate.new(File.read(server_crt_path))

        assert_equal ca_cert.subject.to_s, server_cert.issuer.to_s
      end
    end
  end

  def test_certificate_server_includes_local_ips_in_san
    Dir.mktmpdir do |tmpdir|
      config = RubyTAK.configuration
      config.stub :certs_dir, Pathname.new(tmpdir) do
        capture_io { @cli.run(%w[certificate ca]) }

        fake_ip = Addrinfo.ip("203.0.113.10")
        Socket.stub :ip_address_list, [fake_ip] do
          capture_io { @cli.run(%w[certificate server]) }
        end

        server_crt_path = Pathname.new(tmpdir).join(config.server_crt)
        cert = OpenSSL::X509::Certificate.new(File.read(server_crt_path))
        san_extension = cert.extensions.find { |ext| ext.oid == "subjectAltName" }

        assert_includes san_extension.value, "203.0.113.10"
      end
    end
  end

  def test_certificate_server_skips_if_exists
    Dir.mktmpdir do |tmpdir|
      config = RubyTAK.configuration
      config.stub :certs_dir, Pathname.new(tmpdir) do
        # Generate CA first
        capture_io { @cli.run(%w[certificate ca]) }

        # Generate once
        capture_io { @cli.run(%w[certificate server]) }

        # Try to generate again
        output = capture_io do
          @cli.run(%w[certificate server])
        end

        assert_match(/already exists/, output[0])
      end
    end
  end

  def with_certificates
    Dir.mktmpdir do |tmpdir|
      config = RubyTAK.configuration
      config.stub :certs_dir, Pathname.new(tmpdir) do
        capture_io { @cli.run(%w[certificate ca]) }
        capture_io { @cli.run(%w[certificate server]) }
        yield config
      end
    end
  end

  def test_certificate_server_can_be_replaced_with_more_hosts
    with_certificates do |config|
      old = config.server_crt_path.read
      output = capture_io { @cli.run(%w[certificate server --force --host tak.example.com --host 198.51.100.7]) }.first
      certificate = OpenSSL::X509::Certificate.new(config.server_crt_path.read)

      refute_equal old, certificate.to_pem
      assert_match(/DNS:tak.example.com.*IP Address:198.51.100.7/, certificate.extensions.find { it.oid == "subjectAltName" }.value)
      assert_match(/Restart the server/, output)
    end
  end

  def test_certificate_options_are_checked
    with_certificates do |config|
      old = config.server_crt_path.read
      output = capture_io do
        assert_raises(SystemExit) { @cli.run(["certificate", "server", "--force", "--host", "a,DNS:b"]) }
        assert_raises(SystemExit) { @cli.run(%w[certificate ca --force]) }
      end.first

      assert_match(/Not a host name or address: a,DNS:b.*cuts off every client/m, output)
      assert_equal old, config.server_crt_path.read
    end
  end

  def with_packages
    Dir.mktmpdir do |dir|
      RubyTAK.configuration.stub(:data_package_dir, Pathname.new(dir)) { yield RubyTAK::DataPackages.new }
    end
  end

  def test_package_list_and_remove
    with_packages do |packages|
      hash = packages.add("x", submitter: "alice", groups: [], name: "a.zip")["hash"]

      assert_match(/^#{hash}\t1\talice\t.*\ta.zip$/, capture_io { @cli.run(%w[package list]) }.first)
      capture_io { @cli.run(["package", "remove", hash]) }

      assert_empty packages.all
    end
  end

  def test_user_revoke
    RubyTAK::Users.add("gone", "pw")
    RubyTAK::Users.record_certificate("gone", 7, Time.now + 60)
    output = capture_io { @cli.run(%w[user revoke gone]) }.first

    refute RubyTAK::Users.certificate?("gone", 7)
    assert_match(/Change it/, output)
  ensure
    RubyTAK::Users.remove("gone")
  end

  def test_package_errors
    with_packages do
      output = capture_io do
        assert_raises(SystemExit) { @cli.run(%w[package remove ../users]) }
        assert_raises(SystemExit) { @cli.run(%w[package remove]) }
      end.first

      assert_match(%r{There is no package ../users.*Usage}m, output)
    end
  end

  def test_version_option_prints_version_and_exits
    output = capture_io do
      assert_raises(SystemExit) { @cli.run(["-v"]) }
    end

    assert_match(RubyTAK::VERSION, output[0])
  end

  def test_help_option_prints_usage_and_exits
    output = capture_io do
      assert_raises(SystemExit) { @cli.run(["-h"]) }
    end

    assert_match(/Usage: ruby_tak/, output[0])
    assert_match(/Subcommands:/, output[0])
    assert_match(/server/, output[0])
  end

  def test_invalid_command_shows_error_and_exits
    error = nil

    capture_io do
      error = assert_raises(SystemExit) do
        @cli.run(["invalid_command"])
      end
    end

    assert_equal 1, error.status
  end

  def test_invalid_command_shows_help_message
    output = capture_io do
      assert_raises(SystemExit) do
        @cli.run(["invalid_command"])
      end
    end

    assert_match(/Error: Unknown command 'invalid_command'/, output[0])
    assert_match(/Usage: ruby_tak/, output[0])
    assert_match(/Subcommands:/, output[0])
    assert_match(/server/, output[0])
  end

  def run_user(*args, input: nil)
    stdin = $stdin
    $stdin = StringIO.new(input.to_s)
    capture_io { @cli.run(["user", *args]) }.first
  ensure
    $stdin = stdin
  end

  def with_users_file(&)
    Dir.mktmpdir { |dir| RubyTAK.configuration.stub(:users_path, Pathname.new(dir).join("users.json"), &) }
  end

  def test_user_add_and_list
    with_users_file do
      run_user("add", "alice", "Red", "Blue", input: "s3cret\n")

      assert RubyTAK::Users.authenticate?("alice", "s3cret")
      assert_equal "alice\tRed, Blue, admin\n", run_user("list")
    end
  end

  def test_user_password_groups_and_remove
    with_users_file do
      run_user("add", "alice", input: "old\n")
      run_user("password", "alice", input: "new\n")
      run_user("groups", "alice", "Red")

      assert RubyTAK::Users.authenticate?("alice", "new")
      assert_equal %w[Red], RubyTAK::Users.groups("alice")
      run_user("remove", "alice")

      refute RubyTAK::Users.exist?("alice")
    end
  end

  def test_user_add_prompts_without_echo_on_a_terminal
    terminal = Minitest::Mock.new
    terminal.expect(:tty?, true)
    terminal.expect(:getpass, "s3cret", ["Password: "])
    stdin = $stdin
    $stdin = terminal
    with_users_file do
      capture_io { @cli.run(%w[user add alice]) }

      assert RubyTAK::Users.authenticate?("alice", "s3cret")
    end
  ensure
    $stdin = stdin
  end

  def test_user_errors_exit_with_a_message
    [%w[remove nobody], %w[add], %w[bogus alice]].each do |args|
      output = capture_io { assert_raises(SystemExit) { @cli.run(["user", *args]) } }.first

      assert_match(/does not exist|Usage/, output)
    end
  end

  def test_server_errors_exit_with_a_message
    RubyTAK::Server.stub :start, -> { raise Errno::EADDRINUSE } do
      output = capture_io { assert_raises(SystemExit) { @cli.run(%w[server]) } }.first

      assert_match(/Error: Address already in use/, output)
    end
  end

  def test_first_server_start_creates_the_certificates
    Dir.mktmpdir do |dir|
      RubyTAK.configuration.stub :certs_dir, Pathname.new(dir) do
        RubyTAK::Server.stub(:start, nil) { capture_io { RubyTAK::CLI.new.run(%w[server]) } }

        assert_equal 4, Dir.children(dir).size
      end
    end
  end

  def test_server_start_leaves_an_incomplete_set_of_certificates_alone
    Dir.mktmpdir do |dir|
      RubyTAK.configuration.stub :certs_dir, Pathname.new(dir) do
        RubyTAK.configuration.ca_crt_path.write("mine")
        RubyTAK::Server.stub(:start, nil) { capture_io { RubyTAK::CLI.new.run(%w[server]) } }

        assert_equal [RubyTAK.configuration.ca_crt], Dir.children(dir)
      end
    end
  end

  def test_sigterm_interrupts_the_server
    previous = Signal.trap("TERM", "DEFAULT")

    RubyTAK::Server.stub :start, -> { Process.kill("TERM", Process.pid) && sleep(5) } do
      assert_raises(Interrupt) { @cli.run(%w[server]) }
    end
  ensure
    Signal.trap("TERM", previous)
  end
end
