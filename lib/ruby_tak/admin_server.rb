# frozen_string_literal: true

require "json"
require "openssl"
require "securerandom"
require "socket"
require "time"

module RubyTAK
  # The web UI in web/ and the JSON API behind it. Only admins can sign in. While
  # there is no admin, whoever has the link from the terminal can become one.
  class AdminServer < HTTPSServer
    class Invalid < RubyTAK::Error; end

    Session = Data.define(:username, :password_hash, :expires_at)

    WEB_ROOT = File.expand_path("../../web", __dir__.to_s)
    FILES = {
      "/" => ["index.html", "text/html; charset=utf-8"],
      "/app.css" => ["app.css", "text/css; charset=utf-8"],
      "/app.js" => ["app.js", "text/javascript; charset=utf-8"],
      "/camo-arid.svg" => ["camo-arid.svg", "image/svg+xml"],
      "/camo-black.svg" => ["camo-black.svg", "image/svg+xml"]
    }.freeze #: Hash[String, [String, String]]
    CA_PATH = "/ruby_tak-ca.crt"
    PUBLIC_ACTIONS = { "/api/setup" => :setup, "/api/login" => :login }.freeze
    ADMIN_ACTIONS = {
      "/api/logout" => :logout,
      "/api/users/add" => :add_user,
      "/api/users/password" => :change_password,
      "/api/users/groups" => :change_groups,
      "/api/users/revoke" => :revoke_certificates,
      "/api/users/remove" => :remove_user,
      "/api/clients/disconnect" => :disconnect_client,
      "/api/files/remove" => :remove_file
    }.freeze
    HEADERS = {
      "Content-Security-Policy" => "default-src 'none'; script-src 'self'; style-src 'self'; img-src 'self'; connect-src 'self'; " \
                                   "form-action 'self'; base-uri 'none'; frame-ancestors 'none'",
      "X-Content-Type-Options" => "nosniff",
      "Referrer-Policy" => "no-referrer"
    }.freeze
    COOKIE = "__Host-ruby_tak" # the prefix makes browsers refuse one that was set without TLS
    SESSION_DURATION = 12 * 60 * 60 # seconds
    MAX_BODY_SIZE = 64 * 1024
    MIN_PASSWORD_LENGTH = 8
    MAX_TEXT_LENGTH = 100

    # The server knows the connected clients
    def initialize(server:, logger: RubyTAK.logger, packages: DataPackages.new)
      super(logger: logger)
      @tak_server = server
      @packages = packages
      @started_at = Time.now
      @setup_code = SecureRandom.hex(16)
      @sessions = {} #: Hash[String, Session]
      @sessions_mutex = Mutex.new
    end

    private

    def port
      RubyTAK.configuration.admin_port
    end

    def options
      { StartCallback: -> { announce } }
    end

    def mount(server)
      server.mount_proc("/") do |req, res|
        HEADERS.each { |name, value| res[name] = value }
        handle(req, res)
      rescue WEBrick::HTTPStatus::RequestEntityTooLarge
        raise
      rescue WEBrick::HTTPStatus::ClientError => e
        fail_with(res, e.code, e.message)
      rescue RubyTAK::Error => e
        fail_with(res, 422, e.message)
      end
    end

    def handle(req, res)
      return perform(req, res) if req.request_method == "POST"

      case req.path
      when "/api/state" then json(res, state(admin(req)))
      when CA_PATH then send_file(res, RubyTAK.configuration.ca_crt_path.to_s, "application/x-x509-ca-cert")
      else
        name, type = FILES.fetch(req.path) { raise WEBrick::HTTPStatus::NotFound, "Not found" }
        send_file(res, File.join(WEB_ROOT, name), type)
      end
    end

    def perform(req, res)
      # Keeps other websites from acting in the name of a signed-in admin. Browsers
      # don't let pages set this header themselves.
      raise WEBrick::HTTPStatus::Forbidden, "This browser is too old, or the request came from another site" unless req["Sec-Fetch-Site"] == "same-origin"

      if (action = PUBLIC_ACTIONS[req.path])
        username = send(action, req, res, parse(req))
      elsif (action = ADMIN_ACTIONS[req.path])
        username = admin(req) || raise(WEBrick::HTTPStatus::Unauthorized, "Sign in again to continue")
        send(action, req, res, parse(req), username)
        username = nil if action == :logout
      else
        raise WEBrick::HTTPStatus::NotFound, "Not found"
      end
      json(res, state(username))
    end

    def setup(req, res, params)
      raise Invalid, "The setup is already done. Sign in instead." unless setup?
      raise Invalid, "This setup link is not valid. Open the newest one from the terminal." unless OpenSSL.secure_compare(text(params, "code"), @setup_code)

      username = text(params, "username")
      if Users.exist?(username)
        check_login(req, username, params)
        Users.change_groups(username, Users.groups(username) | [Users::ADMIN_GROUP])
      else
        Users.add(username, new_password(params), groups: [Users::DEFAULT_GROUP, Users::ADMIN_GROUP])
      end
      logger.info("ADMIN: #{username} completed the setup")
      start_session(res, username)
    end

    def login(req, res, params)
      username = text(params, "username")
      check_login(req, username, params)
      raise Invalid, "'#{username}' is not an admin" unless Users.admin?(username)

      logger.info("ADMIN: #{username} signed in from #{req.peeraddr.last}")
      start_session(res, username)
    end

    def logout(req, res, _params, _admin)
      @sessions_mutex.synchronize { @sessions.delete(session_id(req)) }
      cookie(res, "", 0)
    end

    def add_user(_req, _res, params, admin)
      username = text(params, "username")
      Users.add(username, new_password(params), groups: groups(params))
      logger.info("ADMIN: #{admin} added the user #{username}")
    end

    def change_password(_req, res, params, admin)
      username = text(params, "username")
      Users.change_password(username, new_password(params))
      logger.info("ADMIN: #{admin} changed the password of #{username}")
      @tak_server.apply_user_changes
      start_session(res, admin) if username == admin # the old password's sessions just ended
    end

    def change_groups(_req, _res, params, admin)
      username = text(params, "username")
      raise Invalid, "You can't take away your own admin access" if username == admin && params["admin"] != true
      return if groups(params).sort == Users.groups(username).sort

      Users.change_groups(username, groups(params))
      logger.info("ADMIN: #{admin} changed the groups of #{username}")
      @tak_server.apply_user_changes
    end

    def revoke_certificates(_req, _res, params, admin)
      username = text(params, "username")
      Users.revoke_certificates(username)
      logger.info("ADMIN: #{admin} revoked the certificates of #{username}")
      @tak_server.apply_user_changes
    end

    def remove_user(_req, _res, params, admin)
      username = text(params, "username")
      raise Invalid, "You can't remove yourself" if username == admin

      Users.remove(username)
      logger.info("ADMIN: #{admin} removed the user #{username}")
      @tak_server.apply_user_changes
    end

    def disconnect_client(_req, _res, params, admin)
      logger.info("ADMIN: #{admin} disconnected a client")
      @tak_server.disconnect(@tak_server.clients.select { it.object_id.to_s == text(params, "id") })
    end

    def remove_file(_req, _res, params, admin)
      hash = text(params, "hash")
      raise Invalid, "This file was already removed" unless @packages.remove(hash)

      logger.info("ADMIN: #{admin} removed the file #{hash}")
    end

    def setup?
      Users.all.none? { |username, _| Users.admin?(username) }
    end

    def check_login(req, username, params)
      return if Users.login?(username, text(params, "password"), req.peeraddr.last)

      logger.warn("AUTH FAILED #{username.inspect} for the web UI from #{req.peeraddr.last}")
      raise Invalid, "Wrong username or password. After #{Logins::MAX_FAILURES} failed attempts you have to wait a minute."
    end

    def new_password(params)
      password = text(params, "password")
      raise Invalid, "The password needs at least #{MIN_PASSWORD_LENGTH} characters" if password.length < MIN_PASSWORD_LENGTH

      password
    end

    # Admin access is a group too, but the web UI shows it as a setting of its own
    def groups(params)
      names = [*params["groups"]].map { it.to_s.strip }.reject(&:empty?)
      raise Invalid, "A group name can have up to #{MAX_TEXT_LENGTH} characters" if names.any? { it.length > MAX_TEXT_LENGTH }

      Users.normalize(names - [Users::ADMIN_GROUP]) + (params["admin"] == true ? [Users::ADMIN_GROUP] : [])
    end

    def text(params, name)
      params[name].to_s
    end

    def parse(req)
      body = read_body(req, MAX_BODY_SIZE).force_encoding(Encoding::UTF_8)
      params = JSON.parse(body) if body.valid_encoding?
      params.is_a?(Hash) ? params : raise(WEBrick::HTTPStatus::BadRequest, "Expected a JSON object")
    rescue JSON::ParserError
      raise WEBrick::HTTPStatus::BadRequest, "Expected a JSON object"
    end

    def start_session(res, username)
      id = SecureRandom.hex(32)
      session = Session.new(username: username, password_hash: password_hash(username), expires_at: Time.now + SESSION_DURATION)
      @sessions_mutex.synchronize do
        @sessions.delete_if { |_, other| other.expires_at < Time.now }
        @sessions[id] = session
      end
      cookie(res, id, SESSION_DURATION)
      username
    end

    # Who is signed in. A new password or losing admin access ends the session.
    def admin(req)
      session = @sessions_mutex.synchronize { @sessions[session_id(req)] }
      return if session.nil? || session.expires_at < Time.now

      username = session.username
      username if Users.admin?(username) && password_hash(username) == session.password_hash
    end

    def password_hash(username)
      Users.all.dig(username, "hash")
    end

    def session_id(req)
      req.cookies.find { it.name == COOKIE }&.value.to_s
    end

    def cookie(res, value, max_age)
      res["Set-Cookie"] = "#{COOKIE}=#{value}; Path=/; Max-Age=#{max_age}; Secure; HttpOnly; SameSite=Strict"
    end

    # Everything the web UI shows. Strangers only learn whether there is an admin yet.
    def state(username)
      public_state = { setup: setup?, username: username }
      return public_state if username.nil?

      public_state.merge(
        server: describe_server,
        clients: @tak_server.clients.select(&:authenticated?).map { describe_client(it) },
        users: Users.all.map { |name, user| describe_user(name, user) },
        files: @packages.all.reverse.map { |package| describe_file(package) }
      )
    end

    def describe_server
      config = RubyTAK.configuration
      {
        version: VERSION,
        started_at: @started_at.utc.iso8601,
        addresses: addresses + [config.hostname],
        ports: { streaming: config.cot_ssl_port, enrollment: config.cert_enrollment_port, files: config.api_port, admin: config.admin_port },
        storage_limit: config.storage_limit,
        certificates: { ca: expiry(config.ca_crt_path), server: expiry(config.server_crt_path) }
      }
    end

    def expiry(path)
      OpenSSL::X509::Certificate.new(File.read(path)).not_after&.utc&.iso8601
    end

    def describe_client(client)
      {
        id: client.object_id.to_s,
        uid: clean(client.uid),
        callsign: clean(client.callsign),
        team: clean(client.group),
        username: client.username,
        groups: client.access_groups,
        address: client.remote_addr,
        connected_at: client.connected_at.utc.iso8601,
        last_activity_at: client.last_activity_at.utc.iso8601
      }
    end

    def describe_user(name, user)
      {
        name: name,
        groups: user["groups"] - [Users::ADMIN_GROUP],
        admin: user["groups"].include?(Users::ADMIN_GROUP),
        devices: (user["certificates"] || {}).count { |_, expires_at| expires_at > Time.now.to_i }
      }
    end

    def describe_file(package)
      {
        hash: package["hash"],
        name: package["name"],
        size: package["size"],
        submitter: package["submitter"],
        submitted_at: package["submitted_at"],
        private: package["tool"] == "private"
      }
    end

    # Clients can send anything, such as a huge callsign or one that isn't valid UTF-8
    def clean(text)
      text.to_s.dup.force_encoding(Encoding::UTF_8).scrub[0, MAX_TEXT_LENGTH]
    end

    def json(res, object)
      super
      res["Cache-Control"] = "no-store"
    end

    def fail_with(res, status, message)
      res.status = status
      json(res, { error: message })
    end

    def send_file(res, path, type)
      res.content_type = type
      res["Cache-Control"] = "no-cache"
      res.body = File.binread(path)
    end

    def addresses
      Socket.ip_address_list.select { it.ipv4? && !it.ipv4_loopback? }.map(&:ip_address).uniq
    end

    def announce
      urls = ["127.0.0.1", *addresses].map { "https://#{it}:#{port}/" }
      return logger.info("Web UI: #{urls.join(" ")}") unless setup?

      # The part after the # stays in the browser, so the code doesn't end up in any log
      logger << <<~BANNER

        ======================================================================

          Welcome to RubyTAK! Finish the setup in your browser:

        #{urls.map { "    #{it}#setup=#{@setup_code}" }.join("\n")}

          The first link works on this computer, the others on its network.
          Your browser will warn you about the certificate. That is expected,
          because RubyTAK signed it itself. Continue anyway.

          Whoever has this link can become the admin, so keep it private.

        ======================================================================

      BANNER
    end
  end
end
