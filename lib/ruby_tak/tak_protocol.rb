# frozen_string_literal: true

require "ox"
require "time"

module RubyTAK
  # Translates between CoT XML and version 1 of the TAK Protocol, which is
  # protobuf. The numbers below are the field numbers in TAK's .proto files.
  module TakProtocol
    class Invalid < RubyTAK::Error; end

    MAGIC = 0xBF
    EVENT = 2 # in TakMessage
    DETAIL = 15
    XML_DETAIL = 1

    STRINGS = { type: 1, access: 2, qos: 3, opex: 4, uid: 5, how: 9, caveat: 16, releaseableTo: 17 }.freeze
    TIMES = { time: 6, start: 7, stale: 8 }.freeze
    POINT = { lat: 10, lon: 11, hae: 12, ce: 13, le: 14 }.freeze
    # Children of <detail> that have a message of their own. Everything else, and
    # any of these with unexpected content, travels as XML.
    DETAILS = {
      "contact" => [2, { endpoint: [1, :string], callsign: [2, :string] }],
      "__group" => [3, { name: [1, :string], role: [2, :string] }],
      "precisionlocation" => [4, { geopointsrc: [1, :string], altsrc: [2, :string] }],
      "status" => [5, { battery: [1, :integer] }],
      "takv" => [6, { device: [1, :string], platform: [2, :string], os: [3, :string], version: [4, :string] }],
      "track" => [7, { speed: [1, :double], course: [2, :double] }]
    }.freeze #: Hash[String, [Integer, Hash[Symbol, [Integer, Symbol]]]]

    module_function

    # Returns a frame for a streaming connection: magic byte, length, payload
    def encode(xml)
      # Keep whitespace, which Ox collapses by default
      event = Ox.load(xml, mode: :generic, skip: :skip_none)
      event = event.root if event.is_a?(Ox::Document)
      payload = field(EVENT, encode_event(event))
      [MAGIC].pack("C") + varint(payload.bytesize) + payload
    rescue Ox::Error, EncodingError => e
      raise Invalid, e.message
    end

    # Returns the event in a payload as XML, or nil if it only has control data
    def decode(payload)
      event = fields(payload)[EVENT]
      decode_event(fields(event)) if event
    end

    # Returns the value and the position after it, or nil if more bytes are needed
    def read_varint(bytes, position)
      value = shift = 0
      while (byte = bytes.getbyte(position))
        raise Invalid, "varint is too long" if shift > 63

        value |= (byte & 0x7F) << shift
        shift += 7
        position += 1
        return [value, position] if byte < 0x80
      end
    end

    def encode_event(event)
      point = event.nodes.grep(Ox::Element).find { it.name == "point" }
      raise Invalid, "event has no point" if point.nil?

      result = "".b
      STRINGS.each { |name, number| result << field(number, utf8(event[name])) if event[name] }
      TIMES.each { |name, number| result << field(number, milliseconds(event[name].to_s)) }
      POINT.each { |name, number| result << field(number, Float(point[name])) }
      detail = event.nodes.grep(Ox::Element).find { it.name == "detail" }
      result << field(DETAIL, encode_detail(detail)) if detail
      result
    rescue ArgumentError, TypeError => e
      raise Invalid, e.message
    end

    def encode_detail(detail)
      names = detail.nodes.grep(Ox::Element).map(&:name).tally
      result = "".b
      rest = detail.nodes.reject do |node|
        typed = encode_typed(node) if node.is_a?(Ox::Element) && names[node.name] == 1
        result << typed if typed
        typed
      end
      xml = rest.map { it.is_a?(String) ? utf8(it).encode(xml: :text) : utf8(Ox.dump(it, indent: -1)) }.join
      result << field(XML_DETAIL, xml) unless xml.strip.empty?
      result
    end

    # Returns nil if the element doesn't fit its message exactly
    def encode_typed(element)
      number, attributes = DETAILS[element.name]
      return if attributes.nil? || element.nodes.any?

      names = element.attributes.keys
      names |= [:endpoint] if element.name == "contact" # the only optional one
      return unless names.sort == attributes.keys.sort

      values = element.attributes.to_h { |name, value| [name, convert(value, attributes.fetch(name).last)] }
      return if values.value?(nil)

      field(number, attributes.map { |name, (key, _)| values[name] ? field(key, values[name]) : "".b }.join)
    end

    def convert(text, type)
      case type
      when :string then utf8(text) unless text.empty?
      when :integer then text.to_i if text.match?(/\A\d{1,9}\z/)
      when :double then Float(text, exception: false)
      end
    end

    def decode_event(event)
      attributes = STRINGS.filter_map { |name, number| [name, text(event[number])] if event[number] || %i[type uid how].include?(name) }
      attributes += TIMES.map { |name, number| [name, Time.at(0, integer(event[number]), :millisecond).utc.iso8601(3)] }
      point = POINT.map { |name, number| [name, double(event[number])] }
      xml = %(<?xml version="1.0" encoding="UTF-8"?>\n<event version="2.0"#{attributes_xml(attributes)}><point#{attributes_xml(point)}/>)
      xml << "<detail>#{decode_detail(fields(event[DETAIL]))}</detail>" if event[DETAIL]
      xml << "</event>"
    end

    def decode_detail(detail)
      xml = text(detail[XML_DETAIL])
      # It would end the event early and let the sender smuggle in another one
      raise Invalid, "event inside detail" if xml.match?(%r{</(event|auth)}i)

      present = Ox.load("<detail>#{xml}</detail>", mode: :generic).nodes.grep(Ox::Element).map(&:name)
      DETAILS.each do |name, (number, attributes)|
        next if detail[number].nil? || present.include?(name) # XML takes precedence

        xml += "<#{name}#{attributes_xml(decode_typed(fields(detail[number]), attributes))}/>"
      end
      xml
    rescue Ox::Error => e
      raise Invalid, e.message
    end

    def decode_typed(message, attributes)
      attributes.filter_map do |name, (number, type)|
        next if name == :endpoint && message[number].nil?

        [name, { string: method(:text), integer: method(:integer), double: method(:double) }.fetch(type).call(message[number])]
      end
    end

    def attributes_xml(attributes)
      attributes.map { |name, value| " #{name}=#{value.to_s.encode(xml: :attr).gsub("\n", "&#10;")}" }.join
    end

    def milliseconds(time)
      value = (Time.iso8601(time).to_r * 1000).to_i
      value.negative? ? raise(Invalid, "time is before 1970") : value
    end

    # Protobuf text has to be UTF-8, whatever the XML used
    def utf8(text)
      text = text.encode(Encoding::UTF_8) unless text.encoding == Encoding::BINARY
      text = text.dup.force_encoding(Encoding::UTF_8)
      text.valid_encoding? ? text : raise(Invalid, "text is not UTF-8")
    end

    def varint(value)
      bytes = [] #: Array[Integer]
      while value > 0x7F
        bytes << ((value & 0x7F) | 0x80)
        value >>= 7
      end
      (bytes << value).pack("C*")
    end

    # Leaves out zeros, like other implementations
    def field(number, value)
      return "".b if [0, 0.0].include?(value)

      case value
      when Integer then varint(number << 3) + varint(value)
      when Float then varint((number << 3) | 1) + [value].pack("E")
      else varint((number << 3) | 2) + varint(value.bytesize) + value.b
      end
    end

    # Returns integers, 8 byte strings for doubles, or strings by field number
    def fields(bytes)
      raise Invalid, "expected a message" unless bytes.is_a?(String)

      result = {} #: Hash[Integer, untyped]
      position = 0
      while position < bytes.bytesize
        key, position = complete(read_varint(bytes, position))
        case key & 7
        when 0 then value, position = complete(read_varint(bytes, position))
        when 1 then value, position = take(bytes, position, 8)
        when 2
          size, position = complete(read_varint(bytes, position))
          value, position = take(bytes, position, size)
        when 5 then value, position = take(bytes, position, 4)
        else raise Invalid, "unknown wire type"
        end
        result[key >> 3] = value
      end
      result
    end

    def take(bytes, position, size)
      raise Invalid, "message is cut off" if position + size > bytes.bytesize

      [bytes.byteslice(position, size).to_s, position + size]
    end

    def complete(result)
      result || raise(Invalid, "message is cut off")
    end

    # Protobuf leaves out fields that are empty or zero
    def text(value)
      string = value.to_s.dup.force_encoding(Encoding::UTF_8)
      raise Invalid, "expected text" unless (value.nil? || value.is_a?(String)) && string.valid_encoding?

      string
    end

    def integer(value)
      value.is_a?(String) ? raise(Invalid, "expected an integer") : value.to_i
    end

    def double(value)
      return 0.0 if value.nil?
      raise Invalid, "expected a double" unless value.is_a?(String) && value.bytesize == 8

      number = value.unpack1("E").to_f
      number.finite? ? number : raise(Invalid, "expected a finite number")
    end
  end
end
