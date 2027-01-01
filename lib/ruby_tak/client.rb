# frozen_string_literal: true

require "securerandom"
require "timeout"

module RubyTAK
  class Client
    attr_reader :uid, :username, :remote_addr, :callsign, :group, :last_activity_at

    MAX_BUFFER_SIZE = 1024 * 1024 # 1MB
    WRITE_TIMEOUT = 5 # seconds

    def initialize(socket, authenticated: false)
      @socket = socket
      @socket_mutex = Mutex.new
      @remote_addr = socket.peeraddr.last
      @uid = "__ANONYMOUS-#{SecureRandom.hex(6)}-#{@remote_addr}"
      @last_activity_at = Time.now
      @buffer = "".b
      @authenticated = authenticated
      @identified = false
    end

    def authenticated?
      @authenticated
    end

    def authenticate!(username:, uid:)
      @username = username
      @uid = uid if uid && !@identified
      @authenticated = true
    end

    def readpartial(maxlen)
      @socket.readpartial(maxlen)
    end

    def write(data)
      @socket_mutex.synchronize { Timeout.timeout(WRITE_TIMEOUT) { @socket.write(data) } }
    end

    def close
      @socket_mutex.synchronize { @socket.close }
    end

    def touch
      @last_activity_at = Time.now
    end

    # The first identifying event decides who this connection is. Later ones only
    # update that identity, so relaying someone else's event doesn't take it over.
    def user=(event)
      uid = event.attributes[:uid]
      return if uid.nil? || (@identified && @uid != uid)

      @identified = true
      @callsign = event.contact&.attributes&.fetch(:callsign, nil)
      @group = event.group&.attributes&.fetch(:name, nil)
      @uid = uid
    end

    def extract_messages(data)
      @buffer << data
      if @buffer.bytesize > MAX_BUFFER_SIZE
        bytesize = @buffer.bytesize
        @buffer.clear
        raise "Buffer overflow: #{bytesize} bytes"
      end

      messages = [] #: Array[String]

      # Extract complete messages (ending with </event> or </auth>)
      while (match = @buffer.match(%r{(.*?</(?:event|auth)>)}m))
        # Sockets return binary strings, which never equal UTF-8 ones with non-ASCII characters
        messages << match[1].to_s.force_encoding(Encoding::UTF_8)
        @buffer = match.post_match
      end

      messages
    end
  end
end
