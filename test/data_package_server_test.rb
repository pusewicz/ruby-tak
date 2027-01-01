# frozen_string_literal: true

require "test_helper"
require "data_package_server_helper"

class DataPackageServerTest < Minitest::Test
  include DataPackageServerHelper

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

  def test_rejects_uploads_when_there_is_no_space_left
    with_server do
      RubyTAK.configuration.stub(:storage_limit, CONTENT.bytesize) do
        assert_equal "200", upload.code
        assert_equal "200", upload.code
        assert_equal "507", request(Net::HTTP::Post, "/Marti/sync/upload", body: "x").code
      end

      assert_equal 1, search["resultCount"]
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
end
