# frozen_string_literal: true

require "set"

module Pglpg
  module Knowledge
    # Checks the availability of immutable version IDs with the host's viewer scope.
    class VersionAvailability
      class Unavailable < StandardError; end

      class VersionSet
        attr_reader :ids

        def initialize(versions)
          @ids = versions.map do |version|
            unless version.is_a?(String) && !version.empty?
              raise ArgumentError, "expected nonempty version IDs"
            end

            -version
          end.to_set.freeze
          freeze
        end
      end

      class Result
        attr_reader :available_versions

        def initialize(available_versions:, proof:)
          @available_versions = available_versions.freeze
          @proof = proof
          freeze
        end

        def available?(version) = available_versions.include?(version)
        def reusable? = !@proof.nil?

        private

        attr_reader :proof
      end

      def initialize(lookup:, generation: nil, batch_size: 100)
        unless lookup.respond_to?(:call) && (generation.nil? || generation.respond_to?(:call))
          raise ArgumentError, "expected callable availability checks"
        end
        unless batch_size.is_a?(Integer) && batch_size.positive?
          raise ArgumentError, "expected a positive batch size"
        end

        @lookup = lookup
        @generation = generation
        @batch_size = batch_size
        @identity = Object.new.freeze
      end

      def verify(versions, audience:, revision:, previous: nil)
        version_set = versions.is_a?(VersionSet) ? versions : nil
        ids = (version_set || VersionSet.new(versions)).ids
        audience = text(audience)
        revision = text(revision) unless revision.is_a?(Integer)
        scope = { audience:, revision: }
        return result if ids.empty?

        before = generation_at(scope)
        proof = [@identity, scope.freeze, version_set, before].freeze if before && version_set
        return previous if proof && previous.is_a?(Result) && previous.__send__(:proof) == proof

        available = Set.new
        complete = true
        ids.each_slice(@batch_size) do |batch|
          found = lookup(batch.freeze, scope)
          if found
            available.merge(found)
          else
            complete = false
          end
        end

        after = generation_at(scope)
        return result unless before == after

        result(available, proof: complete ? proof : nil)
      end

      private

      def text(value)
        return -value if value.is_a?(String) && !value.empty?

        raise ArgumentError, "expected a nonempty string"
      end

      def generation_at(scope)
        token = @generation&.call(**scope)
        return token if token.is_a?(Integer)
        return -token if token.is_a?(String) && !token.empty?

        nil
      rescue Unavailable
        nil
      end

      def lookup(batch, scope)
        found = @lookup.call(batch, **scope)
        return unless found.is_a?(Array) || found.is_a?(Set)

        # Use the immutable request IDs in the result and reject unexpected IDs.
        requested = batch.to_h { |id| [id, id] }
        return unless found.all? { |id| requested.key?(id) }

        found.map { |id| requested.fetch(id) }
      rescue Unavailable
        nil
      end

      def result(available_versions = Set.new, proof: nil)
        Result.new(available_versions:, proof:)
      end
    end
  end
end
