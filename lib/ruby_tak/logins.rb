# frozen_string_literal: true

require "openssl"
require "securerandom"

module RubyTAK
  # Checks passwords without letting strangers slow the server down. Hashing takes
  # about 0.1 seconds, during which Ruby runs no other thread.
  class Logins
    MAX_FAILURES = 10 # per address and minute
    WINDOW = 60 # seconds
    MAX_REMEMBERED = 1000

    def initialize
      @mutex = Mutex.new
      @failures = {} #: Hash[String, Array[Time]]
      @key = SecureRandom.bytes(32)
      @remembered = {} #: Hash[String, bool]
    end

    # The block does the actual check. It is skipped for an address with too many
    # failures, and for credentials that were right before. The fingerprint has to
    # change with the account, so that an old password isn't remembered.
    def check(address, *fingerprint)
      @mutex.synchronize do
        id = OpenSSL::HMAC.hexdigest("SHA256", @key, fingerprint.map { it.to_s.b }.join("\0"))
        next true if @remembered.key?(id)

        now = Time.now
        @failures.each_value { |times| times.reject! { now - it > WINDOW } }
        @failures.delete_if { |_, times| times.empty? }
        next false if @failures.fetch(address, []).size >= MAX_FAILURES

        if yield
          @remembered.clear if @remembered.size >= MAX_REMEMBERED
          @remembered[id] = true
        else
          (@failures[address] ||= []) << now
          false
        end
      end
    end
  end
end
