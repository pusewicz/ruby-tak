# frozen_string_literal: true

require "xdg"
require "socket"

module RubyTAK
  class Configuration
    class ArgumentError < ::ArgumentError; end

    attr_reader :storage_limit, :cot_ssl_port, :cert_enrollment_port, :api_port, :admin_port
    attr_accessor :ca_crt, :ca_key, :server_crt, :server_key, :server_p12, :hostname, :protobuf

    def initialize(env = ENV.to_h)
      @ca_crt = "#{subdirectory}-ca.crt"
      @ca_key = "#{subdirectory}-ca.key"
      @server_crt = "#{subdirectory}-server.crt"
      @server_key = "#{subdirectory}-server.key"
      @server_p12 = "#{subdirectory}-server.p12"
      @hostname = Socket.gethostname
      @protobuf = env["TAK_PROTOBUF"] == "1"
      self.storage_limit_mb = env.fetch("STORAGE_LIMIT_MB", 5120)
      self.cot_ssl_port = env.fetch("PORT", 8089)
      self.cert_enrollment_port = env.fetch("ENROLLMENT_PORT", 8446)
      self.api_port = env.fetch("API_PORT", 8443)
      self.admin_port = env.fetch("ADMIN_PORT", 8447)
    end

    def ca_crt_path
      certs_dir.join(ca_crt)
    end

    def ca_key_path
      certs_dir.join(ca_key)
    end

    def server_crt_path
      certs_dir.join(server_crt)
    end

    def server_key_path
      certs_dir.join(server_key)
    end

    def server_p12_path
      certs_dir.join(server_p12)
    end

    def users_path
      config_home.join("users.json")
    end

    def subdirectory
      "ruby_tak"
    end

    def cot_ssl_port=(value)
      @cot_ssl_port = parse_port("cot_ssl_port", value)
    end

    def cert_enrollment_port=(value)
      @cert_enrollment_port = parse_port("cert_enrollment_port", value)
    end

    def api_port=(value)
      @api_port = parse_port("api_port", value)
    end

    def admin_port=(value)
      @admin_port = parse_port("admin_port", value)
    end

    # For all shared files together
    def storage_limit_mb=(value)
      megabytes = Integer(value, exception: false)
      raise ArgumentError, "storage_limit_mb must be a positive number" unless megabytes&.positive?

      @storage_limit = megabytes * 1024 * 1024
    end

    def certs_dir
      @certs_dir ||= config_home.join("certs").tap(&:mkpath)
    end

    def data_package_dir
      @data_package_dir ||= data_home.join("data_packages").tap(&:mkpath)
    end

    def mission_dir
      @mission_dir ||= data_home.join("missions").tap(&:mkpath)
    end

    private

    def parse_port(name, value)
      port = Integer(value, exception: false)
      raise ArgumentError, "#{name} must be between 1 and 65535" unless port&.between?(1, 65_535)

      port
    end

    def config_home
      @config_home ||= Pathname.new(xdg.config_home).join(subdirectory).tap(&:mkpath)
    end

    def data_home
      @data_home ||= Pathname.new(xdg.data_home).join(subdirectory).tap(&:mkpath)
    end

    def xdg
      @xdg ||= XDG::Environment.new
    end
  end
end
