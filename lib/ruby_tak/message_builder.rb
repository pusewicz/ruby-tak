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
            }, detail_elements: { "link" => link })
    end

    # detail holds the attributes of <detail>, detail_elements its children by name
    def initialize(attributes = {}, tag: "event", point: nil, detail: nil, detail_elements: {})
      @attributes = attributes
      @tag = tag
      @point = point || { lat: 0, lon: 0, hae: 0, ce: 9_999_999, le: 9_999_999 }
      @detail = detail || {}
      @detail_elements = detail_elements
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

    def self.build(attributes = {}, tag: "event", point: nil, detail: nil, detail_elements: {})
      new(attributes, tag:, point:, detail:, detail_elements:).to_xml
    end

    private

    def build_element(name, attributes)
      Ox::Element.new(name).tap do |e|
        attributes.each { |k, v| e[k] = v }
      end
    end

    def build_point
      build_element("point", @point)
    end

    def build_detail
      build_element("detail", @detail).tap do |e|
        @detail_elements.each { |name, attributes| e << build_element(name, attributes) }
      end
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
        e << build_detail unless @detail.empty? && @detail_elements.empty?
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
