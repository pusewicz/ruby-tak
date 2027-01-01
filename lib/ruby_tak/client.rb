# frozen_string_literal: true

require "securerandom"
require "timeout"

module RubyTAK
  class Client
    class TooSlow < RubyTAK::Error; end

    # What the client logged in with, see Users.valid_credential?
    attr_reader :credential
    attr_accessor :access_groups
    attr_reader :uid, :username, :remote_addr, :callsign, :group, :connected_at, :last_activity_at, :position

    MAX_BUFFER_SIZE = 1024 * 1024 # 1MB
    MAX_LOGIN_SIZE = 16 * 1024 # before authenticating
    MAX_OUTBOX_SIZE = 32 * 1024 * 1024 # 32MB
    MAX_POSITION_SIZE = 64 * 1024
    MESSAGE_END = %r{</(?:event|auth)>}n
    WRITE_TIMEOUT = 5 # seconds

    def initialize(socket)
      @socket = socket
      @socket_mutex = Mutex.new
      @remote_addr = socket.peeraddr.last
      @uid = "__ANONYMOUS-#{SecureRandom.hex(6)}-#{@remote_addr}"
      @last_activity_at = Time.now
      @connected_at = Time.now
      @buffer = "".b
      @scanned = 0
      @closed = false
      @outbox = Queue.new
      @outbox_size = 0
      @outbox_mutex = Mutex.new
      @authenticated = false
      @identified = false
      @protobuf = false
      @access_groups = [] #: Array[String]
    end

    def closed?
      @closed
    end

    def waiting_to_authenticate_since?(time)
      !@authenticated && @connected_at < time
    end

    def authenticated?
      @authenticated
    end

    def authenticate!(username:, uid: nil, groups: [Users::DEFAULT_GROUP], credential: nil)
      @username = username
      @uid = uid if uid && !@identified
      @access_groups = groups
      @credential = credential
      @authenticated = true
    end

    # Groups assigned to the user on the server. Not to be confused with #group,
    # the team color that the client picks for itself.
    def shares_group?(other)
      access_groups.intersect?(other.access_groups)
    end

    def readpartial(maxlen)
      @socket.readpartial(maxlen)
    end

    # Queues a message for the writer thread, so that a slow client never holds up
    # the sender. Raises TooSlow if the client has fallen too far behind.
    def deliver(message)
      @outbox_mutex.synchronize { enqueue(@protobuf ? message.to_protobuf : message.to_s) }
    end

    # Sends a last message as XML. From then on both sides use the TAK Protocol.
    def switch_to_protobuf(response)
      @outbox_mutex.synchronize do
        enqueue(response.to_s)
        @protobuf = true
      end
    end

    # Writes queued messages until the client is closed
    def run_writer
      while (data = @outbox.pop)
        write(data)
        @outbox_mutex.synchronize { @outbox_size -= data.bytesize }
      end
    end

    def write(data)
      @socket_mutex.synchronize { Timeout.timeout(WRITE_TIMEOUT) { @socket.write(data) } }
    end

    def close
      @closed = true
      @outbox_mutex.synchronize do
        @outbox.clear
        @outbox.close
      end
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

    # Remembers where the client is, to show it to clients that connect later
    def track(event)
      @position = event if event.position? && event.attributes[:uid] == @uid && event.bytesize <= MAX_POSITION_SIZE
    end

    def extract_messages(data)
      @buffer << data
      if @buffer.bytesize > (@authenticated ? MAX_BUFFER_SIZE : MAX_LOGIN_SIZE)
        bytesize = @buffer.bytesize
        @buffer.clear
        raise "Buffer overflow: #{bytesize} bytes"
      end

      return extract_frames if @protobuf

      messages = [] #: Array[String]

      while (match = MESSAGE_END.match(@buffer, @scanned))
        # Sockets return binary strings, which never equal UTF-8 ones with non-ASCII characters
        size = match.end(0) #: Integer
        messages << @buffer.slice!(0, size).to_s.force_encoding(Encoding::UTF_8)
        @scanned = 0
      end
      # Next time, only look at what is new and the start of an end tag before it
      @scanned = [@buffer.bytesize - "</event".bytesize, 0].max

      messages
    end

    private

    def enqueue(data)
      return if @outbox.closed?
      raise TooSlow if @outbox_size + data.bytesize > MAX_OUTBOX_SIZE

      @outbox_size += data.bytesize
      @outbox << data
    end

    def extract_frames
      messages = [] #: Array[String]
      until @buffer.empty?
        raise TakProtocol::Invalid, "expected a TAK Protocol message" unless @buffer.getbyte(0) == TakProtocol::MAGIC

        size, start = TakProtocol.read_varint(@buffer, 1)
        break if size.nil? || start.nil? || @buffer.bytesize < start + size

        xml = TakProtocol.decode(@buffer.byteslice(start, size).to_s)
        messages << xml if xml
        @buffer = @buffer.byteslice((start + size)..).to_s
      end
      messages
    end
  end
end
