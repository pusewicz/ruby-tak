# frozen_string_literal: true

require "test_helper"
require "digest"
require "json"
require "net/http"
require "stringio"

module DataPackageServerHelper
  CONTENT = "PK\x03\x04\r\n--binary\x00\xFF\r\n".b
  HASH = Digest::SHA256.hexdigest(CONTENT)

  def stub_const(name, value)
    original = RubyTAK::DataPackageServer.const_get(name)
    RubyTAK::DataPackageServer.send(:remove_const, name)
    RubyTAK::DataPackageServer.const_set(name, value)
    yield
  ensure
    RubyTAK::DataPackageServer.send(:remove_const, name)
    RubyTAK::DataPackageServer.const_set(name, original)
  end

  def search
    JSON.parse(request(Net::HTTP::Get, "/Marti/sync/search").body)
  end

  def upload(filename: "a.zip", ending: "\r\n")
    query = URI.encode_www_form(hash: HASH, filename: filename, creatorUid: "ME")
    body = "--X\r\nContent-Disposition: form-data; name=\"assetfile\"; filename=\"b.zip\"\r\n" \
           "Content-Type: application/x-zip-compressed\r\n\r\n".b + CONTENT + "\r\n--X--#{ending}".b
    request(Net::HTTP::Post, "/Marti/sync/missionupload?#{query}", body: body, type: "multipart/form-data; boundary=X")
  end

  def request(verb, path, body: nil, password: "password", **extra)
    options = { use_ssl: true, verify_mode: OpenSSL::SSL::VERIFY_NONE }
    options[:cert], options[:key] = client_certificate if extra[:certificate]
    Net::HTTP.start("127.0.0.1", @port, **options) do |http|
      request = verb.new(path)
      request.basic_auth(extra.fetch(:username, "rubytak"), password) if password
      request.body = body
      if extra[:stream]
        request.body_stream = extra[:stream]
        request["Transfer-Encoding"] = "chunked"
      end
      request["Content-Type"] = extra[:type] || "application/octet-stream" if body || extra[:stream]
      http.request(request)
    end
  end

  def client_certificate
    key = OpenSSL::PKey::RSA.new(2048)
    csr = OpenSSL::X509::Request.new
    csr.public_key = key.public_key
    csr.sign(key, OpenSSL::Digest.new("SHA256"))
    [RubyTAK::CertificateAuthority.new.sign_client_csr(csr.to_pem, username: "rubytak"), key]
  end

  def with_server
    Dir.mktmpdir do |dir|
      config = RubyTAK.configuration
      config.stub :certs_dir, Pathname.new(dir).join("certs").tap(&:mkpath) do
        capture_io { %w[ca server].each { RubyTAK::CLI.new.run(["certificate", it]) } }
        packages = RubyTAK::DataPackages.new(directory: Pathname.new(dir).join("packages").tap(&:mkpath))
        config.stub(:api_port, 0) { run_server(packages) { yield packages } }
      end
    end
  end

  def run_server(packages)
    server = RubyTAK::DataPackageServer.new(logger: Logger.new(StringIO.new), packages: packages,
                                            missions: RubyTAK::Missions.new(directory: packages.path("missions").tap(&:mkpath)))
    thread = Thread.new { server.start }
    sleep 0.01 until (webrick = server.instance_variable_get(:@server))
    @port = webrick.listeners.first.addr[1]
    yield
  ensure
    server.shutdown
    thread.join(1)
  end
end
