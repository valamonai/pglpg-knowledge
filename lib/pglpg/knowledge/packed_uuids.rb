# frozen_string_literal: true

module Pglpg
  module Knowledge
    module PackedUUIDs
      WIDTH = 16
      PATTERN = /\A[0-9a-f]{8}(?:-[0-9a-f]{4}){3}-[0-9a-f]{12}\z/

      def self.pack(id)
        [id.delete("-")].pack("H*") if id.is_a?(String) && PATTERN.match?(id)
      end

      def self.unpack(bytes, index)
        return unless index >= 0 && index < bytes.bytesize / WIDTH

        id = bytes.unpack1("H32", offset: index * WIDTH)
        [20, 16, 12, 8].each { |offset| id.insert(offset, "-") }
        id.freeze
      end

      def self.position(bytes, packed)
        (0...(bytes.bytesize / WIDTH)).bsearch { |index| bytes.byteslice(index * WIDTH, WIDTH) <= packed }
      end
    end
    private_constant :PackedUUIDs
  end
end
