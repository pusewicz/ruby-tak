# frozen_string_literal: true

require "test_helper"
require "openssl"

class CertificateAuthorityTest < Minitest::Test
  def setup
    RubyTAK.instance_variable_set(:@configuration, RubyTAK::Configuration.new)
  end

  def test_sign_client_csr_returns_a_cert_verifiable_by_the_ca
    with_ca do |ca, ca_cert|
      csr = build_csr("test-client")

      signed = ca.sign_client_csr(csr.to_pem, username: "rubytak")

      assert signed.verify(ca_cert.public_key)
    end
  end

  def test_sign_client_csr_sets_client_auth_extended_key_usage
    with_ca do |ca, _ca_cert|
      csr = build_csr("test-client")

      signed = ca.sign_client_csr(csr.to_pem, username: "rubytak")
      eku = signed.extensions.find { |ext| ext.oid == "extendedKeyUsage" }

      assert_match(/TLS Web Client Authentication/, eku.value)
    end
  end

  def test_sign_client_csr_raises_for_a_csr_with_an_invalid_signature
    with_ca do |ca, _ca_cert|
      csr = build_csr("test-client")
      tampered = OpenSSL::X509::Request.new(csr.to_der)
      tampered.subject = OpenSSL::X509::Name.parse("/CN=tampered")

      assert_raises(RubyTAK::CertificateAuthority::InvalidCSR) { ca.sign_client_csr(tampered.to_pem, username: "rubytak") }
    end
  end

  def test_sign_client_csr_replaces_the_requested_name_with_the_username
    with_ca do |ca, _ca_cert|
      signed = ca.sign_client_csr(build_csr("admin").to_pem, username: "rubytak")

      assert_equal "/O=RubyTAK/C=US/CN=rubytak", signed.subject.to_s
      assert_equal "rubytak", RubyTAK::CertificateAuthority.username(signed)
    end
  end

  def test_sign_client_csr_accepts_elliptic_curve_keys
    with_ca do |ca, ca_cert|
      csr = build_csr("x", key: OpenSSL::PKey::EC.generate("prime256v1"))

      assert ca.sign_client_csr(csr.to_pem, username: "rubytak").verify(ca_cert.public_key)
    end
  end

  def test_sign_client_csr_rejects_weak_and_unsupported_keys
    with_ca do |ca, _ca_cert|
      [OpenSSL::PKey::RSA.new(1024), OpenSSL::PKey.generate_key("ED25519")].each do |key|
        csr = build_csr("x", key: key)

        assert_raises(RubyTAK::CertificateAuthority::InvalidCSR) { ca.sign_client_csr(csr.to_pem, username: "rubytak") }
      end
    end
  end

  def test_username_is_nil_without_a_certificate_or_an_account
    with_ca do |ca, _ca_cert|
      RubyTAK::Users.add("removed", "pw")
      signed = ca.sign_client_csr(build_csr("x").to_pem, username: "removed")

      assert_equal "removed", RubyTAK::CertificateAuthority.username(signed)
      RubyTAK::Users.remove("removed")

      assert_nil RubyTAK::CertificateAuthority.username(signed)
      assert_nil RubyTAK::CertificateAuthority.username(nil)
    end
  end

  def test_username_ignores_certificates_from_before_an_account_was_added
    with_ca do |ca, _ca_cert|
      RubyTAK::Users.add("again", "pw")
      signed = ca.sign_client_csr(build_csr("x").to_pem, username: "again")
      RubyTAK::Users.remove("again")
      RubyTAK::Users.add("again", "pw")

      assert_nil RubyTAK::CertificateAuthority.username(signed)
    ensure
      RubyTAK::Users.remove("again")
    end
  end

  private

  def build_csr(common_name, key: OpenSSL::PKey::RSA.new(2048))
    csr = OpenSSL::X509::Request.new
    csr.version = 0
    csr.subject = OpenSSL::X509::Name.parse("/CN=#{common_name}/O=RubyTAK/C=US")
    csr.public_key = key
    csr.sign(key, key.oid == "ED25519" ? nil : OpenSSL::Digest.new("SHA256"))
    csr
  end

  def with_ca
    Dir.mktmpdir do |tmpdir|
      config = RubyTAK.configuration
      config.stub :certs_dir, Pathname.new(tmpdir) do
        capture_io { RubyTAK::CLI.new.run(%w[certificate ca]) }

        ca_cert = OpenSSL::X509::Certificate.new(File.read(config.ca_crt_path))
        yield RubyTAK::CertificateAuthority.new(config: config), ca_cert
      end
    end
  end
end
