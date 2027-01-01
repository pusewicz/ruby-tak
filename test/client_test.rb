# frozen_string_literal: true

require "test_helper"

class ClientTest < Minitest::Test
  # A fake socket whose #write and #close each take measurable time,
  # so concurrent callers would overlap unless Client serializes access.
  class SlowSocket
    attr_reader :max_concurrent

    def initialize
      @in_flight = 0
      @max_concurrent = 0
      @mutex = Mutex.new
    end

    def peeraddr
      ["AF_INET", 12_345, "localhost", "127.0.0.1"]
    end

    def write(_data)
      track { sleep 0.05 }
    end

    def close
      track { sleep 0.05 }
    end

    private

    def track
      @mutex.synchronize do
        @in_flight += 1
        @max_concurrent = [@max_concurrent, @in_flight].max
      end
      yield
      @mutex.synchronize { @in_flight -= 1 }
    end
  end

  def create_client
    mock_socket = Minitest::Mock.new
    mock_socket.expect :peeraddr, ["AF_INET", 12_345, "localhost", "127.0.0.1"]
    RubyTAK::Client.new(mock_socket)
  end

  def test_extract_messages_raises_on_buffer_overflow
    client = create_client
    client.authenticate!(username: "rubytak", uid: "A", groups: [])
    huge_data = "a" * (RubyTAK::Client::MAX_BUFFER_SIZE + 1)

    error = assert_raises(RuntimeError) { client.extract_messages(huge_data) }

    assert_match(/Buffer overflow/, error.message)
  end

  def test_clients_get_a_small_buffer_until_they_authenticate
    client = create_client
    data = "a" * (RubyTAK::Client::MAX_LOGIN_SIZE + 1)

    assert_raises(RuntimeError) { client.extract_messages(data) }
    client.authenticate!(username: "rubytak", uid: "A", groups: [])

    assert_empty client.extract_messages(data)
  end

  def test_extract_messages_finds_an_end_tag_split_at_any_point
    message = "<event></event>"
    (1...message.bytesize).each do |split|
      client = create_client
      messages = client.extract_messages("<event/>#{message[0...split]}") + client.extract_messages(message[split..])

      assert_equal ["<event/>#{message}"], messages
    end
  end

  def test_huge_positions_are_not_kept_for_others
    client = create_client
    client.authenticate!(username: "rubytak", uid: "A", groups: [])
    client.track(RubyTAK::Message.new(%(<event uid="A" type="a-f-G"><detail>#{"x" * RubyTAK::Client::MAX_POSITION_SIZE}</detail></event>)))

    assert_nil client.position
  end

  def ident(uid, callsign)
    RubyTAK::Message.new(%(<event uid="#{uid}"><detail><contact callsign="#{callsign}"/><__group name="Cyan"/><takv/></detail></event>))
  end

  def test_extract_messages_returns_utf8_when_a_character_is_split_across_reads
    client = create_client
    bytes = "<event>Zoë</event>".b
    split = bytes.index("\xC3".b) + 1

    assert_empty client.extract_messages(bytes[0...split])
    assert_equal ["<event>Zoë</event>"], client.extract_messages(bytes[split..])
  end

  def test_user_updates_callsign_for_the_same_uid
    client = create_client
    client.user = ident("A", "Alpha")
    client.user = ident("A", "Renamed")

    assert_equal %w[A Renamed], [client.uid, client.callsign]
  end

  def test_user_ignores_events_relayed_for_someone_else
    client = create_client
    client.user = ident("A", "Alpha")
    client.user = ident("B", "Bravo")

    assert_equal %w[A Alpha], [client.uid, client.callsign]
  end

  def test_authenticate_without_uid_keeps_the_generated_one
    client = create_client
    client.authenticate!(username: "rubytak", uid: nil)

    assert_predicate client, :authenticated?
    assert_match(/\A__ANONYMOUS/, client.uid)
  end

  def test_write_serializes_concurrent_writers
    socket = SlowSocket.new
    client = RubyTAK::Client.new(socket)

    threads = Array.new(5) { Thread.new { client.write("data") } }
    threads.each(&:join)

    assert_equal 1, socket.max_concurrent
  end

  def test_close_is_mutually_exclusive_with_write
    socket = SlowSocket.new
    client = RubyTAK::Client.new(socket)

    write_thread = Thread.new { client.write("data") }
    sleep 0.01
    close_thread = Thread.new { client.close }
    [write_thread, close_thread].each(&:join)

    assert_equal 1, socket.max_concurrent
  end
end
