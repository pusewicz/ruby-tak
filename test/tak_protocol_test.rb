# frozen_string_literal: true

require "test_helper"

class TakProtocolTest < Minitest::Test
  TP = RubyTAK::TakProtocol

  # Made with Google's protobuf library from the published .proto files
  REFERENCE = [
    "129b010a05612d662d472a065a226f3cc3ab30fba8aff4ac3438fba8aff4ac3440e0fcb2f4ac344a036d2d67510000000000" \
    "00f8bf59000000000000024061000000e0cf12634169000000000000f03f7100000000000000407a430a203c72656d61726b" \
    "733e612020622026616d703b20c3ab3c2f72656d61726b733e120612045a6fc3ab1a0a0a044379616e120248512a003a0911" \
    "0000000000002940"
  ].pack("H*").freeze
  REFERENCE_XML = '<event version="2.0" type="a-f-G" uid="Z&quot;o&lt;ë" how="m-g" time="2027-01-01T00:00:00.123Z" ' \
                  'start="2027-01-01T00:00:00.123Z" stale="2027-01-01T00:01:00.000Z">' \
                  '<point lat="-1.5" lon="2.25" hae="9999999.0" ce="1.0" le="2.0"/>' \
                  '<detail><remarks>a  b &amp; ë</remarks><contact callsign="Zoë"/><__group name="Cyan" role="HQ"/>' \
                  '<status battery="0"/><track speed="0.0" course="12.5"/></detail></event>'

  def event(detail = "", point: '<point lat="1" lon="2" hae="0" ce="9" le="9"/>', time: "2027-01-01T00:00:00Z")
    %(<event uid="A" type="a-f-G" how="m-g" time="#{time}" start="#{time}" stale="#{time}">#{point}<detail>#{detail}</detail></event>)
  end

  def payload(frame)
    size, start = TP.read_varint(frame, 1)

    assert_equal frame.bytesize, start + size
    frame.byteslice(start, size)
  end

  def round_trip(detail)
    TP.decode(payload(TP.encode(event(detail))))[%r{<detail>(.*)</detail>}m, 1]
  end

  def test_decodes_the_reference
    assert_equal %(<?xml version="1.0" encoding="UTF-8"?>\n#{REFERENCE_XML}), TP.decode(REFERENCE)
  end

  def test_encodes_the_same_bytes_as_the_reference
    assert_equal event_detail(REFERENCE), event_detail(payload(TP.encode(REFERENCE_XML)))
    assert_equal TP.fields(TP.fields(REFERENCE)[2]).except(15), TP.fields(TP.fields(payload(TP.encode(REFERENCE_XML)))[2]).except(15)
  end

  def event_detail(payload)
    TP.fields(TP.fields(TP.fields(payload)[2])[15])
  end

  def test_elements_that_do_not_fit_their_message_stay_xml
    [
      '<contact callsign="A" phone="1"/>', '<contact endpoint="x"/>', '<status battery="full"/>',
      '<track speed="fast" course="1"/>', '<takv device="" platform="p" os="o" version="1"/>',
      '<__group name="a" role="b"><x/></__group>', '<status battery="1"/><status battery="2"/>'
    ].each { |detail| assert_equal detail, round_trip(detail) }
  end

  def test_keeps_text_and_comments
    assert_equal 'a &lt; b<y c="1"/>', round_trip('a &lt; b<y c="1"/>')
  end

  def test_event_without_detail
    xml = event.sub("<detail></detail>", "")

    refute_includes TP.decode(payload(TP.encode(xml))), "detail"
  end

  def test_rejects_events_that_cannot_be_encoded
    ["<event", "<event/>", event(time: "now"), event(time: "1969-01-01T00:00:00Z"),
     event("<a>\xFF</a>"), event(%(é<b>\xFF</b>).b), event(point: '<point lat="north"/>')].each do |xml|
      assert_raises(TP::Invalid, xml) { TP.encode(xml) }
    end
  end

  def test_control_messages_have_no_event
    assert_nil TP.decode("\x0A\x02\x08\x01".b)
  end

  def payload_with(detail)
    TP.field(2, TP.field(15, detail))
  end

  def test_rejects_malformed_payloads
    {
      "cut off" => REFERENCE[0..-2], "cut off key" => "\x80".b, "long varint" => "\xFF".b * 11, "group" => "\x0B".b,
      "event is a number" => TP.field(2, 1), "text is a number" => payload_with(TP.field(1, 1)),
      "text is not UTF-8" => payload_with(TP.field(1, "\xFF".b)), "number is text" => payload_with(TP.field(5, TP.field(1, "x"))),
      "double is text" => payload_with(TP.field(7, TP.field(1, "x"))), "not a number" => payload_with(TP.field(7, TP.field(1, Float::NAN))),
      "broken XML" => payload_with(TP.field(1, "<a")), "smuggled event" => payload_with(TP.field(1, "</detail></event><event>"))
    }.each { |name, bytes| assert_raises(TP::Invalid, name) { TP.decode(bytes) } }
  end

  def test_skips_unknown_fields_and_prefers_xml_over_messages
    detail = TP.field(1, '<status battery="5" x="y"/>') + TP.field(5, TP.field(1, 9)) + "\xFD\x01\x00\x00\x00\x00".b

    assert_includes TP.decode(payload_with(detail)), '<detail><status battery="5" x="y"/></detail>'
  end
end
