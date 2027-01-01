# frozen_string_literal: true

require "test_helper"
require "data_package_server_helper"

class MissionRoutesTest < Minitest::Test
  include DataPackageServerHelper

  PUT = Net::HTTP::Put
  GET = Net::HTTP::Get
  DELETE = Net::HTTP::Delete

  def setup
    RubyTAK::Users.add("bob", "pw")
  end

  def teardown
    RubyTAK::Users.remove("bob")
  end

  def call(verb, path, body = nil, **)
    request(verb, "/Marti/api/missions#{path}", body: body && JSON.generate(body), type: "application/json", **)
  end

  def as_bob(verb, path, body = nil)
    call(verb, path, body, username: "bob", password: "pw")
  end

  def data(response)
    JSON.parse(response.body)["data"]
  end

  def create(query = "")
    call(PUT, "/Ops?creatorUid=A&description=d#{query}")
  end

  def test_create_then_change
    with_server do
      created = create

      assert_equal "201", created.code
      assert_equal(%w[Ops d A public], data(created).first.values_at("name", "description", "creatorUid", "tool"))
      assert_equal "200", call(PUT, "/Ops?creatorUid=A&description=new").code
    end
  end

  def test_list_and_show_by_name_or_guid
    with_server do
      guid = data(create).first["guid"]
      call(PUT, "/a%2Fb%20%C3%A9?creatorUid=A")

      assert_equal(["Ops", "a/b é"], data(call(GET, "")).map { it["name"] })
      assert_equal "a/b é", data(call(GET, "/a%2Fb%20%C3%A9")).first["name"]
      assert_equal "Ops", data(call(GET, "/guid/#{guid}")).first["name"]
    end
  end

  def test_bad_requests
    with_server do
      create

      assert_equal(%w[400 400 400 400], [
        call(PUT, "/x"), call(PUT, "/a%0Ab?creatorUid=A"), call(PUT, "/Ops/contents?creatorUid=A", []),
        call(PUT, "/Ops/password")
      ].map(&:code))
      assert_equal "400", request(PUT, "/Marti/api/missions/Ops/contents?creatorUid=A", body: "{").code
      assert_equal(%w[404 404 404], [call(GET, "/other"), call(GET, "/Ops/other"), call(PUT, "/guid/x?creatorUid=A")].map(&:code))
    end
  end

  def test_only_the_owner_can_replace_or_delete
    with_server do
      create

      assert_equal "409", as_bob(PUT, "/Ops?creatorUid=B").code
      assert_equal "403", as_bob(DELETE, "/Ops").code
      assert_equal %w[200 404], [call(DELETE, "/Ops?creatorUid=A"), call(GET, "/Ops")].map(&:code)
    end
  end

  def test_subscribe_and_unsubscribe
    with_server do
      create
      subscription = data(as_bob(PUT, "/Ops/subscription?uid=B"))

      assert_equal %w[B bob MISSION_SUBSCRIBER], [*subscription.values_at("clientUid", "username"), subscription["role"]["type"]]
      assert_equal %w[A B], data(call(GET, "/Ops/subscriptions"))
      as_bob(DELETE, "/Ops/subscription?uid=B")

      assert_equal "404", as_bob(GET, "/Ops/subscription?uid=B").code
    end
  end

  def test_roles
    with_server do
      create("&defaultRole=MISSION_READ_ONLY")
      as_bob(PUT, "/Ops/subscription?uid=B")

      assert_equal(%w[MISSION_OWNER MISSION_READ_ONLY], [call(GET, "/Ops/role"), as_bob(GET, "/Ops/role")].map { data(it)["type"] })
      assert_equal(%w[MISSION_OWNER MISSION_READ_ONLY], data(call(GET, "/Ops/subscriptions/roles")).map { it["role"]["type"] })
      assert_equal "403", as_bob(PUT, "/Ops/contents?creatorUid=B", { uids: %w[M] }).code
    end
  end

  def test_files_can_be_added_and_removed
    with_server do
      create
      upload
      mission = data(call(PUT, "/Ops/contents?creatorUid=A", { hashes: [HASH] })).first

      assert_equal HASH, mission["contents"].first["data"]["hash"]
      assert_empty data(call(DELETE, "/Ops/contents?creatorUid=A&hash=#{HASH}")).first["contents"]
      assert_equal(%w[CREATE_MISSION ADD_CONTENT REMOVE_CONTENT], data(call(GET, "/Ops/changes")).map { it["type"] })
    end
  end

  def test_files_in_a_mission_can_be_downloaded_by_those_who_see_the_mission
    with_server do |packages|
      create
      RubyTAK::Users.change_groups("bob", %w[Blue])
      as_bob(PUT, "/Bobs?creatorUid=B")
      packages.add(CONTENT, submitter: "bob", groups: %w[Blue])

      assert_equal "404", request(GET, "/Marti/sync/content?hash=#{HASH}").code
      as_bob(PUT, "/Bobs/contents?creatorUid=B", { hashes: [HASH] })
      RubyTAK::Users.change_groups("rubytak", %w[Blue Other])
      packages.add(CONTENT, submitter: "bob", groups: %w[Elsewhere])

      assert_equal CONTENT, request(GET, "/Marti/sync/content?hash=#{HASH}").body.b
    ensure
      RubyTAK::Users.change_groups("rubytak", [])
    end
  end

  def test_items_can_be_added_and_removed
    with_server do
      create

      assert_equal "M", data(call(PUT, "/Ops/contents?creatorUid=A", { uids: %w[M] })).first["uids"].first["data"]
      assert_includes call(GET, "/Ops/cot").body, "<events></events>"
      assert_empty data(call(DELETE, "/Ops/contents?creatorUid=A&uid=M")).first["uids"]
    end
  end

  def test_missions_of_other_groups_are_hidden
    with_server do
      create("&group=Nope,__ANON__")
      RubyTAK::Users.change_groups("bob", %w[Blue])

      assert_empty data(as_bob(GET, ""))
      assert_equal "404", as_bob(PUT, "/Ops/subscription?uid=B").code
    end
  end

  def test_password_hides_the_contents_until_it_is_given
    with_server do
      create("&password=s3cret")
      call(PUT, "/Ops/contents?creatorUid=A", { uids: %w[M] })

      assert_empty data(as_bob(GET, "?passwordProtected=true")).first["uids"]
      assert_empty data(as_bob(GET, "/Ops")).first["uids"]
      assert_equal 1, data(as_bob(GET, "/Ops?password=s3cret")).first["uids"].size
    end
  end

  def test_password_is_needed_to_subscribe
    with_server do
      create("&password=s3cret")

      assert_empty data(as_bob(GET, ""))
      assert_equal(%w[403 403], [as_bob(GET, "/Ops/changes"), as_bob(PUT, "/Ops/subscription?uid=B&password=x")].map(&:code))
      assert_equal(%w[201 200], [as_bob(PUT, "/Ops/subscription?uid=B&password=s3cret"), as_bob(GET, "/Ops/changes")].map(&:code))
    end
  end

  def test_password_can_be_changed_and_removed
    with_server do
      create
      call(PUT, "/Ops/password?password=new")

      assert data(as_bob(GET, "/Ops")).first["passwordProtected"]
      assert_equal "403", as_bob(DELETE, "/Ops/password").code
      call(DELETE, "/Ops/password")

      refute data(as_bob(GET, "/Ops")).first["passwordProtected"]
    end
  end

  def test_keywords_and_lists_that_are_always_empty
    with_server do
      create
      call(PUT, "/Ops/keywords", %w[a b])

      assert_equal %w[a b], data(call(GET, "/Ops")).first["keywords"]
      assert_equal [[]], %w[/Ops/log /Ops/layers /Ops/invitations /invitations /all/invitations].map { data(call(GET, it)) }.uniq
    end
  end
end
