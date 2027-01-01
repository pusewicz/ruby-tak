# frozen_string_literal: true

require "test_helper"

class MissionsTest < Minitest::Test
  EVENT = '<?xml version="1.0"?><event uid="M" type="b-m-p-s-m"><point lat="1.5" lon="2"/><detail>' \
          '<contact callsign="A"/><color argb="-1"/><usericon iconsetpath="x/y"/></detail></event>'

  def setup
    @directory = Pathname.new(Dir.mktmpdir)
    @notices = []
    @missions = open_missions
  end

  def teardown
    @directory.rmtree
  end

  def open_missions
    RubyTAK::Missions.new(directory: @directory).tap do |missions|
      missions.on_notice { |*notice| @notices << notice }
    end
  end

  def create(name = "Ops", **)
    @missions.put(name, username: "alice", uid: "A", groups: %w[Red], **)
  end

  def record(xml = EVENT, username: "alice", groups: %w[Red])
    @missions.record(RubyTAK::Message.new(xml), username: username, uid: "A", groups: groups)
  end

  def add_item(mission, username: "alice", groups: %w[Red])
    @missions.add_item(mission, "M", "A", username: username, groups: groups)
  end

  def test_missions_survive_a_restart
    add_item(create(description: "d"))
    @directory.join("broken.json").write("{")
    missions = open_missions.all

    assert_equal %w[Ops], missions.map(&:name)
    assert_equal "d", missions.first.data["description"]
    assert_equal %w[M], missions.first.items.keys
  end

  def test_rejects_bad_names_and_roles
    ["", "a\nb", "a" * 256, "\xFF"].each { |name| assert_raises(RubyTAK::Missions::Invalid) { create(name) } }
    assert_raises(RubyTAK::Missions::Invalid) { create(default_role: "ADMIN") }
  end

  def test_only_the_owner_can_change_an_existing_mission
    create

    assert_nil @missions.put("Ops", username: "bob", uid: "B", groups: %w[Red])
    assert_equal "new", create(description: "new").data["description"]
    assert_equal 1, @notices.size
  end

  def test_item_sent_before_it_is_added
    record
    item = add_item(create).items["M"]

    assert_includes item["event"], "<event"
    assert_equal({ "type" => "b-m-p-s-m", "callsign" => "A", "iconsetPath" => "x/y", "color" => "-1",
                   "location" => { "lat" => 1.5, "lon" => 2.0 } }, item["details"])
  end

  def test_item_sent_after_it_is_added_is_announced_again
    mission = add_item(create)

    assert_nil mission.items["M"]["event"]
    record

    assert_includes @missions.find("Ops").items["M"]["event"], "<event"
    assert_includes @notices.last.first, 'callsign="A"'
  end

  def test_only_members_can_update_an_item
    add_item(create)
    record(username: "bob")

    assert_nil @missions.find("Ops").items["M"]["event"]
  end

  def test_events_of_others_can_only_be_added_when_visible
    record(groups: %w[Blue])

    assert_nil add_item(create, username: "bob").items["M"]["event"]
    assert add_item(@missions.find("Ops"), username: "bob", groups: %w[Blue]).items["M"]["event"]
  end

  def test_remembers_a_limited_number_of_events
    (RubyTAK::Missions::MAX_RECENT + 1).times { record(EVENT.sub('uid="M"', %(uid="#{it}"))) }
    record("<event/>")

    assert_equal RubyTAK::Missions::MAX_RECENT, @missions.instance_variable_get(:@recent).size
  end

  def test_change_notice_describes_the_change
    record
    add_item(create)
    notice, mission, subscribers_only, uid = @notices.last
    change = notice.detail.mission.locate("MissionChanges/MissionChange").first

    assert_equal [true, "A", "t-x-m-c"], [subscribers_only, uid, notice.attributes[:type]]
    assert_equal(["ADD_CONTENT", "M", mission.guid], %w[type contentUid missionGuid].map { change.locate(it).first.text })
    assert_equal "1.5", change.locate("details/location/@lat").first
  end

  def test_removing_something_that_is_not_there_changes_nothing
    mission = create

    assert_same mission, @missions.remove_item(mission, "M", "A")
    assert_same mission, @missions.remove_file(mission, "0", "A")
  end

  def test_a_deleted_mission_cannot_be_changed
    mission = create
    @missions.delete(mission, "A")
    @missions.subscribe(mission, "bob", "B")

    assert_empty @missions.all
    assert_empty @directory.children
    assert_equal "t-x-m-d", @notices.last.first.attributes[:type]
  end

  def test_a_mission_can_be_full
    mission = @missions.change(create, "items" => (1..RubyTAK::Missions::MAX_CONTENTS).to_h { [it.to_s, {}] })

    assert_raises(RubyTAK::Missions::Invalid) { add_item(mission) }
  end

  def test_a_change_that_is_not_valid_xml_is_kept_but_not_announced
    mission = create
    capture_io { @missions.add_item(mission, "\u0001", "A", username: "alice", groups: []) }

    assert_equal ["\u0001"], @missions.find("Ops").items.keys
    assert_equal 1, @notices.size
  end
end
