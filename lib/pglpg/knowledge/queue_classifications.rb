# frozen_string_literal: true

module Pglpg
  module Knowledge
    # Immutable, dictionary-encoded classifications indexed by canonical UUID.
    class QueueClassifications
      include Enumerable

      class PrefixKeys
        include Enumerable

        def initialize(map, first, last)
          @map, @first, @last = map, first, last
          @size = map.__send__(:count_range, first, last)
          freeze
        end

        attr_reader :size
        def empty? = size.zero?

        def any?(*patterns, &block)
          return !empty? if patterns.empty? && !block

          super
        end

        def include?(id)
          index = @map.__send__(:classification_index, id)
          index ? (@first...@last).cover?(index) : false
        end

        def each(&block)
          return enum_for(__method__) { size } unless block

          @map.__send__(:each_key_in_range, @first, @last, &block)
          self
        end
      end
      private_constant :PrefixKeys

      def self.pack(classifications)
        return classifications if classifications.is_a?(self)
        return unless classifications.is_a?(Hash) && classifications.size < 2**32

        values = classifications.values.uniq
        return unless values.all? do |value|
          value.is_a?(String) && value.valid_encoding? && (value.ascii_only? || value.encoding == Encoding::UTF_8)
        end

        values.sort!
        indices = values.each_with_index.to_h
        counts = Array.new(values.size, 0)
        offsets = [0]
        values.each { |value| offsets << offsets.last + value.bytesize }
        return if offsets.last >= 2**32

        keys = +"".b
        rows = +"".b
        return unless classifications.keys.all? { |id| PackedUUIDs::PATTERN.match?(id) if id.is_a?(String) }

        classifications.keys.sort!.reverse_each do |id|
          keys << PackedUUIDs.pack(id)
          index = indices.fetch(classifications.fetch(id))
          rows << [index].pack("N")
          counts[index] += 1
        end
        sums = [0]
        counts.each { |count| sums << sums.last + count }
        new(keys, rows, offsets.pack("N*"), sums.pack("N*"), values.join.b)
      end

      def initialize(keys, rows, offsets, sums, dictionary)
        @keys, @rows, @offsets, @sums, @dictionary = [keys, rows, offsets, sums, dictionary].map(&:freeze)
        @size = @keys.bytesize / PackedUUIDs::WIDTH
        @distinct = @offsets.bytesize / 4 - 1
        freeze
      end
      private_class_method :new

      attr_reader :size
      alias length size
      def empty? = size.zero?

      def [](id)
        index = classification_index(id)
        value_at(index) if index
      end

      def fetch(id, *default)
        raise ArgumentError, "expected at most one default" if default.size > 1

        index = classification_index(id)
        return value_at(index) if index
        return yield(id) if block_given?
        return default.first unless default.empty?

        raise KeyError.new("classification key missing", key: id, receiver: self)
      end

      def ==(other)
        return segments == other.segments if other.is_a?(QueueClassifications)

        other.is_a?(Hash) && size == other.size && each_pair.all? { |id, value| other[id] == value }
      end

      def key?(id) = !key_index(id).nil?
      alias include? key?

      def each_pair
        return enum_for(__method__) { size } unless block_given?

        size.times { |i| yield PackedUUIDs.unpack(@keys, i), value_at(@rows.unpack1("N", offset: i * 4)) }
        self
      end
      alias each each_pair

      def each_key
        return enum_for(__method__) { size } unless block_given?

        size.times { |i| yield PackedUUIDs.unpack(@keys, i) }
        self
      end

      def keys = each_key.to_a
      def values = each_pair.map { |_, value| value }
      def to_h = each_pair.to_h
      def except(*ids) = to_h.except(*ids)

      def count_for(value)
        index = lower_bound(value)
        value_at(index) == value ? word(@sums, index + 1) - word(@sums, index) : 0
      end

      def count_prefix(prefix) = count_range(*prefix_bounds(prefix))
      def keys_with_prefix(prefix) = PrefixKeys.new(self, *prefix_bounds(prefix))

      # Enumerate distinct labels or version IDs with an optional prefix.
      def each_classification(prefix: nil)
        return enum_for(__method__, prefix:) unless block_given?

        first, last = prefix ? prefix_bounds(prefix) : [0, @distinct]
        (first...last).each { |i| yield value_at(i) }
        self
      end

      protected

      def segments = [@keys, @rows, @offsets, @sums, @dictionary]

      private

      def count_range(first, last) = word(@sums, last) - word(@sums, first)

      def classification_index(id)
        index = key_index(id)
        word(@rows, index) if index
      end

      def each_key_in_range(first, last)
        size.times do |index|
          label = word(@rows, index)
          yield PackedUUIDs.unpack(@keys, index) if label >= first && label < last
        end
      end

      def key_index(id)
        packed = PackedUUIDs.pack(id)
        return unless packed

        index = PackedUUIDs.position(@keys, packed)
        index if index && @keys.byteslice(index * PackedUUIDs::WIDTH, PackedUUIDs::WIDTH) == packed
      end

      def word(segment, index) = segment.unpack1("N", offset: index * 4)

      def value_at(index)
        return if index >= @distinct

        offset = word(@offsets, index)
        @dictionary.byteslice(offset, word(@offsets, index + 1) - offset).force_encoding(Encoding::UTF_8).freeze
      end

      def lower_bound(value)
        (0...@distinct).bsearch { |index| value_at(index) >= value } || @distinct
      end

      def prefix_bounds(prefix)
        first = lower_bound(prefix)
        last = (first...@distinct).bsearch { |index| value_at(index)[0, prefix.length] > prefix } || @distinct
        [first, last]
      end
    end
  end
end
