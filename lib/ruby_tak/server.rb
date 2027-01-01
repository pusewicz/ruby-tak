# frozen_string_literal: true

require "openssl"
require "ox"
require "socket"
require "timeout"

module RubyTAK
  class Server
    MAX_CONNECTIONS = 200
    CONNECTION_TIMEOUT = 300 # seconds
    HANDSHAKE_TIMEOUT = 10 # seconds
    LOGIN_TIMEOUT = 15 # seconds

    attr_reader :logger

    def self.start
      new.start
    end

    def initialize(logger: RubyTAK.logger, enrollment_server: EnrollmentServer.new(logger: logger), missions: Missions.new,
                   data_package_server: DataPackageServer.new(logger: logger, missions: missions),
                   admin_server: AdminServer.new(server: self, logger: logger))
      @port = RubyTAK.configuration.cot_ssl_port
      @logger = logger
      @clients = ::Set.new
      @clients_mutex = Mutex.new
      @in_flight_count = 0
      @in_flight_mutex = Mutex.new
      @https_servers = { "EnrollmentServer" => enrollment_server, "DataPackageServer" => data_package_server, "AdminServer" => admin_server }
      @missions = missions
      missions.on_notice { |notice, mission, subscribers_only, uid| send_to_mission(notice, mission, subscribers_only, uid) }
      logger.info("Starting #{self.class.name} v#{RubyTAK::VERSION} on port #{@port}")
      @server = TCPServer.new("0.0.0.0", @port)
    end

    # TODO: Make things non-blocking
    # https://stackoverflow.com/questions/29858113/unable-to-make-socket-accept-non-blocking-ruby-2-2
    def start
      ssl_context
      start_connection_watchdog
      @https_servers.each { |name, server| start_https_server(name, server) }
      loop do
        socket = @server.accept
        accept_connection(socket)
      end
    rescue Interrupt
      shutdown
    end

    def clients
      @clients_mutex.synchronize { @clients.to_a }
    end

    # `ruby_tak user` changes the file, and can't reach the running server
    def apply_user_changes
      users = Users.all
      authenticated_clients.each do |client|
        user = users[client.username]
        if user.nil? || !Users.valid_credential?(user, client.credential)
          logger.warn("REVOKED: #{client.uid} can't use the account #{client.username} any more")
          handle_disconnect(client)
        elsif client.access_groups != user["groups"]
          logger.info("GROUPS: #{client.uid} is now in #{user["groups"].join(", ")}")
          client.access_groups = user["groups"]
        end
      end
    end

    # Clients usually connect again by themselves
    def disconnect(clients)
      clients.each { handle_disconnect(it) }
    end

    private

    def start_https_server(name, server)
      Thread.start do
        server.start
      rescue StandardError => e
        logger.error("#{name} failed to start: #{e.class} #{e.message}")
      end
    end

    def shutdown
      logger.info("Shutting down...")
      # Forget everyone first, so that nobody is told about the others leaving
      clients_to_close = @clients_mutex.synchronize { @clients.to_a.tap { @clients.clear } }
      clients_to_close.each { |client| close(client) }
      @https_servers.each_value(&:shutdown)
      @server.close
    end

    def start_connection_watchdog
      Thread.start do
        loop do
          sleep 5
          check_clients
        end
      end
    end

    def check_clients
      disconnect_idle_clients
      apply_user_changes
    rescue StandardError => e
      logger.error("WATCHDOG: #{e.class} #{e.message}") # but try again next time
    end

    def disconnect_idle_clients(now = Time.now)
      idle = @clients_mutex.synchronize do
        @clients.select do |c|
          now - c.last_activity_at > CONNECTION_TIMEOUT || c.waiting_to_authenticate_since?(now - LOGIN_TIMEOUT)
        end
      end
      idle.each do |client|
        logger.warn("TIMEOUT: #{client.uid}")
        handle_disconnect(client)
      end
    end

    def accept_connection(socket)
      if at_capacity?
        logger.warn("MAX_CONNECTIONS reached, rejecting connection")
        socket.close
        return
      end

      @in_flight_mutex.synchronize { @in_flight_count += 1 }

      Thread.start(socket) do |raw_socket|
        # @type var ssl_socket: OpenSSL::SSL::SSLSocket
        begin
          ssl_socket = OpenSSL::SSL::SSLSocket.new(raw_socket, ssl_context)
          ssl_socket.sync_close = true
          Timeout.timeout(HANDSHAKE_TIMEOUT) { ssl_socket.accept }
        rescue OpenSSL::SSL::SSLError => e
          logger.info("TLS handshake failed: #{e.class} #{e.message}")
          raw_socket.close
          Thread.exit
        rescue IOError, Errno::ECONNRESET => e
          logger.debug("Connection closed during TLS handshake: #{e.class}")
          raw_socket.close
          Thread.exit
        rescue Timeout::Error
          logger.info("TLS handshake timed out after #{HANDSHAKE_TIMEOUT}s")
          raw_socket.close
          Thread.exit
        rescue StandardError => e
          logger.error("Unexpected error during TLS handshake: #{e.class} #{e.message}")
          raw_socket.close
          Thread.exit
        ensure
          @in_flight_mutex.synchronize { @in_flight_count -= 1 }
        end

        # VERIFY_PEER fails the handshake on a bad certificate, so one that is present is valid
        certificate = ssl_socket.peer_cert
        handle_accept(ssl_socket, username: CertificateAuthority.username(certificate), credential: certificate&.serial&.to_s)
      end
    end

    def at_capacity?
      client_count = @clients_mutex.synchronize { @clients.size }
      in_flight_count = @in_flight_mutex.synchronize { @in_flight_count }
      (client_count + in_flight_count) >= MAX_CONNECTIONS
    end

    def ssl_context
      @ssl_context ||= begin
        config = RubyTAK.configuration
        [config.ca_crt_path, config.server_crt_path, config.server_key_path].each do |path|
          next if path.exist?

          raise Error, "#{path} not found. Create it with: ruby_tak certificate ca && ruby_tak certificate server"
        end
        ServerCertificate.problems.each { logger.warn("CERTIFICATE: #{it}") }
        context = OpenSSL::SSL::SSLContext.new
        context.cert = OpenSSL::X509::Certificate.new(File.read(config.server_crt_path))
        context.key = OpenSSL::PKey::RSA.new(File.read(config.server_key_path))
        # Enrolled clients identify themselves with a certificate from our CA. It stays
        # optional because other clients send an <auth> message instead.
        context.verify_mode = OpenSSL::SSL::VERIFY_PEER
        context.ca_file = config.ca_crt_path.to_s
        context.client_ca = [OpenSSL::X509::Certificate.new(File.read(config.ca_crt_path))]
        # OpenSSL rejects resumed sessions without this when verifying clients. The
        # stdlib signature wrongly says Integer.
        context.session_id_context = "ruby_tak" # steep:ignore ArgumentTypeMismatch
        context
      end
    end

    def handle_accept(socket, username: nil, credential: nil)
      if at_capacity?
        logger.warn("MAX_CONNECTIONS reached, rejecting connection")
        socket.close
        return
      end

      client = Client.new(socket)
      client_count = @clients_mutex.synchronize do
        @clients << client
        @clients.size
      end
      logger.debug("Client count: #{client_count}")
      authenticated(client, username, credential: credential) if username
      start_writer(client)
      Thread.start(client) do |c|
        logger.debug("ACCEPT: #{c.uid}")
        loop do
          data = c.readpartial(4096)
          c.touch
          messages = c.extract_messages(data)
          messages.each { |msg| handle_data(c, msg) }
        rescue IOError, SystemCallError, OpenSSL::SSL::SSLError => e
          logger.debug("Client disconnected: #{c.uid} #{e.class}")
          handle_disconnect(c)
          Thread.exit
        rescue StandardError => e
          logger.error("Client error: #{c.uid} #{e.class} #{e.message}")
          logger.error(e.backtrace&.join("\n") || "(no backtrace)")
          handle_disconnect(c)
          Thread.exit
        end
      end
    end

    def start_writer(client)
      Thread.start do
        client.run_writer
      rescue IOError, SystemCallError, OpenSSL::SSL::SSLError, Timeout::Error => e
        logger.debug("Write failed to #{client.uid}: #{e.class}")
        handle_disconnect(client)
      end
    end

    def handle_data(client, data)
      return if client.closed? # by an earlier message

      logger.debug { "RECV: #{client.uid} #{data.scrub.gsub(/password\s*=\s*("[^"]*"|'[^']*')/, "password=[REDACTED]")}" }

      message = Message.new(data)

      unless client.authenticated? || message.name == "auth"
        logger.warn("UNAUTHENTICATED: #{client.uid} sent #{message.name} before authenticating")
        handle_disconnect(client)
        return
      end

      case message.name
      when "event" then handle_event(client, message)
      when "auth" then handle_auth(client, message)
      else
        logger.warn("Unknown message type: #{message.name} #{data.inspect}")
      end
    end

    def handle_disconnect(client)
      result, client_count = @clients_mutex.synchronize do
        [@clients.delete?(client), @clients.size]
      end
      return unless result

      logger.info("DISCONNECT: #{client.uid}")
      logger.debug("Client count: #{client_count}")
      close(client)
      announce_disconnect(client)
    end

    def close(client)
      client.close
    rescue StandardError
      nil
    end

    def announce_disconnect(client)
      position = client.position
      return if position.nil?

      peers = peers_of(client)
      return if peers.any? { it.uid == client.uid } # already back on a new connection

      notice = Message.new(MessageBuilder.disconnected(position))
      peers.each { deliver(it, notice) }
    rescue Ox::Error => e
      logger.warn("Can't tell others that #{client.uid.inspect} left: #{e.message}")
    end

    def handle_event(client, message)
      if message.ident?
        logger.debug("IDENT: #{client.uid} -> #{message}")
      elsif message.ping?
        logger.debug("PING: #{client.uid}")
      else
        logger.debug("EVENT: #{client.uid} -> #{message}")
      end
      return handle_protocol(client, message) if message.attributes[:type].to_s.start_with?("t-x-takp-")

      client.user = message if message.ident?
      client.track(message)

      return handle_ping(client, message) if message.ping?

      record_for_missions(client, message)
      if message.marti?
        send_to_dests(client, message)
      else
        broadcast(message, client)
      end
    end

    def send_to_dests(client, message)
      dests = message.marti_dests
      recipients = authenticated_clients.select do |c|
        c.shares_group?(client) && dests.any? { |dest| addressed_to?(c, dest) }
      end
      # A reconnected client may still have a dead connection. Clients are in
      # connection order, so the newest one for each uid wins. Only among
      # those of one user, or someone could take over messages by copying a uid.
      recipients = recipients.to_h { [[it.username, it.uid], it] }.values
      logger.debug("MARTI: no connected recipient for #{dests} FROM #{client.uid}") if recipients.empty?

      recipients.each do |recipient|
        logger.debug("SEND: MARTI: #{recipient.uid} <- #{message} FROM #{client.uid}")
        deliver(recipient, message)
      end
    end

    # iTAK adds an item to a mission with an HTTPS request, and ATAK by naming the
    # mission as the destination of the event
    def record_for_missions(client, message)
      dests = message.marti_dests
      groups = client.access_groups.select { dests.empty? } # only its recipients may see a direct message
      username = client.username
      @missions.record(message, username: username, uid: client.uid.to_s, groups: groups)
      dests.filter_map { it[:mission] }.each do |name|
        mission = @missions.find(name)
        next logger.warn("MISSION: #{client.uid} can't add to #{name.inspect}") unless mission&.writer?(username) && message.attributes[:uid]

        mission = @missions.add_item(mission, message.attributes[:uid], client.uid.to_s, username: username, groups: groups)
        send_to_mission(message, mission, true, client.uid)
      end
    rescue Missions::Invalid => e
      logger.warn("MISSION: #{client.uid}: #{e.message}")
    end

    # The client that caused the message knows already
    def send_to_mission(message, mission, subscribers_only, uid)
      recipients = authenticated_clients.select do |client|
        next false if client.uid == uid || !mission.visible_to?(client.username, client.access_groups)

        !subscribers_only || mission.subscription(client.username, client.uid.to_s)
      end
      recipients.each { deliver(it, message) }
    end

    # Callsigns aren't unique, so they only count when there is no uid
    def addressed_to?(client, dest)
      return client.uid == dest[:uid] if dest[:uid]

      !dest[:callsign].nil? && client.callsign == dest[:callsign]
    end

    def authenticated_clients
      @clients_mutex.synchronize { @clients.select(&:authenticated?).to_a }
    end

    # The other clients that may see this client, and that it may see
    def peers_of(client)
      authenticated_clients.select { it != client && it.shares_group?(client) }
    end

    def deliver(client, message)
      client.deliver(message)
    rescue TakProtocol::Invalid => e
      logger.debug("SKIPPED: #{client.uid} can't be sent #{message}: #{e.message}")
    rescue Client::TooSlow
      logger.warn("TOO SLOW: #{client.uid}")
      # Closing waits for the write in progress, which must not hold up the sender
      Thread.start { handle_disconnect(client) }
    end

    def authenticated(client, username, uid = nil, credential: nil)
      offer_protobuf = RubyTAK.configuration.protobuf && !client.authenticated? # only once per connection
      client.authenticate!(username: username, uid: uid, groups: Users.groups(username), credential: credential)
      deliver(client, Message.new(MessageBuilder.protocol_control("t-x-takp-v", "TakProtocolSupport", { version: 1 }))) if offer_protobuf
      peers_of(client).to_h { [it.uid, it] }.each_value do |peer|
        position = peer.position
        deliver(client, position) unless position.nil? || position.stale? || peer.closed?
      end
    end

    # Negotiation is between the client and the server, so it is never relayed
    def handle_protocol(client, message)
      version = message.requested_protocol
      return if version.nil?

      accepted = RubyTAK.configuration.protobuf && version == "1"
      logger.debug("PROTOCOL: #{client.uid} asked for version #{version}, accepted: #{accepted}")
      response = Message.new(MessageBuilder.protocol_control("t-x-takp-r", "TakResponse", { status: accepted }))
      accepted ? client.switch_to_protobuf(response) : deliver(client, response)
    end

    def handle_auth(client, message)
      # <?xml version=\"1.0\"?>\n<auth><cot username=\"piotr\" password=\"password\" uid=\"ANDROID-82cd68af1fb8fd80\"/></auth>
      if message.cot.nil?
        logger.error("AUTH: #{client.uid} -> FAILED, malformed auth message (no cot)")
        handle_disconnect(client)
        return
      end

      username, password, uid = message.cot.attributes.values_at(:username, :password, :uid)

      credential = Users.password_credential(username)
      if Users.login?(username, password, client.remote_addr.to_s)
        logger.debug("AUTH: #{client.uid} -> #{username}@#{uid}")
        authenticated(client, username, uid, credential: credential)
      else
        logger.error("AUTH: #{client.uid} -> #{username} FAILED, incorrect username or password")
        handle_disconnect(client)
      end
    end

    def handle_ping(client, _ping)
      logger.debug("PONG: #{client.uid}")
      deliver(client, Message.new(MessageBuilder.pong))
    end

    def broadcast(message, source_client)
      logger.debug "BROADCAST: #{source_client.uid} -> #{message}"

      peers_of(source_client).each { deliver(it, message) }
    end
  end
end
