# frozen_string_literal: true

require "test_helper"
require "json"
require "net/http"
require "stringio"

class AdminServerTest < Minitest::Test
  # Stands in for RubyTAK::Server
  class FakeServer
    attr_reader :clients

    def initialize
      @clients = []
    end

    def connect(username, callsign: "VIPER", authenticate: true)
      client = RubyTAK::Client.new(Struct.new(:peeraddr).new(["192.0.2.1"]))
      client.authenticate!(username: username, uid: "UID-#{callsign}") if authenticate
      client.user = RubyTAK::Message.new(%(<event uid="U"><detail><contact callsign="#{callsign}"/><__group name="Cyan"/></detail></event>))
      @clients << client
    end

    def disconnect(clients)
      @clients -= clients
    end

    # What the real one does is tested in ServerTest
    def apply_user_changes
      @applied = applied + 1
    end

    def applied
      @applied || 0
    end
  end

  def setup
    @log = StringIO.new
    @tak = FakeServer.new
    @cookie = nil
  end

  def test_banner_links_to_the_setup_until_there_is_an_admin
    with_server do
      assert_match(%r{Welcome to RubyTAK!.*https://127\.0\.0\.1:\d+/#setup=#{setup_code}$}m, @log.string)
    end
  end

  def test_no_banner_once_there_is_an_admin
    with_server(users: %w[alice]) do
      assert_match(%r{Web UI: https://127\.0\.0\.1}, @log.string)
      refute_includes @log.string, setup_code
    end
  end

  def test_setup_creates_an_admin_and_signs_in
    with_server do
      assert_equal({ "setup" => true, "username" => nil }, get("/api/state"))

      body = post("/api/setup", code: setup_code, username: "alice", password: "password")

      assert_equal [false, "alice"], body.values_at("setup", "username")
      assert_equal [RubyTAK::Users::DEFAULT_GROUP, "admin"], RubyTAK::Users.groups("alice")
      assert_equal "alice", get("/api/state")["username"]
    end
  end

  def test_setup_needs_the_code_from_the_terminal
    with_server do
      ["", "wrong", nil].each do |code|
        assert_match(/link is not valid/, post("/api/setup", code: code, username: "eve", password: "password")["error"])
      end

      assert_empty RubyTAK::Users.all
    end
  end

  def test_setup_ends_with_the_first_admin
    with_server(users: %w[alice]) do
      body = post("/api/setup", code: setup_code, username: "eve", password: "password")

      assert_match(/already done/, body["error"])
      refute RubyTAK::Users.exist?("eve")
    end
  end

  def test_setup_makes_an_existing_account_the_admin_if_the_password_is_right
    with_server(users: %w[alice bob]) do
      RubyTAK::Users.change_groups("alice", %w[Red])

      assert_match(/Wrong/, post("/api/setup", code: setup_code, username: "alice", password: "password2")["error"])
      refute RubyTAK::Users.admin?("alice")
      assert_equal "alice", post("/api/setup", code: setup_code, username: "alice", password: "password")["username"]
      assert_equal %w[Red admin], RubyTAK::Users.groups("alice")
    end
  end

  def test_only_admins_with_the_right_password_can_sign_in
    with_server(users: %w[alice bob]) do
      assert_match(/Wrong/, post("/api/login", username: "alice", password: "wrong")["error"])
      assert_match(/not an admin/, post("/api/login", username: "bob", password: "password")["error"])
      assert_nil @cookie
      assert_equal "alice", sign_in["username"]
      assert_match(/\A__Host-.*; Secure; HttpOnly; SameSite=Strict\z/, @set_cookie)
    end
  end

  def test_signing_out_ends_the_session
    with_server(users: %w[alice]) do
      sign_in
      cookie = @cookie

      assert_equal({ "setup" => false, "username" => nil }, post("/api/logout"))
      @cookie = cookie

      assert_nil get("/api/state")["username"]
    end
  end

  def test_sessions_end_when_the_account_changes
    with_server(users: %w[alice bob]) do
      sign_in
      RubyTAK::Users.change_groups("alice", [])

      assert_nil get("/api/state")["username"]
      RubyTAK::Users.change_groups("alice", %w[admin])

      assert_equal "alice", get("/api/state")["username"]
      RubyTAK::Users.change_password("alice", "password2")

      assert_nil get("/api/state")["username"]
    end
  end

  def test_sessions_expire
    with_signed_in_admin do
      @server.instance_variable_get(:@sessions).transform_values! { it.with(expires_at: Time.now - 1) }

      assert_nil get("/api/state")["username"]
    end
  end

  def test_strangers_and_other_sites_cannot_change_anything
    with_server(users: %w[alice]) do
      assert_match(/Sign in/, post("/api/users/add", username: "eve", password: "password")["error"])
      assert_equal "401", @status
      sign_in

      assert_match(/another site/, post("/api/users/add", { username: "eve", password: "password" }, site: "same-site")["error"])
      assert_equal "403", @status
      refute RubyTAK::Users.exist?("eve")
    end
  end

  def test_add_user
    with_signed_in_admin do
      users = post("/api/users/add", username: "carol", password: "password", groups: [" Red ", "", "admin"])["users"]

      assert_includes users, { "name" => "carol", "groups" => %w[Red], "admin" => false, "devices" => 0 }
      assert_match(/already exists/, post("/api/users/add", username: "carol", password: "password")["error"])
      assert_match(/at least 8/, post("/api/users/add", username: "dave", password: "short")["error"])
      assert_match(/group name/, post("/api/users/add", username: "dave", password: "password", groups: ["x" * 101])["error"])
    end
  end

  def test_changing_groups_applies_at_once
    with_signed_in_admin do
      post("/api/users/groups", username: "bob", groups: %w[Red], admin: true)

      assert_equal %w[Red admin], RubyTAK::Users.groups("bob")
      assert_equal 1, @tak.applied
    end
  end

  def test_remove_user_applies_at_once
    with_signed_in_admin do
      post("/api/users/remove", username: "bob")

      refute RubyTAK::Users.exist?("bob")
      assert_equal 1, @tak.applied
    end
  end

  def test_admins_cannot_lock_themselves_out
    with_signed_in_admin do
      assert_match(/yourself/, post("/api/users/remove", username: "alice")["error"])
      assert_match(/your own/, post("/api/users/groups", username: "alice", groups: %w[Red])["error"])
      assert RubyTAK::Users.admin?("alice")
    end
  end

  def test_changing_your_own_password_keeps_you_signed_in
    with_signed_in_admin do
      post("/api/users/password", username: "bob", password: "password2")
      post("/api/users/password", username: "alice", password: "password2")

      assert RubyTAK::Users.authenticate?("bob", "password2")
      assert RubyTAK::Users.authenticate?("alice", "password2")
      assert_equal "alice", get("/api/state")["username"]
    end
  end

  def test_clients_are_listed_and_can_be_disconnected
    with_signed_in_admin do
      @tak.connect("bob", callsign: "K\xFF#{"x" * 200}")
      @tak.connect("bob", callsign: "PENDING", authenticate: false)
      clients = get("/api/state")["clients"]

      assert_equal([["bob", 100]], clients.map { [it["username"], it["callsign"].length] })
      post("/api/clients/disconnect", id: clients.first["id"])

      assert_equal %w[PENDING], @tak.clients.map(&:callsign)
    end
  end

  def test_revoking_certificates
    with_signed_in_admin do
      RubyTAK::Users.record_certificate("bob", 42, Time.now + 60)

      assert_equal([0, 1], get("/api/state")["users"].map { it["devices"] })
      post("/api/users/revoke", username: "bob")

      refute RubyTAK::Users.certificate?("bob", 42)
      assert_equal 1, @tak.applied
    end
  end

  def test_shared_files_are_listed_and_can_be_removed
    with_signed_in_admin do
      hash = @packages.add("data", submitter: "bob", groups: %w[Red], name: "a.zip")["hash"]

      assert_equal([["a.zip", "bob", 4, false]], get("/api/state")["files"].map { it.values_at("name", "submitter", "size", "private") })
      assert_empty post("/api/files/remove", hash: hash)["files"]
      assert_match(/already removed/, post("/api/files/remove", hash: hash)["error"])
    end
  end

  def test_static_files
    with_server do
      RubyTAK::AdminServer::FILES.each do |path, (_, type)|
        response = request(Net::HTTP::Get.new(path))

        assert_equal ["200", type], [response.code, response["Content-Type"]]
      end
      assert_equal RubyTAK.configuration.ca_crt_path.read, request(Net::HTTP::Get.new("/ruby_tak-ca.crt")).body
      assert_match(/frame-ancestors 'none'/, request(Net::HTTP::Get.new("/"))["Content-Security-Policy"])
    end
  end

  def test_bad_requests
    with_server do
      assert_equal "Not found", get("/users.json")["error"]
      assert_equal "Not found", post("/api/nope")["error"]
      ["{", "[]", "\"\xFF\""].each { |body| assert_match(/JSON object/, post("/api/login", body)["error"]) }
    end
  end

  def test_huge_requests_are_refused
    with_server do
      request = Net::HTTP::Post.new("/api/login", "Sec-Fetch-Site" => "same-origin")
      request.body = "x" * (RubyTAK::AdminServer::MAX_BODY_SIZE + 1)

      assert_equal "413", request(request).code
    rescue SystemCallError, OpenSSL::SSL::SSLError, EOFError
      pass # the server hangs up rather than read the rest, which can beat the response
    end
  end

  private

  def setup_code
    @server.instance_variable_get(:@setup_code)
  end

  def sign_in
    post("/api/login", username: "alice", password: "password")
  end

  def with_signed_in_admin
    with_server(users: %w[alice bob]) do
      sign_in
      yield
    end
  end

  def get(path)
    JSON.parse(request(Net::HTTP::Get.new(path)).body)
  end

  def post(path, params = {}, site: "same-origin", **more)
    request = Net::HTTP::Post.new(path, "Sec-Fetch-Site" => site)
    request.body = params.is_a?(String) ? params : JSON.generate(params.merge(more))
    JSON.parse(request(request).body)
  end

  def request(request)
    request["Cookie"] = @cookie if @cookie
    response = Net::HTTP.start("127.0.0.1", @port, use_ssl: true, verify_mode: OpenSSL::SSL::VERIFY_NONE) { it.request(request) }
    @status = response.code
    @set_cookie = response["Set-Cookie"] || @set_cookie
    @cookie = @set_cookie&.slice(/\A[^;]+/)
    response
  end

  def with_server(users: [], &)
    Dir.mktmpdir do |dir|
      config = RubyTAK.configuration
      config.stub :users_path, Pathname.new(dir).join("users.json") do
        config.stub :certs_dir, Pathname.new(dir) do
          capture_io { %w[ca server].each { RubyTAK::CLI.new.run(["certificate", it]) } }
          users.each { RubyTAK::Users.add(it, "password") }
          config.stub(:admin_port, 0) { run_server(&) }
        end
      end
    end
  end

  def run_server
    @packages = RubyTAK::DataPackages.new(directory: RubyTAK.configuration.certs_dir.join("packages").tap(&:mkpath))
    @server = RubyTAK::AdminServer.new(server: @tak, logger: Logger.new(@log), packages: @packages)
    thread = Thread.new { @server.start }
    sleep 0.01 until (webrick = @server.instance_variable_get(:@server)) && webrick.status == :Running
    @port = webrick.listeners.first.addr[1]
    yield
  ensure
    @server.shutdown
    thread.join(1)
  end
end
