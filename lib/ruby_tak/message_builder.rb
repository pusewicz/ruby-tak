# frozen_string_literal: true

require "securerandom"
require "time"

module RubyTAK
  class MessageBuilder
    def self.pong(now = Time.now.utc)
      # PING
      # <?xml version=\"1.0\"?>\n<event version=\"2.0\" uid=\"ANDROID-82cd68af1fb8fd80-ping\" type=\"t-x-c-t\" time=\"2023-10-02T05:33:17.731Z\" start=\"2023-10-02T05:33:17.731Z\" stale=\"2023-10-02T05:33:27.731Z\" how=\"m-g\">
      # <point lat=\"0.00000000\" lon=\"0.00000000\" hae=\"0.00000000\" ce=\"9999999\" le=\"9999999\"/><detail/>
      # </event>
      build({
              uid: "takPong",
              type: "t-x-c-t-r",
              how: "h-g-i-g-o",
              time: now,
              start: now,
              stale: (now + 20)
            })
    end

    # Tells clients to remove the contact that left
    def self.disconnected(position, now = Time.now.utc)
      link = { uid: position.attributes[:uid], type: position.attributes[:type], relation: "p-p" }
      build({
              uid: SecureRandom.uuid,
              type: "t-x-d-d",
              how: "h-g-i-g-o",
              time: now,
              start: now,
              stale: (now + 180)
            }, detail: { "link" => link })
    end

    # Negotiates the TAK Protocol, see TakProtocol. The element is TakProtocolSupport
    # to offer it or TakResponse to answer a client that asked for it.
    def self.protocol_control(type, element, attributes, now = Time.now.utc)
      build({
              uid: "protouid",
              type: type,
              how: "m-g",
              time: now,
              start: now,
              stale: (now + 60)
            }, detail: { "TakControl" => { element => attributes } })
    end

    # Tells clients that a mission was created (t-x-m-n), deleted (t-x-m-d) or changed (t-x-m-c)
    def self.mission(type, action, mission, uid, change)
      now = Time.now.utc
      attributes = { type: action, tool: mission.data["tool"], name: mission.name, guid: mission.guid, authorUid: uid.to_s } #: attributes
      attributes["MissionChanges"] = { "MissionChange" => change_element(change) } if change
      build({
              uid: SecureRandom.uuid,
              type: type,
              how: "h-g-i-g-o",
              time: now,
              start: now,
              stale: (now + 120)
            }, detail: { "mission" => attributes })
    end

    # Unlike everywhere else, values are child elements here, except in details
    def self.change_element(values, name = "MissionChange")
      Ox::Element.new(name).tap do |element|
        values.each do |key, value|
          case value
          when Array then next
          when Hash then element << (key == :details ? new.send(:build_element, "details", value) : change_element(value, key.to_s))
          else element << (Ox::Element.new(key.to_s) << value.to_s)
          end
        end
      end
    end
    private_class_method :change_element

    # In detail, a nested hash is a child element and anything else an attribute
    def initialize(attributes = nil, tag: "event", point: nil, detail: nil)
      @attributes = attributes || {}
      @tag = tag
      @point = point || { lat: 0, lon: 0, hae: 0, ce: 9_999_999, le: 9_999_999 }
      @detail = detail || {}
    end

    def to_xml
      Ox.dump(ox_document do |doc|
        doc << ox_element(@tag) do |e|
          @attributes.each do |k, v|
            e[k] = if v.is_a?(Time)
                     v.iso8601(3)
                   else
                     v
                   end
          end
        end
      end).strip
    end

    def self.build(attributes = nil, tag: "event", point: nil, detail: nil)
      new(attributes, tag:, point:, detail:).to_xml
    end

    private

    def build_element(name, attributes)
      Ox::Element.new(name).tap do |e|
        attributes.each do |k, v|
          case v
          when Hash then e << build_element(k, v)
          when Ox::Element then e << v
          else e[k] = v
          end
        end
      end
    end

    def build_point
      build_element("point", @point)
    end

    def build_detail
      build_element("detail", @detail)
    end

    def ox_document
      Ox::Document.new.tap do |doc|
        doc << ox_instruct
        yield doc if block_given?
      end
    end

    def ox_element(tag = "event")
      Ox::Element.new(tag).tap do |e|
        e[:version] = "2.0"

        yield e if block_given?

        e << build_point unless @point.empty?
        e << build_detail unless @detail.empty?
      end
    end

    def ox_instruct
      Ox::Instruct.new(:xml).tap do |i|
        i[:version] = "1.0"
        i[:encoding] = "UTF-8"
        i[:standalone] = "yes"
      end
    end
  end
end
