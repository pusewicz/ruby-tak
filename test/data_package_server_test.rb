# frozen_string_literal: true

require "test_helper"
require "digest"
require "json"
require "net/http"
require "stringio"

class DataPackageServerTest < Minitest::Test
  CONTENT = "PK\x03\x04\r\n--binary\x00\xFF\r\n".b
  HASH = Digest::SHA256.hexdigest(CONTENT)

  def test_form_upload_can_be_queried_and_downloaded_unchanged
    with_server do
      url = upload(filename: "../../évil\"name.zip").body

      assert_equal url, request(Net::HTTP::Get, "/Marti/sync/missionquery?hash=#{HASH}").body
      [URI(url).path, "/Marti/sync/content?hash=#{HASH.upcase}"].each do |path|
        response = request(Net::HTTP::Get, path)

        assert_equal CONTENT, response.body.b
        assert_equal 'attachment; filename="_vil_name.zip"', response["Content-Disposition"]
      end
    end
  end

  def test_raw_upload_returns_its_description
    with_server do
      response = request(Net::HTTP::Post, "/Marti/sync/upload?name=a.zip&CreatorUid=ME", body: CONTENT, type: "application/zip")

      assert_equal({ "Hash" => HASH, "Name" => "a.zip", "CreatorUid" => "ME", "SubmissionUser" => "rubytak",
                     "MIMEType" => "application/zip", "Size" => CONTENT.bytesize.to_s },
                   JSON.parse(response.body).slice("Hash", "Name", "CreatorUid", "SubmissionUser", "MIMEType", "Size"))
    end
  end

  def test_head_reports_whether_a_package_exists
    with_server do
      assert_equal "404", request(Net::HTTP::Head, "/Marti/sync/content?hash=#{HASH}").code
      upload

      assert_equal "200", request(Net::HTTP::Head, "/Marti/sync/content?hash=#{HASH}").code
    end
  end

  def test_private_packages_are_not_listed_but_can_be_downloaded
    with_server do
      upload

      assert_equal 1, search["resultCount"]
      request(Net::HTTP::Put, "/Marti/api/sync/metadata/#{HASH}/tool", body: "private")

      assert_equal 0, search["resultCount"]
      assert_equal "200", request(Net::HTTP::Get, "/Marti/sync/content?hash=#{HASH}").code
    end
  end

  def test_only_the_submitter_can_change_a_package
    with_server do |packages|
      packages.add(CONTENT, submitter: "someone", groups: [RubyTAK::Users::DEFAULT_GROUP])

      assert_equal "403", request(Net::HTTP::Put, "/Marti/api/sync/metadata/#{HASH}/tool", body: "private").code
    end
  end

  def test_packages_of_other_groups_are_hidden_until_shared
    with_server do |packages|
      packages.add(CONTENT, submitter: "someone", groups: %w[Red])

      assert_equal 0, search["resultCount"]
      assert_equal "404", request(Net::HTTP::Get, "/Marti/sync/content?hash=#{HASH}").code
      upload

      assert_equal 1, search["resultCount"]
    end
  end

  def test_same_file_from_two_users_has_two_descriptions
    with_server do |packages|
      packages.add(CONTENT, submitter: "someone", groups: %w[Red], name: "theirs.zip")
      upload
      request(Net::HTTP::Put, "/Marti/api/sync/metadata/#{HASH}/tool", body: "private")

      assert_equal 0, search["resultCount"]
      assert_equal "theirs.zip", packages.search("other", %w[Red]).first["name"]
      assert_nil packages.find(HASH, "other", %w[Blue])
    end
  end

  def test_upload_restores_a_file_whose_content_was_deleted
    with_server do |packages|
      upload
      packages.path(HASH).delete

      assert_equal 0, search["resultCount"]
      upload

      assert_equal CONTENT, request(Net::HTTP::Get, "/Marti/sync/content?hash=#{HASH}").body.b
    end
  end

  def test_damaged_descriptions_do_not_break_searches
    with_server do |packages|
      upload
      other = packages.path("0" * 64)
      other.write("x")
      other.sub_ext(".json").write("{")

      assert_equal 1, search["resultCount"]
    end
  end

  def test_odd_bytes_in_names_and_uids_are_cleaned
    with_server do
      response = request(Net::HTTP::Post, "/Marti/sync/upload?name=a%00b%FF.zip&creatorUid=%C3%A9%FF", body: CONTENT)

      assert_equal({ "Name" => "ab_.zip", "CreatorUid" => "é_" }, JSON.parse(response.body).slice("Name", "CreatorUid"))
      assert_equal 1, search["resultCount"]
    end
  end

  def test_form_upload_without_a_final_line_break
    with_server do
      assert_equal "200", upload(ending: "").code
      assert_equal CONTENT, request(Net::HTTP::Get, "/Marti/sync/content?hash=#{HASH}").body.b
    end
  end

  def test_rejects_bad_uploads
    with_server do
      path = "/Marti/sync/missionupload"

      assert_equal "400", request(Net::HTTP::Post, "#{path}?hash=#{"0" * 64}", body: CONTENT).code
      assert_equal "400", request(Net::HTTP::Post, path, body: "").code
      assert_equal "400", request(Net::HTTP::Post, path, body: "--x\r\n\r\n--x--\r\n", type: "multipart/form-data; boundary=x").code
      assert_equal "405", request(Net::HTTP::Get, path).code
    end
  end

  def test_rejects_uploads_over_the_limit_with_and_without_a_declared_length
    with_server do
      stub_const(:MAX_UPLOAD_SIZE, 10) do
        [{ body: CONTENT }, { stream: StringIO.new(CONTENT) }].each do |upload|
          assert_equal "413", request(Net::HTTP::Post, "/Marti/sync/upload", **upload).code
        rescue SystemCallError, OpenSSL::SSL::SSLError, EOFError
          next # the server hangs up rather than read the rest, which can beat the response
        end
      end

      assert_equal 0, search["resultCount"]
    end
  end

  def test_hash_cannot_be_used_to_reach_other_files
    with_server do
      assert_equal "404", request(Net::HTTP::Get, "/Marti/sync/content?hash=../../users").code
    end
  end

  def test_version_endpoints_and_unknown_paths
    with_server do
      assert_equal "RubyTAK #{RubyTAK::VERSION}", request(Net::HTTP::Get, "/Marti/api/version").body
      assert_equal "ServerConfig", JSON.parse(request(Net::HTTP::Get, "/Marti/api/version/config").body)["type"]
      assert_equal "404", request(Net::HTTP::Get, "/Marti/other").code
    end
  end

  def test_requires_credentials_or_a_client_certificate
    with_server do
      assert_equal "401", request(Net::HTTP::Get, "/Marti/sync/search", password: "wrong").code
      assert_equal "200", request(Net::HTTP::Get, "/Marti/sync/search", password: nil, certificate: true).code
    end
  end

  private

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
      request.basic_auth("rubytak", password) if password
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
    server = RubyTAK::DataPackageServer.new(logger: Logger.new(StringIO.new), packages: packages)
    thread = Thread.new { server.start }
    sleep 0.01 until (webrick = server.instance_variable_get(:@server))
    @port = webrick.listeners.first.addr[1]
    yield
  ensure
    server.shutdown
    thread.join(1)
  end
end
