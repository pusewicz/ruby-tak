# frozen_string_literal: true

require "test_helper"

class ServerCertificateTest < Minitest::Test
  def with_certificates
    Dir.mktmpdir do |dir|
      config = RubyTAK.configuration
      config.stub :certs_dir, Pathname.new(dir) do
        capture_io { %w[ca server].each { RubyTAK::CLI.new.run(["certificate", it]) } }
        yield config
      end
    end
  end

  def problems(...)
    RubyTAK::ServerCertificate.problems(...)
  end

  def test_a_new_certificate_has_no_problems
    with_certificates { assert_empty problems }
  end

  def test_expiry
    with_certificates do
      assert_empty problems(Time.now + (699 * 86_400))
      assert_match(/expires on/, problems(Time.now + (701 * 86_400)).first)
    end
  end

  def test_new_address
    with_certificates do
      Socket.stub(:ip_address_list, [Addrinfo.ip("203.0.113.10")]) { assert_match(/203.0.113.10/, problems.first) }
    end
  end

  def test_another_ca
    with_certificates do |config|
      config.ca_crt_path.delete
      capture_io { RubyTAK::CLI.new.run(%w[certificate ca]) }

      assert_match(/not signed by the current CA/, problems.first)
    end
  end
end
