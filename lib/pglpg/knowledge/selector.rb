# frozen_string_literal: true

require "json"

module Pglpg
  module Knowledge
    Selector = Data.define(:kind, :attributes) do
      def self.whole = new(:whole, {})
      def self.page(number) = new(:page, { page: number })
      def self.paragraph(number, page: nil) = new(:paragraph, { paragraph: number, page: }.compact)

      def self.quote(exact:, prefix: "", suffix: "", page: nil)
        new(:quote, { exact:, prefix:, suffix:, page: }.compact)
      end

      def self.offsets(start:, finish:, page: nil)
        new(:offsets, { start:, finish:, page: }.compact)
      end

      def self.region(x:, y:, width:, height:, page: nil)
        new(:region, { x:, y:, width:, height:, page: }.compact)
      end

      def self.media(start_ms:, end_ms:) = new(:media, { start_ms:, end_ms: })

      def initialize(kind:, attributes:)
        raise ArgumentError, "expected selector fields" unless attributes.is_a?(Hash)

        fields = attributes.transform_values { |v| v.is_a?(String) ? -v : v }
        raise ArgumentError, "invalid selector" unless valid?(kind, fields)

        super(kind:, attributes: fields.sort.to_h.freeze)
      end

      def canonical = JSON.generate([1, kind, attributes]).freeze
      def inspect = "#<Selector #{kind}>"
      alias to_s inspect

      def self.load(data)
        version, kind, fields = JSON.parse(data, symbolize_names: true)
        raise ArgumentError unless version == 1 && kind.is_a?(String)

        result = new(kind.to_sym, fields)
        raise ArgumentError unless result.canonical == data

        result
      rescue JSON::ParserError, ArgumentError, TypeError
        raise ArgumentError, "invalid selector data", cause: nil
      end

      private

      def valid?(kind, fields)
        values = fields.dup
        if values.key?(:page) && %i[paragraph quote offsets region].include?(kind)
          return false unless positive?(values.delete(:page))
        end
        case kind
        when :whole then values.empty?
        when :page then values.size == 1 && positive?(values[:page])
        when :paragraph then values.size == 1 && positive?(values[:paragraph])
        when :quote
          values.size == 3 && %i[exact prefix suffix].all? { |name| text?(values[name]) } &&
            !values[:exact].strip.empty?
        when :offsets then values.size == 2 && range?(values[:start], values[:finish])
        when :media then values.size == 2 && range?(values[:start_ms], values[:end_ms])
        when :region
          values.size == 4 && origin?(values[:x]) && origin?(values[:y]) &&
            positive?(values[:width]) && positive?(values[:height])
        end
      end

      def text?(value)
        value.is_a?(String) && (value.ascii_only? || value.encoding == Encoding::UTF_8) &&
          value.valid_encoding? && !value.include?("\0")
      end

      def origin?(n) = n.is_a?(Integer) && n >= 0
      def positive?(n) = n.is_a?(Integer) && n.positive?
      def range?(a, b) = origin?(a) && positive?(b) && a < b
    end
  end
end
