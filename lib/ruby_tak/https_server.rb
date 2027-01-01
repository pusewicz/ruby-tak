# frozen_string_literal: true

require "base64"
require "json"
require "openssl"
require "webrick"
require "webrick/https"

module RubyTAK
  # What the HTTPS APIs have in common. Subclasses define #port and #mount.
  class HTTPSServer
    # IO-like adapter so WEBrick can log through RubyTAK's own logger.
    class LoggerIO
      def initialize(logger)
        @logger = logger
      end

      def <<(message)
        text = message.to_s.chomp
        # Clients probe the port or refuse the certificate all the time. WEBrick
        # logs a backtrace for that, which hides what happened.
        text = "TLS handshake failed: the client hung up or refused the certificate (#{text.lines.first.to_s.strip})" if text.include?("SSL_accept")
        # Browsers do this whenever they close a connection
        return self if text.include?("SSL_read: unexpected eof")

        @logger.info(text)
        self
      end
    end

    attr_reader :logger

    def initialize(logger: RubyTAK.logger)
      @logger = logger
    end

    def start
      config = RubyTAK.configuration
      server = WEBrick::HTTPServer.new(
        {
          Port: port,
          BindAddress: "0.0.0.0",
          SSLEnable: true,
          SSLCertificate: OpenSSL::X509::Certificate.new(File.read(config.server_crt_path)),
          SSLPrivateKey: OpenSSL::PKey::RSA.new(File.read(config.server_key_path)),
          Logger: WEBrick::Log.new(LoggerIO.new(logger), WEBrick::Log::WARN),
          AccessLog: [] #: Array[untyped]
        }.merge(options)
      )
      mount(server)
      logger.info("Starting #{self.class.name} on port #{port}")
      @server = server
      server.start
    end

    def shutdown
      @server&.shutdown
    end

    private

    def options
      {}
    end

    def with_auth(req, res)
      username = authenticate(req)
      return yield(username) if username

      res.status = 401
      res["WWW-Authenticate"] = 'Basic realm="RubyTAK"'
    end

    # Returns the username if the request carries valid credentials
    def authenticate(req)
      encoded = req["Authorization"].to_s.delete_prefix("Basic ")
      username, password = Base64.decode64(encoded).split(":", 2)
      return username if Users.login?(username, password, req.peeraddr.last)

      logger.warn("AUTH FAILED #{username.inspect} for #{req.path.inspect}")
      nil
    end

    def json(res, object)
      res.content_type = "application/json"
      res.body = JSON.generate(object)
    end

    # Query parameters. Clients disagree on creatorUid or CreatorUid.
    def params(req)
      WEBrick::HTTPUtils.parse_query(req.query_string).to_h { |key, value| [key.downcase, value.to_s] }
    end

    # Reads the body in pieces, so that a huge one is refused before it fills the memory
    def read_body(req, limit)
      raise WEBrick::HTTPStatus::RequestEntityTooLarge if req["Content-Length"].to_i > limit

      body = "".b
      req.body do |chunk|
        body << chunk
        raise WEBrick::HTTPStatus::RequestEntityTooLarge if body.bytesize > limit
      end
      body
    end
  end
end
