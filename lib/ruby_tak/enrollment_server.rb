# frozen_string_literal: true

require "base64"
require "json"

module RubyTAK
  class EnrollmentServer < HTTPSServer
    def initialize(logger: RubyTAK.logger, certificate_authority: CertificateAuthority.new)
      super(logger: logger)
      @certificate_authority = certificate_authority
    end

    private

    def port
      RubyTAK.configuration.cert_enrollment_port
    end

    def mount(server)
      server.mount_proc("/Marti/api/tls/config") { |req, res| with_auth(req, res) { tls_config(req, res) } }
      server.mount_proc("/Marti/api/tls/signClient/v2") { |req, res| with_auth(req, res) { |username| sign_client(req, res, username) } }
      server.mount_proc("/Marti/api/tls/profile/enrollment") { |req, res| with_auth(req, res) { res.status = 204 } }
      server.mount_proc("/") { |req, res| handle_unknown(req, res) }
    end

    def authenticate(req)
      logger.info("ENROLL: #{req.request_method} #{req.path}?#{req.query_string} accept=#{req["Accept"].inspect}")
      super
    end

    def tls_config(_req, res)
      res.content_type = "application/xml"
      res.body = <<~XML
        <?xml version="1.0" encoding="UTF-8"?>
        <certificateConfig validityDays="#{CertificateAuthority::VALIDITY_DAYS}"><nameEntries><nameEntry name="O" value="RubyTAK"/><nameEntry name="OU" value="RubyTAK"/></nameEntries></certificateConfig>
      XML
    end

    def sign_client(req, res, username)
      logger.debug("ENROLL: signClient/v2 content-type=#{req.content_type.inspect} body=#{req.body.inspect}")

      signed_cert = @certificate_authority.sign_client_csr(req.body, username: username)
      signed_cert_der = Base64.strict_encode64(signed_cert.to_der)
      ca_der = Base64.strict_encode64(@certificate_authority.certificate.to_der)
      json = { signedCert: signed_cert_der, ca0: ca_der, ca1: ca_der }.to_json

      case req["Accept"]
      when "text/plain"
        res.content_type = "text/plain"
        res.body = json
      when nil, "", "application/json", "*/*"
        res.content_type = "application/json"
        res.body = json
      else
        res.content_type = "application/xml"
        res.body = <<~XML
          <?xml version="1.0" encoding="UTF-8"?>
          <enrollment><signedCert>#{signed_cert_der}</signedCert><ca>#{ca_der}</ca></enrollment>
        XML
      end
    rescue CertificateAuthority::InvalidCSR => e
      logger.warn("ENROLL: signClient/v2 rejected CSR: #{e.message}")
      res.status = 400
    end

    def handle_unknown(req, res)
      logger.info(
        "ENROLL: #{req.request_method} #{req.path}?#{req.query_string} " \
        "headers=#{redact_authorization(req.header.to_h)} body=#{req.body.inspect}"
      )
      res.status = 404
    end

    def redact_authorization(headers)
      return headers unless headers.key?("authorization")

      headers.merge("authorization" => ["[REDACTED]"])
    end
  end
end
