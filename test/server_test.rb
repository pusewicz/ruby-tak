# frozen_string_literal: true

require "test_helper"
require "openssl"
require "stringio"
require "socket"

class ServerTest < Minitest::Test
  def setup
    @logger = Logger.new(StringIO.new)
    @logger.level = Logger::WARN
    @mock_tcp_server = Minitest::Mock.new
  end

  def create_server
    TCPServer.stub(:new, @mock_tcp_server) do
      RubyTAK::Server.new(logger: @logger)
    end
  end

  def authenticated_client(socket)
    RubyTAK::Client.new(socket).tap { it.authenticate!(username: "rubytak") }
  end

  # Takes everything queued for a client that has no writer thread
  def outbox(client)
    queue = client.instance_variable_get(:@outbox)
    Array.new(queue.size) { queue.pop }.join
  end

  def test_initialize
    server = create_server

    assert_equal @logger, server.logger
  end

  def test_self_start_delegates_to_instance
    instance = Minitest::Mock.new
    instance.expect :start, nil

    RubyTAK::Server.stub :new, instance do
      RubyTAK::Server.start
    end

    instance.verify
  end

  def test_start_runs_accept_loop
    server = create_server
    @mock_tcp_server.expect(:accept, :fake_socket)
    @mock_tcp_server.expect(:accept, nil) { raise StopIteration }

    accepted = []
    server.stub(:accept_connection, ->(socket) { accepted << socket }) do
      server.stub(:start_connection_watchdog, nil) do
        server.stub(:ssl_context, OpenSSL::SSL::SSLContext.new) do
          server.start
        end
      end
    end

    assert_equal [:fake_socket], accepted
    @mock_tcp_server.verify
  end

  def test_start_logs_error_when_enrollment_server_fails_to_start
    log_output = StringIO.new
    logger = Logger.new(log_output)
    logger.level = Logger::ERROR
    failing_enrollment_server = Minitest::Mock.new
    failing_enrollment_server.expect(:start, nil) { raise "boom" }

    server = TCPServer.stub(:new, @mock_tcp_server) do
      RubyTAK::Server.new(logger: logger, enrollment_server: failing_enrollment_server)
    end
    @mock_tcp_server.expect(:accept, nil) { raise StopIteration }

    server.stub(:start_connection_watchdog, nil) do
      server.stub(:ssl_context, OpenSSL::SSL::SSLContext.new) do
        server.start
      end
    end
    sleep 0.1

    assert_match(/EnrollmentServer failed to start: RuntimeError boom/, log_output.string)
    failing_enrollment_server.verify
    @mock_tcp_server.verify
  end

  def test_start_raises_when_certificate_files_are_missing
    Dir.mktmpdir do |tmpdir|
      config = RubyTAK.configuration
      config.stub :certs_dir, Pathname.new(tmpdir) do
        config.stub :cot_ssl_port, 0 do
          server = RubyTAK::Server.new(logger: @logger)

          error = assert_raises(RubyTAK::Error) { server.start }

          assert_match(/ruby_tak certificate server/, error.message)
        end
      end
    end
  end

  def test_start_rescues_interrupt_and_shuts_down
    server = create_server
    @mock_tcp_server.expect(:accept, nil) { raise Interrupt }

    shutdown_called = false
    server.stub(:start_connection_watchdog, nil) do
      server.stub(:shutdown, -> { shutdown_called = true }) do
        server.stub(:ssl_context, OpenSSL::SSL::SSLContext.new) do
          server.start
        end
      end
    end

    assert shutdown_called
  end

  def test_shutdown_disconnects_clients_and_closes_server
    server = create_server
    mock_socket = Minitest::Mock.new
    mock_socket.expect :peeraddr, ["AF_INET", 12_345, "localhost", "127.0.0.1"]

    client = authenticated_client(mock_socket)
    server.instance_variable_get(:@clients_mutex).synchronize do
      server.instance_variable_get(:@clients) << client
    end

    mock_socket.expect :close, nil
    @mock_tcp_server.expect :close, nil

    server.send(:shutdown)

    clients = server.instance_variable_get(:@clients_mutex).synchronize do
      server.instance_variable_get(:@clients).to_a
    end

    assert_empty clients
    mock_socket.verify
    @mock_tcp_server.verify
  end

  def test_start_connection_watchdog_disconnects_timed_out_clients
    server = create_server
    mock_socket = Minitest::Mock.new
    mock_socket.expect :peeraddr, ["AF_INET", 12_345, "localhost", "127.0.0.1"]

    client = authenticated_client(mock_socket)
    client.instance_variable_set(:@last_activity_at, Time.now - (RubyTAK::Server::CONNECTION_TIMEOUT + 1))
    server.instance_variable_get(:@clients_mutex).synchronize do
      server.instance_variable_get(:@clients) << client
    end

    mock_socket.expect(:close, nil) { raise IOError, "already closed" }

    sleep_calls = 0
    watcher = lambda do |*|
      sleep_calls += 1
      raise StopIteration if sleep_calls > 1
    end
    server.stub(:sleep, watcher) do
      server.send(:start_connection_watchdog).join
    end

    clients = server.instance_variable_get(:@clients_mutex).synchronize do
      server.instance_variable_get(:@clients).to_a
    end

    assert_empty clients
    mock_socket.verify
  end

  def test_handle_disconnect_removes_client
    server = create_server
    mock_socket = Minitest::Mock.new
    mock_socket.expect :peeraddr, ["AF_INET", 12_345, "localhost", "127.0.0.1"]

    client = authenticated_client(mock_socket)
    server.instance_variable_get(:@clients_mutex).synchronize do
      server.instance_variable_get(:@clients) << client
    end

    mock_socket.expect :close, nil
    server.send(:handle_disconnect, client)

    clients = server.instance_variable_get(:@clients_mutex).synchronize do
      server.instance_variable_get(:@clients).to_a
    end

    assert_empty clients
    mock_socket.verify
  end

  def test_handle_disconnect_ignores_unknown_client
    server = create_server
    mock_socket = Minitest::Mock.new
    mock_socket.expect :peeraddr, ["AF_INET", 12_345, "localhost", "127.0.0.1"]

    client = authenticated_client(mock_socket)

    server.send(:handle_disconnect, client)

    clients = server.instance_variable_get(:@clients_mutex).synchronize do
      server.instance_variable_get(:@clients).to_a
    end

    assert_empty clients
  end

  def test_handle_auth_success
    server = create_server
    mock_socket = Minitest::Mock.new
    mock_socket.expect :peeraddr, ["AF_INET", 12_345, "localhost", "127.0.0.1"]

    client = RubyTAK::Client.new(mock_socket)
    auth_xml = '<auth><cot username="rubytak" password="password" uid="TEST-UID-123"/></auth>'
    message = RubyTAK::Message.new(auth_xml)

    server.send(:handle_auth, client, message)

    assert_equal "TEST-UID-123", client.uid
    assert_equal "rubytak", client.username
  end

  def test_handle_auth_failure
    server = create_server
    mock_socket = Minitest::Mock.new
    mock_socket.expect :peeraddr, ["AF_INET", 12_345, "localhost", "127.0.0.1"]
    mock_socket.expect :close, nil

    client = RubyTAK::Client.new(mock_socket)
    server.instance_variable_get(:@clients_mutex).synchronize do
      server.instance_variable_get(:@clients) << client
    end

    auth_xml = '<auth><cot username="rubytak" password="wrongpassword" uid="TEST-UID-123"/></auth>'
    message = RubyTAK::Message.new(auth_xml)

    server.send(:handle_auth, client, message)

    clients = server.instance_variable_get(:@clients_mutex).synchronize do
      server.instance_variable_get(:@clients).to_a
    end

    assert_empty clients
    mock_socket.verify
  end

  def test_handle_auth_missing_cot
    server = create_server
    mock_socket = Minitest::Mock.new
    mock_socket.expect :peeraddr, ["AF_INET", 12_345, "localhost", "127.0.0.1"]
    mock_socket.expect :close, nil

    client = RubyTAK::Client.new(mock_socket)
    server.instance_variable_get(:@clients_mutex).synchronize do
      server.instance_variable_get(:@clients) << client
    end

    message = RubyTAK::Message.new("<auth></auth>")

    server.send(:handle_auth, client, message)

    clients = server.instance_variable_get(:@clients_mutex).synchronize do
      server.instance_variable_get(:@clients).to_a
    end

    assert_empty clients
    mock_socket.verify
  end

  def test_handle_ping
    server = create_server
    mock_socket = Minitest::Mock.new
    mock_socket.expect :peeraddr, ["AF_INET", 12_345, "localhost", "127.0.0.1"]

    client = authenticated_client(mock_socket)
    ping_xml = <<~XML
      <event version="2.0" uid="TEST-ping" type="t-x-c-t" time="2023-02-09T05:34:07.851Z" start="2023-02-09T05:34:07.851Z" stale="2023-02-09T05:34:17.851Z" how="m-g">
        <point lat="0.00000000" lon="0.00000000" hae="0.00000000" ce="9999999" le="9999999"/>
        <detail/>
      </event>
    XML
    message = RubyTAK::Message.new(ping_xml.strip)

    server.send(:handle_ping, client, message)

    assert_match(/takPong.*t-x-c-t-r/, outbox(client))
  end

  def test_broadcast
    server = create_server

    mock_socket1 = Minitest::Mock.new
    mock_socket1.expect :peeraddr, ["AF_INET", 12_345, "localhost", "127.0.0.1"]
    client1 = authenticated_client(mock_socket1)

    mock_socket2 = Minitest::Mock.new
    mock_socket2.expect :peeraddr, ["AF_INET", 12_346, "localhost", "127.0.0.2"]
    client2 = authenticated_client(mock_socket2)

    server.instance_variable_get(:@clients_mutex).synchronize do
      server.instance_variable_get(:@clients) << client1
      server.instance_variable_get(:@clients) << client2
    end

    event_xml = <<~XML
      <event version="2.0" uid="TEST-123" type="a-f-G-E-V-C" how="h-e" time="2023-01-24T09:17:49Z" start="2023-01-24T09:17:49Z" stale="2023-01-24T09:19:49Z">
        <point lat="40.0" lon="0.0" hae="0.0" ce="9999999.0" le="9999999.0"/>
        <detail/>
      </event>
    XML
    message = RubyTAK::Message.new(event_xml.strip)

    server.send(:broadcast, message, client1)

    assert_includes outbox(client2), "TEST-123"
  end

  def test_handle_event_ident
    server = create_server
    mock_socket = Minitest::Mock.new
    mock_socket.expect :peeraddr, ["AF_INET", 12_345, "localhost", "127.0.0.1"]

    client = authenticated_client(mock_socket)

    ident_xml = <<~XML
      <event version="2.0" uid="TEST-UID" type="a-f-G-E-V-C" how="h-e" time="2023-01-24T09:17:49Z" start="2023-01-24T09:17:49Z" stale="2023-01-24T09:19:49Z">
        <point lat="40.0" lon="0.0" hae="0.0" ce="9999999.0" le="9999999.0"/>
        <detail>
          <contact callsign="TestUser"/>
          <__group name="TestGroup" role="Team Member"/>
          <takv device="Test" platform="Test" os="Test" version="1.0"/>
        </detail>
      </event>
    XML
    message = RubyTAK::Message.new(ident_xml.strip)

    server.send(:handle_event, client, message)

    assert_equal "TestUser", client.callsign
    assert_equal "TestGroup", client.group
    assert_equal "TEST-UID", client.uid
  end

  def test_handle_event_ping
    server = create_server
    mock_socket = Minitest::Mock.new
    mock_socket.expect :peeraddr, ["AF_INET", 12_345, "localhost", "127.0.0.1"]

    client = authenticated_client(mock_socket)
    ping_xml = <<~XML
      <event version="2.0" uid="TEST-ping" type="t-x-c-t" time="2023-02-09T05:34:07.851Z" start="2023-02-09T05:34:07.851Z" stale="2023-02-09T05:34:17.851Z" how="m-g">
        <point lat="0.00000000" lon="0.00000000" hae="0.00000000" ce="9999999" le="9999999"/>
        <detail/>
      </event>
    XML
    message = RubyTAK::Message.new(ping_xml.strip)

    server.send(:handle_event, client, message)

    assert_match(/takPong.*t-x-c-t-r/, outbox(client))
  end

  def test_handle_event_with_marti_dest
    server = create_server

    mock_socket1 = Minitest::Mock.new
    mock_socket1.expect :peeraddr, ["AF_INET", 12_345, "localhost", "127.0.0.1"]
    client1 = authenticated_client(mock_socket1)
    client1.authenticate!(username: "rubytak", uid: "SENDER-UID")

    mock_socket2 = Minitest::Mock.new
    mock_socket2.expect :peeraddr, ["AF_INET", 12_346, "localhost", "127.0.0.2"]
    client2 = authenticated_client(mock_socket2)
    client2.authenticate!(username: "rubytak", uid: "DEST-UID")

    server.instance_variable_get(:@clients_mutex).synchronize do
      server.instance_variable_get(:@clients) << client1
      server.instance_variable_get(:@clients) << client2
    end

    marti_xml = <<~XML
      <event version="2.0" uid="SENDER-UID" type="b-m-p-s-m" how="h-g-i-g-o" time="2023-01-24T09:17:49Z" start="2023-01-24T09:17:49Z" stale="2023-01-24T09:19:49Z">
        <point lat="0.0" lon="0.0" hae="0.0" ce="9999999.0" le="9999999.0"/>
        <detail>
          <link uid="DEST-UID" relation="p-p" type="a-f-G-E-V-C"/>
          <remarks>Test message</remarks>
          <marti>
            <dest callsign="Dest" uid="DEST-UID"/>
          </marti>
        </detail>
      </event>
    XML
    message = RubyTAK::Message.new(marti_xml.strip)

    server.send(:handle_event, client1, message)

    assert_includes outbox(client2), "SENDER-UID"
  end

  def test_handle_accept_eof_disconnects_client
    server = create_server
    mock_socket = Minitest::Mock.new
    mock_socket.expect :peeraddr, ["AF_INET", 12_345, "localhost", "127.0.0.1"]
    mock_socket.expect(:readpartial, nil) { raise EOFError }
    mock_socket.expect :close, nil

    server.send(:handle_accept, mock_socket)

    sleep 0.3

    clients = server.instance_variable_get(:@clients_mutex).synchronize do
      server.instance_variable_get(:@clients).to_a
    end

    assert_empty clients
    mock_socket.verify
  end

  def test_handle_accept_standard_error_disconnects_client
    log_output = StringIO.new
    logger = Logger.new(log_output)
    logger.level = Logger::WARN
    server = TCPServer.stub(:new, @mock_tcp_server) { RubyTAK::Server.new(logger: logger) }
    mock_socket = Minitest::Mock.new
    mock_socket.expect :peeraddr, ["AF_INET", 12_345, "localhost", "127.0.0.1"]
    mock_socket.expect(:readpartial, nil) { raise "boom" }
    mock_socket.expect :close, nil

    server.send(:handle_accept, mock_socket)

    sleep 0.3

    assert_match(/Client error/, log_output.string)
    mock_socket.verify
  end

  def test_handle_accept_max_connections
    server = create_server

    # Fill up to max connections
    RubyTAK::Server::MAX_CONNECTIONS.times do
      mock_socket = Minitest::Mock.new
      mock_socket.expect :peeraddr, ["AF_INET", 12_345, "localhost", "127.0.0.1"]
      client = authenticated_client(mock_socket)
      server.instance_variable_get(:@clients_mutex).synchronize do
        server.instance_variable_get(:@clients) << client
      end
    end

    # Try to add one more
    reject_socket = Minitest::Mock.new
    reject_socket.expect :close, nil

    server.send(:handle_accept, reject_socket)

    reject_socket.verify
  end

  def test_handle_accept_successful_connection
    server = create_server
    mock_socket = Minitest::Mock.new
    mock_socket.expect :peeraddr, ["AF_INET", 12_345, "localhost", "127.0.0.1"]

    event_xml = <<~XML
      <event version="2.0" uid="TEST-123" type="a-f-G-E-V-C" how="h-e" time="2023-01-24T09:17:49Z" start="2023-01-24T09:17:49Z" stale="2023-01-24T09:19:49Z">
        <point lat="40.0" lon="0.0" hae="0.0" ce="9999999.0" le="9999999.0"/>
        <detail>
          <contact callsign="TestUser"/>
          <__group name="TestGroup" role="Team Member"/>
          <takv device="Test" platform="Test" os="Test" version="1.0"/>
        </detail>
      </event>
    XML

    # First read returns event, second raises IOError
    mock_socket.expect(:readpartial, event_xml.strip, [4096])
    mock_socket.expect(:readpartial, nil) { raise IOError }
    mock_socket.expect :close, nil

    # Call handle_accept which should add client immediately
    server.send(:handle_accept, mock_socket, username: "rubytak")

    # Client should be added before thread processes
    clients = server.instance_variable_get(:@clients_mutex).synchronize do
      server.instance_variable_get(:@clients).to_a
    end

    assert_equal 1, clients.size

    # Wait for thread to process and disconnect
    sleep 0.3

    # Verify the event was processed by checking the callsign was set
    # and then client was disconnected
    assert_equal "TestUser", clients[0].callsign
    assert_equal "TEST-123", clients[0].uid

    # Client should now be disconnected and removed
    clients = server.instance_variable_get(:@clients_mutex).synchronize do
      server.instance_variable_get(:@clients).to_a
    end

    assert_empty clients
  end

  def test_handle_data_with_event
    server = create_server
    mock_socket = Minitest::Mock.new
    mock_socket.expect :peeraddr, ["AF_INET", 12_345, "localhost", "127.0.0.1"]

    client = authenticated_client(mock_socket)

    event_xml = <<~XML
      <event version="2.0" uid="TEST-123" type="a-f-G-E-V-C" how="h-e" time="2023-01-24T09:17:49Z" start="2023-01-24T09:17:49Z" stale="2023-01-24T09:19:49Z">
        <point lat="40.0" lon="0.0" hae="0.0" ce="9999999.0" le="9999999.0"/>
        <detail>
          <contact callsign="TestUser"/>
          <__group name="TestGroup" role="Team Member"/>
          <takv device="Test" platform="Test" os="Test" version="1.0"/>
        </detail>
      </event>
    XML

    server.send(:handle_data, client, event_xml.strip)

    assert_equal "TestUser", client.callsign
    assert_equal "TEST-123", client.uid
  end

  def test_handle_data_with_auth
    server = create_server
    mock_socket = Minitest::Mock.new
    mock_socket.expect :peeraddr, ["AF_INET", 12_345, "localhost", "127.0.0.1"]

    client = RubyTAK::Client.new(mock_socket)
    auth_xml = '<auth><cot username="rubytak" password="password" uid="AUTH-UID-456"/></auth>'

    server.send(:handle_data, client, auth_xml)

    assert_equal "AUTH-UID-456", client.uid
    assert_equal "rubytak", client.username
  end

  def test_handle_data_with_unknown_message_type
    log_output = StringIO.new
    logger = Logger.new(log_output)
    logger.level = Logger::WARN
    server = TCPServer.stub(:new, @mock_tcp_server) { RubyTAK::Server.new(logger: logger) }
    mock_socket = Minitest::Mock.new
    mock_socket.expect :peeraddr, ["AF_INET", 12_345, "localhost", "127.0.0.1"]

    client = authenticated_client(mock_socket)
    unknown_xml = "<unknown><data/></unknown>"

    server.send(:handle_data, client, unknown_xml)

    assert_match(/Unknown message type/, log_output.string)
  end

  def test_accept_connection_rejects_when_max_connections_reached
    server = create_server

    RubyTAK::Server::MAX_CONNECTIONS.times do
      mock_socket = Minitest::Mock.new
      mock_socket.expect :peeraddr, ["AF_INET", 12_345, "localhost", "127.0.0.1"]
      client = authenticated_client(mock_socket)
      server.instance_variable_get(:@clients_mutex).synchronize do
        server.instance_variable_get(:@clients) << client
      end
    end

    reject_socket = Minitest::Mock.new
    reject_socket.expect :close, nil

    server.send(:accept_connection, reject_socket)

    reject_socket.verify
  end

  def test_accept_connection_handles_io_error_during_handshake
    server = create_server
    raw_socket = Minitest::Mock.new
    raw_socket.expect :close, nil

    fake_ssl_socket = Minitest::Mock.new
    fake_ssl_socket.expect :sync_close=, nil, [true]
    fake_ssl_socket.expect(:accept, nil) { raise IOError, "closed" }

    OpenSSL::SSL::SSLSocket.stub :new, fake_ssl_socket do
      server.stub :ssl_context, OpenSSL::SSL::SSLContext.new do
        server.send(:accept_connection, raw_socket).join
      end
    end

    raw_socket.verify
    fake_ssl_socket.verify
  end

  def test_accept_connection_handles_unexpected_error_during_handshake
    server = create_server
    raw_socket = Minitest::Mock.new
    raw_socket.expect :close, nil

    fake_ssl_socket = Minitest::Mock.new
    fake_ssl_socket.expect :sync_close=, nil, [true]
    fake_ssl_socket.expect(:accept, nil) { raise Errno::ECONNABORTED }

    OpenSSL::SSL::SSLSocket.stub :new, fake_ssl_socket do
      server.stub :ssl_context, OpenSSL::SSL::SSLContext.new do
        server.send(:accept_connection, raw_socket).join
      end
    end

    raw_socket.verify
    fake_ssl_socket.verify

    in_flight = server.instance_variable_get(:@in_flight_count)

    assert_equal 0, in_flight
  end

  def test_accept_connection_logs_handshake_failure_at_info_level
    log_output = StringIO.new
    logger = Logger.new(log_output)
    logger.level = Logger::INFO
    server = TCPServer.stub(:new, @mock_tcp_server) { RubyTAK::Server.new(logger: logger) }

    raw_socket = Minitest::Mock.new
    raw_socket.expect :close, nil

    fake_ssl_socket = Minitest::Mock.new
    fake_ssl_socket.expect :sync_close=, nil, [true]
    fake_ssl_socket.expect(:accept, nil) { raise OpenSSL::SSL::SSLError, "handshake failure" }

    OpenSSL::SSL::SSLSocket.stub :new, fake_ssl_socket do
      server.stub :ssl_context, OpenSSL::SSL::SSLContext.new do
        server.send(:accept_connection, raw_socket).join
      end
    end

    assert_match(/TLS handshake failed/, log_output.string)
    raw_socket.verify
    fake_ssl_socket.verify
  end

  def test_accept_connection_times_out_slow_handshake
    log_output = StringIO.new
    logger = Logger.new(log_output)
    logger.level = Logger::INFO
    server = TCPServer.stub(:new, @mock_tcp_server) { RubyTAK::Server.new(logger: logger) }

    raw_socket = Minitest::Mock.new
    raw_socket.expect :close, nil

    fake_ssl_socket = Minitest::Mock.new
    fake_ssl_socket.expect :sync_close=, nil, [true]
    fake_ssl_socket.expect(:accept, nil) { sleep 1 }

    original_timeout = RubyTAK::Server::HANDSHAKE_TIMEOUT
    RubyTAK::Server.send(:remove_const, :HANDSHAKE_TIMEOUT)
    RubyTAK::Server.const_set(:HANDSHAKE_TIMEOUT, 0.05)

    begin
      OpenSSL::SSL::SSLSocket.stub :new, fake_ssl_socket do
        server.stub :ssl_context, OpenSSL::SSL::SSLContext.new do
          server.send(:accept_connection, raw_socket).join
        end
      end
    ensure
      RubyTAK::Server.send(:remove_const, :HANDSHAKE_TIMEOUT)
      RubyTAK::Server.const_set(:HANDSHAKE_TIMEOUT, original_timeout)
    end

    assert_match(/TLS handshake timed out/, log_output.string)
    raw_socket.verify
    fake_ssl_socket.verify

    in_flight = server.instance_variable_get(:@in_flight_count)

    assert_equal 0, in_flight
  end

  def test_accept_connection_rejects_when_in_flight_handshakes_reach_max_connections
    server = create_server
    server.instance_variable_set(:@in_flight_count, RubyTAK::Server::MAX_CONNECTIONS)

    reject_socket = Minitest::Mock.new
    reject_socket.expect :close, nil

    server.send(:accept_connection, reject_socket)

    reject_socket.verify

    clients = server.instance_variable_get(:@clients_mutex).synchronize do
      server.instance_variable_get(:@clients).to_a
    end

    assert_empty clients
  end

  def with_tls_server(&)
    Dir.mktmpdir do |tmpdir|
      config = RubyTAK.configuration
      config.stub :certs_dir, Pathname.new(tmpdir) do
        capture_io { RubyTAK::CLI.new.run(%w[certificate ca]) }
        capture_io { RubyTAK::CLI.new.run(%w[certificate server]) }

        config.stub :cot_ssl_port, 0 do
          config.stub :cert_enrollment_port, 0 do
            config.stub(:api_port, 0) { run_tls_server(&) }
          end
        end
      end
    end
  end

  def run_tls_server
    server = RubyTAK::Server.new(logger: @logger)
    tcp_server = server.instance_variable_get(:@server)
    port = tcp_server.addr[1]
    server_thread = Thread.new { server.start }
    server_thread.report_on_exception = false
    sleep 0.1

    yield server, port
  ensure
    server.instance_variable_get(:@https_servers).each_value(&:shutdown)
    tcp_server.close
    server_thread.kill
    begin
      server_thread.join(1)
    rescue StandardError
      nil
    end
  end

  def test_accept_connection_completes_tls_handshake_and_processes_auth
    with_tls_server do |server, port|
      tcp_socket = TCPSocket.new("127.0.0.1", port)
      client_ssl_context = OpenSSL::SSL::SSLContext.new
      client_ssl_context.verify_mode = OpenSSL::SSL::VERIFY_NONE
      ssl_socket = OpenSSL::SSL::SSLSocket.new(tcp_socket, client_ssl_context)
      ssl_socket.connect

      ssl_socket.write('<auth><cot username="rubytak" password="password" uid="TLS-TEST-UID"/></auth>')
      sleep 0.2

      clients = server.instance_variable_get(:@clients_mutex).synchronize do
        server.instance_variable_get(:@clients).to_a
      end

      assert_equal 1, clients.size
      assert_equal "TLS-TEST-UID", clients[0].uid
    ensure
      ssl_socket&.close
    end
  end

  def test_accept_connection_handles_non_tls_client_without_crashing
    with_tls_server do |server, port|
      tcp_socket = TCPSocket.new("127.0.0.1", port)
      tcp_socket.write("not a tls client hello\n")
      sleep 0.2

      clients = server.instance_variable_get(:@clients_mutex).synchronize do
        server.instance_variable_get(:@clients).to_a
      end

      assert_empty clients
    ensure
      tcp_socket&.close
    end
  end

  IDENT = <<~XML
    <event version="2.0" uid="%<uid>s" type="a-f-G-U-C"><detail><contact callsign="%<callsign>s"/><__group name="Cyan"/><takv/></detail></event>
  XML

  def connect(port, cert: nil, key: nil, session: nil)
    context = OpenSSL::SSL::SSLContext.new
    context.verify_mode = OpenSSL::SSL::VERIFY_NONE
    context.session_cache_mode = OpenSSL::SSL::SSLContext::SESSION_CACHE_CLIENT
    context.cert = cert
    context.key = key
    socket = OpenSSL::SSL::SSLSocket.new(TCPSocket.new("127.0.0.1", port), context)
    socket.sync_close = true
    socket.session = session if session
    socket.connect
  end

  def connect_as(port, uid, callsign: uid)
    connect(port).tap do |socket|
      socket.write(%(<auth><cot username="rubytak" password="password" uid="#{uid}"/></auth>))
      socket.write(format(IDENT, uid: uid, callsign: callsign))
      ping(socket)
    end
  end

  # The pong proves that the server has handled everything sent before it
  def ping(socket)
    socket.write('<event uid="ping" type="t-x-c-t"><detail/></event>')
    read_until(socket, "takPong")
  end

  # Returns everything read. Raises if the text doesn't arrive or the server hangs up.
  def read_until(socket, text)
    buffer = "".b
    Timeout.timeout(5) { buffer << socket.readpartial(4096) until buffer.include?(text.b) }
    buffer.force_encoding(Encoding::UTF_8)
  end

  def client_certificate(username = "rubytak")
    key = OpenSSL::PKey::RSA.new(2048)
    csr = OpenSSL::X509::Request.new
    csr.subject = OpenSSL::X509::Name.parse("/CN=anything")
    csr.public_key = key.public_key
    csr.sign(key, OpenSSL::Digest.new("SHA256"))
    [RubyTAK::CertificateAuthority.new.sign_client_csr(csr.to_pem, username: username), key]
  end

  def test_unauthenticated_client_is_disconnected_and_its_event_is_not_relayed
    with_tls_server do |_server, port|
      peer = connect_as(port, "PEER")
      intruder = connect(port)
      intruder.write('<event uid="INTRUDER" type="a-f-G-U-C"><detail/></event>')

      assert_raises(EOFError) { Timeout.timeout(5) { intruder.readpartial(4096) } }
      refute_includes ping(peer), "INTRUDER"
    end
  end

  def test_unauthenticated_client_receives_nothing
    with_tls_server do |_server, port|
      listener = connect(port)
      sender = connect_as(port, "SENDER")
      sender.write('<event uid="SECRET" type="a-f-G-U-C"><detail/></event>')
      ping(sender)
      listener.write('<auth><cot username="rubytak" password="password" uid="L"/></auth>')

      refute_match(/SECRET|SENDER/, ping(listener))
    end
  end

  def test_client_certificate_from_our_ca_authenticates
    with_tls_server do |_server, port|
      cert, key = client_certificate

      assert_includes ping(connect(port, cert: cert, key: key)), "takPong"
    end
  end

  def test_client_certificate_session_can_be_resumed
    with_tls_server do |_server, port|
      cert, key = client_certificate
      first = connect(port, cert: cert, key: key)
      ping(first) # TLS 1.3 sends the session after the handshake
      resumed = connect(port, cert: cert, key: key, session: first.session)

      assert_includes ping(resumed), "takPong"
      assert_predicate resumed, :session_reused?
    end
  end

  def test_client_certificate_from_another_ca_is_rejected
    with_tls_server do |_server, port|
      cert, key = client_certificate
      cert.sign(key, OpenSSL::Digest.new("SHA256"))

      assert_raises(OpenSSL::SSL::SSLError, SystemCallError) { ping(connect(port, cert: cert, key: key)) }
    end
  end

  def test_direct_message_by_callsign_arrives_unmodified
    event = '<event uid="DM" type="b-t-f"><detail><marti><dest callsign="Zoë"/></marti><remarks>two  spaces</remarks></detail></event>'
    with_tls_server do |_server, port|
      recipient = connect_as(port, "R", callsign: "Zoë")
      bystander = connect_as(port, "B")
      sender = connect_as(port, "S")
      sender.write(event)

      assert_includes read_until(recipient, "</remarks></detail></event>"), event
      refute_includes ping(bystander), "two  spaces"
    end
  end

  def test_direct_message_goes_to_the_newest_connection_of_a_uid
    with_tls_server do |_server, port|
      stale = connect_as(port, "R")
      current = connect_as(port, "R")
      sender = connect_as(port, "S")
      sender.write('<event uid="DM" type="b-t-f"><detail><marti><dest uid="R" callsign="S"/></marti></detail></event>')

      assert_includes read_until(current, 'uid="DM"'), 'uid="DM"'
      refute_includes ping(stale), 'uid="DM"'
      refute_includes ping(sender), 'uid="DM"'
    end
  end

  def test_client_certificate_of_a_removed_user_does_not_authenticate
    with_tls_server do |_server, port|
      RubyTAK::Users.add("removed", "pw")
      cert, key = client_certificate("removed")
      RubyTAK::Users.remove("removed")
      socket = connect(port, cert: cert, key: key)

      assert_raises(EOFError) { ping(socket) }
    end
  end

  def server_clients(server)
    server.instance_variable_get(:@clients_mutex).synchronize { server.instance_variable_get(:@clients).to_a }
  end

  def with_user(name)
    RubyTAK::Users.add(name, "pw")
    yield
  ensure
    RubyTAK::Users.remove(name)
  end

  def test_nothing_after_a_rejected_message_is_processed
    with_tls_server do |_server, port|
      peer = connect_as(port, "PEER")
      intruder = connect(port)
      intruder.write('<auth><cot username="rubytak" password="wrong"/></auth>' \
                     '<auth><cot username="rubytak" password="password" uid="GHOST"/></auth>' \
                     '<event uid="GHOST" type="a-f-G"><detail/></event>')

      assert_raises(EOFError) { Timeout.timeout(5) { intruder.readpartial(4096) } }
      refute_includes ping(peer), "GHOST"
    end
  end

  def test_another_user_cannot_take_over_direct_messages_by_copying_a_uid
    with_tls_server do |_server, port|
      with_user("mallory") do
        recipient = connect_as(port, "R")
        connect(port).then do |copycat|
          copycat.write('<auth><cot username="mallory" password="pw" uid="R"/></auth>')
          ping(copycat)
        end
        sender = connect_as(port, "S")
        sender.write('<event uid="DM" type="b-t-f"><detail><marti><dest uid="R"/></marti></detail></event>')

        assert_includes read_until(recipient, 'uid="DM"'), 'uid="DM"'
      end
    end
  end

  def test_idle_clients_are_disconnected_even_with_a_uid_that_is_not_valid_xml
    with_tls_server do |server, port|
      connect_as(port, "PEER")
      odd = connect_as(port, "x&#1;y")
      odd.write('<event uid="x&#1;y" type="a-f-G"><point lat="1" lon="1"/><detail/></event>')
      ping(odd)
      server.send(:disconnect_idle_clients, Time.now + RubyTAK::Server::CONNECTION_TIMEOUT + 1)

      assert_empty server_clients(server)
    end
  end

  def test_clients_that_do_not_authenticate_in_time_are_disconnected
    with_tls_server do |server, port|
      peer = connect_as(port, "PEER")
      silent = connect(port)
      sleep 0.1
      server.send(:disconnect_idle_clients, Time.now + RubyTAK::Server::LOGIN_TIMEOUT + 1)

      assert_raises(EOFError) { Timeout.timeout(5) { silent.readpartial(4096) } }
      assert_includes ping(peer), "takPong"
    end
  end

  def assert_hung_up(socket)
    assert_raises(EOFError) { Timeout.timeout(5) { loop { socket.readpartial(4096) } } }
  end

  def test_removed_and_revoked_users_are_disconnected
    with_tls_server do |server, port|
      with_user("lost") do
        cert, key = client_certificate("lost")
        ping(lost = connect(port, cert: cert, key: key))
        peer = connect_as(port, "PEER")
        server.send(:apply_user_changes)
        ping(lost)
        RubyTAK::Users.revoke_certificates("lost")
        server.send(:apply_user_changes)

        assert_hung_up(lost)
        assert_includes ping(peer), "takPong"
      end
    end
  end

  def test_password_change_disconnects_those_who_used_the_old_one
    with_tls_server do |server, port|
      with_user("lost") do
        lost = connect(port)
        lost.write('<auth><cot username="lost" password="pw" uid="L"/></auth>')
        ping(lost)
        RubyTAK::Users.change_password("lost", "new")
        server.send(:apply_user_changes)

        assert_hung_up(lost)
      end
    end
  end

  def test_group_changes_apply_to_connected_clients
    with_tls_server do |server, port|
      with_user("mover") do
        mover = connect(port)
        mover.write('<auth><cot username="mover" password="pw" uid="M"/></auth>')
        ping(mover)
        RubyTAK::Users.change_groups("mover", %w[Blue])
        server.send(:apply_user_changes)
        connect_as(port, "PEER").write('<event uid="SECRET" type="a-f-G"><detail/></event>')

        refute_includes ping(mover), "SECRET"
      end
    end
  end

  def test_watchdog_survives_a_broken_users_file
    log_output = StringIO.new
    @logger = Logger.new(log_output)
    with_tls_server do |server, _port|
      RubyTAK::Users.stub(:all, -> { raise RubyTAK::Users::InvalidUser, "broken" }) { server.send(:check_clients) }
    end

    assert_match(/WATCHDOG: .*broken/, log_output.string)
  end

  def test_subscribers_are_told_about_mission_changes
    with_tls_server do |server, port|
      missions = server.instance_variable_get(:@missions)
      author, subscriber, other = %w[A S O].map { connect_as(port, it) }
      mission = missions.put("Told", username: "rubytak", uid: "A", groups: [RubyTAK::Users::DEFAULT_GROUP])
      missions.subscribe(mission, "rubytak", "S")
      author.write('<event uid="ITEM" type="b-m-p-s-m"><detail><marti><dest mission="Told"/></marti></detail></event>')

      assert_includes read_until(subscriber, "b-m-p-s-m"), "t-x-m-c"
      assert_includes read_until(other, "t-x-m-n"), 'name="Told"'
      refute_match(/ITEM|t-x-m-/, ping(other) + ping(author))
    ensure
      missions.delete(mission, nil)
    end
  end

  def test_event_for_a_mission_that_cannot_take_it_is_dropped
    with_tls_server do |server, port|
      missions = server.instance_variable_get(:@missions)
      mission = missions.put("Full", username: "rubytak", uid: "X", groups: [])
      missions.change(mission, "items" => (1..RubyTAK::Missions::MAX_CONTENTS).to_h { [it.to_s, {}] })
      author = connect_as(port, "A")
      %w[Full Missing].each { author.write(%(<event uid="I" type="b-m-p"><detail><marti><dest mission="#{it}"/></marti></detail></event>)) }

      assert_includes ping(author), "takPong"
      refute missions.find("Full").items.key?("I")
    ensure
      missions.delete(mission, nil)
    end
  end

  def test_passwords_are_not_logged
    log_output = StringIO.new
    @logger = Logger.new(log_output)
    with_tls_server { |_server, port| connect_as(port, "A") }

    assert_includes log_output.string, "password=[REDACTED]"
    refute_includes log_output.string, 'password="password"'
  end

  def test_start_warns_when_there_are_no_users
    log_output = StringIO.new
    server = TCPServer.stub(:new, @mock_tcp_server) { RubyTAK::Server.new(logger: Logger.new(log_output)) }
    @mock_tcp_server.expect(:accept, nil) { raise StopIteration }

    RubyTAK::Users.stub(:all, {}) do
      server.stub(:start_connection_watchdog, nil) do
        server.stub(:ssl_context, OpenSSL::SSL::SSLContext.new) { server.start }
      end
    end

    assert_match(/There are no users yet/, log_output.string)
  end

  def position(uid, stale: Time.now + 60, type: "a-f-G-U-C")
    %(<event uid="#{uid}" type="#{type}" stale="#{stale.utc.iso8601}"><detail/></event>)
  end

  def test_late_joiner_gets_current_positions_only
    with_tls_server do |_server, port|
      fresh = connect_as(port, "FRESH")
      fresh.write(position("FRESH"))
      fresh.write(position("CHAT", type: "b-t-f"))
      ping(fresh)
      old = connect_as(port, "OLD")
      old.write(position("OLD", stale: Time.now - 60))
      ping(old)
      received = ping(connect_without_ident(port))

      assert_includes received, 'uid="FRESH"'
      refute_match(/OLD|CHAT/, received)
    end
  end

  def connect_without_ident(port)
    connect(port).tap { it.write('<auth><cot username="rubytak" password="password" uid="LATE"/></auth>') }
  end

  def test_others_are_told_when_a_client_leaves
    with_tls_server do |_server, port|
      peer = connect_as(port, "PEER")
      leaver = connect_as(port, "LEAVER")
      leaver.write(position("LEAVER"))
      ping(leaver)
      leaver.close
      notice = read_until(peer, "t-x-d-d")
      notice << read_until(peer, "</event>") unless notice.include?("<link")

      assert_match(/<link uid="LEAVER" type="a-f-G-U-C" relation="p-p"/, notice)
    end
  end

  def test_others_are_not_told_when_the_client_is_already_back
    with_tls_server do |_server, port|
      peer = connect_as(port, "PEER")
      old = connect_as(port, "BACK")
      old.write(position("BACK"))
      ping(old)
      connect_as(port, "BACK")
      old.close
      sleep 0.2

      refute_includes ping(peer), "t-x-d-d"
    end
  end

  def test_groups_do_not_see_each_other
    groups = { "red" => %w[Red], "blue" => %w[Blue], "both" => %w[Red Blue] }
    server = create_server
    red, blue, both = groups.map do |name, access|
      socket = Minitest::Mock.new
      socket.expect :peeraddr, ["AF_INET", 12_345, "localhost", "127.0.0.1"]
      client = RubyTAK::Client.new(socket)
      client.authenticate!(username: name, uid: name, groups: access)
      server.instance_variable_get(:@clients) << client
      client
    end

    server.send(:handle_data, red, position("red"))
    server.send(:handle_data, red, '<event uid="DM" type="b-t-f"><detail><marti><dest uid="blue"/></marti></detail></event>')

    assert_empty outbox(blue)
    assert_includes outbox(both), 'uid="red"'
  end

  # Never finishes a write
  class StuckSocket
    def peeraddr = ["AF_INET", 12_345, "localhost", "127.0.0.1"]
    def write(_data) = sleep
    def close = nil
  end

  def test_client_that_falls_too_far_behind_is_disconnected_without_delaying_the_sender
    server = create_server
    client = authenticated_client(StuckSocket.new)
    server.instance_variable_get(:@clients) << client
    message = RubyTAK::Message.new("x" * (RubyTAK::Client::MAX_OUTBOX_SIZE - 10))

    server.send(:start_writer, client)
    started = Time.now
    2.times { server.send(:deliver, client, message) }

    assert_operator Time.now - started, :<, 1
    sleep 0.1

    assert_empty server.instance_variable_get(:@clients)
  end

  def test_write_failure_disconnects_the_recipient
    server = create_server
    socket = Minitest::Mock.new
    socket.expect :peeraddr, ["AF_INET", 12_345, "localhost", "127.0.0.1"]
    socket.expect(:write, nil) { raise OpenSSL::SSL::SSLError, "bad write" }
    socket.expect :close, nil
    client = authenticated_client(socket)
    server.instance_variable_get(:@clients) << client
    client.deliver(RubyTAK::Message.new("data"))

    server.send(:start_writer, client).join

    assert_empty server.instance_variable_get(:@clients)
    socket.verify
  end

  def with_protobuf
    RubyTAK.configuration.protobuf = true
    yield
  ensure
    RubyTAK.configuration.protobuf = false
  end

  def request_protobuf(socket, version: 1)
    socket.write(%(<event uid="protouid" type="t-x-takp-q"><detail><TakControl><TakRequest version="#{version}"/></TakControl></detail></event>))
    read_until(socket, "</event>")
  end

  def timed_event(uid, detail = "")
    now = Time.now.utc.iso8601
    %(<event uid="#{uid}" type="a-f-G" how="m-g" time="#{now}" start="#{now}" stale="#{now}"><point lat="1" lon="2" hae="0" ce="9" le="9"/><detail>#{detail}</detail></event>)
  end

  def test_client_that_switches_to_protobuf_exchanges_events_with_one_that_does_not
    with_protobuf do
      with_tls_server do |_server, port|
        xml = connect_as(port, "XML")
        protobuf = connect(port)
        protobuf.write('<auth><cot username="rubytak" password="password" uid="PB"/></auth>')

        assert_match(/t-x-takp-v.*TakProtocolSupport version="1"/m, read_until(protobuf, "</event>"))
        assert_match(/t-x-takp-r.*TakResponse status="true"/m, request_protobuf(protobuf))

        frame = RubyTAK::TakProtocol.encode(timed_event("FROM-PB", '<contact callsign="Zoë"/>'))
        protobuf.write(frame[0, 20])
        protobuf.write(frame[20..] + "\xBF\x04\x0A\x02\x08\x01".b)

        assert_includes read_until(xml, "</event>"), '<contact callsign="Zoë"/>'
        xml.write('<event uid="NOT-ENCODABLE" type="a-f-G"></event>')
        xml.write(timed_event("FROM-XML"))

        assert_match(/\A\xBF((?!NOT-ENCODABLE).)*FROM-XML/mn, read_until(protobuf, "FROM-XML").b)
      end
    end
  end

  def test_protobuf_is_refused_when_it_is_off_or_the_version_is_unknown
    with_tls_server do |_server, port|
      client = connect_as(port, "A")

      assert_includes request_protobuf(client), 'status="false"'
      with_protobuf { assert_includes request_protobuf(client, version: 2), 'status="false"' }
      client.write('<event uid="protouid" type="t-x-takp-v"><detail/></event>')

      assert_includes ping(client), "takPong"
    end
  end

  def test_client_that_sends_something_else_after_switching_is_disconnected
    with_protobuf do
      with_tls_server do |_server, port|
        client = connect_as(port, "A")
        request_protobuf(client)
        client.write(timed_event("XML"))

        assert_raises(EOFError) { read_until(client, "never") }
      end
    end
  end
end
