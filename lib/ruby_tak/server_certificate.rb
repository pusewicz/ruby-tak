# frozen_string_literal: true

require "ipaddr"
require "openssl"
require "socket"

module RubyTAK
  # What the server certificate has to cover, and whether the current one does
  module ServerCertificate
    HOST = /\A(?!-)[a-z0-9.-]{1,253}\z/i
    RENEW_BEFORE = 30 * 24 * 60 * 60 # seconds
    RENEW = "Run: ruby_tak certificate server --force (and --host for any extra names)"

    def subject_alt_name(hosts = [])
      names = [RubyTAK.configuration.hostname] + hosts
      ips, names = (names + addresses).uniq.partition { ip?(it) }
      invalid = names.grep_v(HOST)
      raise Error, "Not a host name or address: #{invalid.join(", ")}" if invalid.any?

      (names.map { "DNS:#{it}" } + ips.map { "IP:#{it}" }).join(",")
    end

    # Reasons why clients can't connect, or soon won't
    def problems(now = Time.now)
      config = RubyTAK.configuration
      certificate = OpenSSL::X509::Certificate.new(config.server_crt_path.read)
      ca = OpenSSL::X509::Certificate.new(config.ca_crt_path.read)
      missing = addresses - covered_addresses(certificate)
      expiry = certificate.not_after

      problems = [] #: Array[String]
      problems << "The server certificate expires on #{expiry}. #{RENEW}" if expiry && expiry < now + RENEW_BEFORE
      problems << "The server certificate was not signed by the current CA. #{RENEW}" unless certificate.verify(ca.public_key)
      problems << "Clients can't connect to #{missing.join(", ")}, which the server certificate doesn't cover. #{RENEW}" if missing.any?
      problems
    end

    def addresses
      Socket.ip_address_list.select(&:ipv4?).map(&:ip_address).uniq
    end

    def covered_addresses(certificate)
      names = certificate.extensions.find { it.oid == "subjectAltName" }&.value.to_s
      names.scan(/IP Address:([\d.]+)/).flatten
    end

    def ip?(host)
      IPAddr.new(host)
      true
    rescue IPAddr::Error
      false
    end

    module_function :subject_alt_name, :problems, :addresses, :covered_addresses, :ip?
  end
end
