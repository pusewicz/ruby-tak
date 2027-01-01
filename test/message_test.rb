# frozen_string_literal: true

require "test_helper"

class MessageTest < Minitest::Test
  XML = <<~XML
    <event version="2.0" uid="FBE5C615-2EC8-427D-8178-E2DD9716E361" type="a-f-G-E-V-C" how="h-e" time="2023-01-24T09:17:49Z" start="2023-01-24T09:17:49Z" stale="2023-01-24T09:19:49Z">
      <point lat="40.41592833093477" lon="0.42432347628362926" hae="0.0" ce="9999999.0" le="9999999.0"/>
      <detail>
        <contact callsign="Papa Uniform" phone="+34123456789" endpoint="*:-1:stcp"/>
        <__group name="Cyan" role="Team Member"/>
        <precisionlocation geopointsrc="User" altsrc="???"/>
        <status battery="100"/>
        <takv device="iPad" platform="iTAK" os="16.2" version="2.4.1.602"/>
        <track speed="-1.0" course="0.0"/>
        <uid Droid="Papa Uniform macOS"/>
      </detail>
    </event>
  XML

  def test_from_ox_element
    message = RubyTAK::Message.new(XML)

    assert_equal(
      { version: "2.0", uid: "FBE5C615-2EC8-427D-8178-E2DD9716E361", type: "a-f-G-E-V-C", how: "h-e",
        time: "2023-01-24T09:17:49Z", start: "2023-01-24T09:17:49Z", stale: "2023-01-24T09:19:49Z" }, message.attributes
    )
  end

  def test_to_xml
    message = RubyTAK::Message.new(XML)

    assert_equal XML.strip, message.to_xml.strip
  end

  def test_ping
    message = RubyTAK::Message.new(<<~XML)
      <?xml version="1.0"?>
      <event version="2.0" uid="ANDROID-82cd68af1fb8fd80-ping" type="t-x-c-t" time="2023-02-09T05:34:07.851Z" start="2023-02-09T05:34:07.851Z" stale="2023-02-09T05:34:17.851Z" how="m-g"><point lat="0.00000000" lon="0.00000000" hae="0.00000000" ce="9999999" le="9999999"/><detail/></event>
    XML

    assert_predicate message, :ping?
  end

  def test_marti_dests_returns_uid_and_callsign_attributes
    message = RubyTAK::Message.new('<event><detail><marti>to<dest callsign="Alpha"/><dest uid="B"/></marti></detail></event>')

    assert_predicate message, :marti?
    assert_equal [{ callsign: "Alpha" }, { uid: "B" }], message.marti_dests
  end

  def test_marti_dests_is_empty_without_marti_or_detail
    assert_empty RubyTAK::Message.new("<event><detail/></event>").marti_dests
    assert_empty RubyTAK::Message.new("<event/>").marti_dests
  end

  def test_ident_ignores_text_and_comments_in_detail
    refute_predicate RubyTAK::Message.new("<event><detail>text</detail></event>"), :ident?
    refute_predicate RubyTAK::Message.new("<event><detail><!-- hi --><x/></detail></event>"), :ident?
  end

  def test_malformed_xml
    message = RubyTAK::Message.new("<invalid_xml>")

    assert_equal "error", message.name
    assert_match(/invalid format/, message.attributes[:error])
  end

  def test_stale
    now = Time.utc(2027, 1, 1)

    assert RubyTAK::Message.new('<event stale="2026-12-31T23:59:59Z"/>').stale?(now)
    refute RubyTAK::Message.new('<event stale="2027-01-01T00:00:01.5Z"/>').stale?(now)
    assert RubyTAK::Message.new('<event stale="soon"/>').stale?(now)
  end
end
