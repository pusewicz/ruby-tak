# frozen_string_literal: true

require "test_helper"

class ConfigurationTest < Minitest::Test
  def setup
    RubyTAK.instance_variable_set(:@configuration, RubyTAK::Configuration.new)
  end

  def test_ca_crt_default
    assert_equal "ruby_tak-ca.crt", configuration.ca_crt
  end

  def test_ca_crt=
    configuration.ca_crt = "ca.crt"

    assert_equal "ca.crt", configuration.ca_crt
  end

  def test_ca_key_default
    assert_equal "ruby_tak-ca.key", configuration.ca_key
  end

  def test_ca_key=
    configuration.ca_key = "ca.key"

    assert_equal "ca.key", configuration.ca_key
  end

  def test_ca_crt_path
    assert_path_equal("certs/ruby_tak-ca.crt", configuration.ca_crt_path)
  end

  def test_server_crt_default
    assert_equal "ruby_tak-server.crt", configuration.server_crt
  end

  def test_server_crt=
    configuration.server_crt = "server.crt"

    assert_equal "server.crt", configuration.server_crt
  end

  def test_server_key_default
    assert_equal "ruby_tak-server.key", configuration.server_key
  end

  def test_server_key=
    configuration.server_key = "server.key"

    assert_equal "server.key", configuration.server_key
  end

  def test_server_crt_path
    assert_path_equal("certs/ruby_tak-server.crt", configuration.server_crt_path)
  end

  def test_server_key_path
    assert_path_equal("certs/ruby_tak-server.key", configuration.server_key_path)
  end

  def test_server_p12_default
    assert_equal "ruby_tak-server.p12", configuration.server_p12
  end

  def test_server_p12_path
    assert_path_equal("certs/ruby_tak-server.p12", configuration.server_p12_path)
  end

  def test_data_package_dir
    dir = configuration.data_package_dir

    assert_equal Pathname.new(File.join(Dir.home, ".local/share/ruby_tak/data_packages")), dir
    assert_predicate dir, :directory?
  end

  def test_cot_ssl_port_default
    assert_equal 8089, configuration.cot_ssl_port
  end

  def test_cot_ssl_port=
    configuration.cot_ssl_port = 1234

    assert_equal 1234, configuration.cot_ssl_port
  end

  def test_cot_ssl_port_range
    assert_raises(RubyTAK::Configuration::ArgumentError) { configuration.cot_ssl_port = 0 }
    assert_raises(RubyTAK::Configuration::ArgumentError) { configuration.cot_ssl_port = 65_536 }
  end

  def test_cert_enrollment_port_default
    assert_equal 8446, configuration.cert_enrollment_port
  end

  def test_cert_enrollment_port=
    configuration.cert_enrollment_port = 1234

    assert_equal 1234, configuration.cert_enrollment_port
  end

  def test_cert_enrollment_port_range
    assert_raises(RubyTAK::Configuration::ArgumentError) { configuration.cert_enrollment_port = 0 }
    assert_raises(RubyTAK::Configuration::ArgumentError) { configuration.cert_enrollment_port = 65_536 }
  end

  def test_api_port
    assert_equal 8443, configuration.api_port
    assert_equal 1234, RubyTAK::Configuration.new({ "API_PORT" => "1234" }).api_port
    assert_raises(RubyTAK::Configuration::ArgumentError) { configuration.api_port = 65_536 }
  end

  def test_hostname_default
    assert_equal Socket.gethostname, configuration.hostname
  end

  def test_configure
    RubyTAK.configure do |conf|
      conf.cot_ssl_port = 1111
      conf.ca_crt = "ca.crt"
      conf.ca_key = "ca.key"
    end

    assert_equal 1111, configuration.cot_ssl_port
    assert_path_equal "certs/ca.crt", configuration.ca_crt_path
    assert_path_equal "certs/ca.key", configuration.ca_key_path
  end

  def test_storage_limit
    assert_equal 2 * 1024 * 1024, RubyTAK::Configuration.new("STORAGE_LIMIT_MB" => "2").storage_limit
    assert_raises(RubyTAK::Configuration::ArgumentError) { RubyTAK::Configuration.new("STORAGE_LIMIT_MB" => "0") }
  end

  private

  def assert_path_equal(expected, actual)
    expected = Pathname.new(File.join(Dir.home, ".config/ruby_tak/", expected))

    assert_equal expected, actual, "Expected configuration setting #{actual} to equal #{expected}"
  end

  def configuration
    RubyTAK.configuration
  end
end
