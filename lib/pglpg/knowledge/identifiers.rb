# frozen_string_literal: true

module Pglpg
  module Knowledge
    # Keep opaque logical IDs independent of node and edge representations.
    module Identifier
      def self.normalize(value)
        unless value.is_a?(String) && !value.strip.empty? || value.is_a?(Integer) && value.positive?
          raise ArgumentError, "expected a nonblank string or positive integer"
        end

        -value.to_s
      end

      def initialize(value:)
        super(value: Identifier.normalize(value))
      end

      def to_s = value
    end
    private_constant :Identifier

    AssertionId = Data.define(:value) { include Identifier }
    AssessmentId = Data.define(:value) { include Identifier }
    CitationId = Data.define(:value) { include Identifier }
    SuggestionId = Data.define(:value) { include Identifier }
    ResolutionId = Data.define(:value) { include Identifier }
    ReferenceId = Data.define(:value) { include Identifier }
    QuestionId = Data.define(:value) { include Identifier }
  end
end
