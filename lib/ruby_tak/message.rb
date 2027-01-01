# frozen_string_literal: true

require "forwardable"
require "ox"
require "time"

# https://gist.github.com/a-f-G-U-C/77fed4e7aea38e27f3c50583e840a35b

module RubyTAK
  class Message < String
    extend Forwardable

    def_delegators :parsed_message, :name, :attributes, :nodes, :detail

    IDENT_KEYS = %w[__group contact takv].freeze
    NullMessage = Struct.new(:name, :attributes, :nodes, :detail, :cot)

    def initialize(*)
      super
      @parsed_message = nil
      @to_protobuf = nil
    end

    def event?
      parsed_message.name == "event"
    end

    def ping?
      return false unless event?

      parsed_message.attributes[:type] == "t-x-c-t"
    end

    # Where someone or something is, as opposed to chat, alerts, control messages etc.
    def position?
      event? && attributes[:type].to_s.start_with?("a-")
    end

    def stale?(now = Time.now)
      Time.iso8601(attributes[:stale].to_s) < now
    rescue ArgumentError
      true
    end

    def marti?
      marti_dests.any?
    end

    # Attributes of each <dest>, which names a recipient by uid, callsign or both
    def marti_dests
      return [] unless parsed_message.respond_to?(:detail)
      return [] unless parsed_message.detail.respond_to?(:marti)

      child_elements(parsed_message.detail.marti).filter { it.name == "dest" }.map(&:attributes)
    end

    # What a mission says about a map item, next to its event
    def item_details
      point = parsed_message.locate("point").first
      color = first_attribute("detail/color/@argb", "detail/color/@value")
      {
        "type" => attributes[:type],
        "callsign" => first_attribute("detail/contact/@callsign"),
        "iconsetPath" => first_attribute("detail/usericon/@iconsetpath", "detail/usericon/@iconsetPath"),
        "color" => color,
        "location" => point && { "lat" => point.attributes[:lat].to_f, "lon" => point.attributes[:lon].to_f }
      }.compact
    end

    def contact
      return unless parsed_message.respond_to?(:detail)
      return unless parsed_message.detail.respond_to?(:contact)

      parsed_message.detail.contact
    end

    def cot
      return unless parsed_message.respond_to?(:cot)

      parsed_message.cot
    end

    def group
      return unless parsed_message.respond_to?(:detail)
      return unless parsed_message.detail.respond_to?(:__group)

      parsed_message.detail.__group
    end

    def ident?
      return false unless parsed_message.respond_to?(:detail)

      (child_elements(parsed_message.detail).map(&:name) & IDENT_KEYS).sort == IDENT_KEYS
    end

    # Kept, because the same message usually goes to many clients
    def to_protobuf
      @to_protobuf ||= TakProtocol.encode(to_s)
    end

    # The version of the TAK Protocol that the client asks to switch to
    def requested_protocol
      parsed_message.locate("detail/TakControl/TakRequest/@version").first if attributes[:type] == "t-x-takp-q"
    end

    def to_xml
      Ox.dump(parsed_message)
    end

    private

    def first_attribute(*paths)
      paths.filter_map { parsed_message.locate(it).first }.first
    end

    # Skips text and comments, which have no name
    def child_elements(node)
      node.nodes.grep(Ox::Element)
    end

    def parsed_message
      @parsed_message ||= begin
        MessageParser.parse(to_s)
      rescue Ox::Error => e
        NullMessage.new("error", { error: e.message }, [], nil, nil)
      end
    end
  end
end
