# frozen_string_literal: true

module Pglpg
  module Knowledge
    Rule = Data.define(:property, :version, :cardinality, :scope, :conflicts, :constraints)
    Keys = Data.define(:statement, :scope)

    class Registry
      attr_reader :vocabulary

      def initialize(vocabulary:, &block)
        raise ConfigurationError, "expected a Statements vocabulary" unless vocabulary.is_a?(Statements::Vocabulary)
        raise ConfigurationError, "declare at least one property" unless block

        @vocabulary = vocabulary
        @rules = {}
        instance_eval(&block)
        raise ConfigurationError, "declare at least one property" if @rules.empty?

        @rules.freeze
        freeze
      end

      def rule(property, version: nil)
        definition = resolve(property, version)
        @rules.fetch([property, definition.version]) do
          raise ConfigurationError, "unconfigured review property or version"
        end
      end

      def for(context, project:, host:)
        Session.new(self, context, project, host)
      end

      def validate(input, stage:, accepted: [])
        Validator.new(self, vocabulary, stage).validate(input, accepted:)
      end

      def compare(left, right)
        policy = rule(left.property, version: left.definition_version)
        rule(right.property, version: right.definition_version)
        relation = vocabulary.compare(left, right)
        return relation unless relation == :disjoint

        empty = [left, right].any? { |s| s.value == Statements::Values.no_value }
        policy.conflicts == :disjoint || empty ? :conflicting : :compatible
      end

      private

      def single(property, version: nil, conflicts: :disjoint, &block)
        register(property, version, :single, conflicts, &block)
      end

      def multiple(property, version: nil, conflicts: :coexist, &block)
        register(property, version, :multiple, conflicts, &block)
      end

      def resolve(property, version)
        return vocabulary.definition_for(property) if version.nil?

        vocabulary.definition_for(property, version:)
      end

      def register(property, version, cardinality, conflicts, &block)
        definition = resolve(property, version)
        key = [property, definition.version].freeze
        raise ConfigurationError, "duplicate property and version" if @rules.key?(key)
        raise ConfigurationError, "invalid conflict policy" unless %i[disjoint coexist].include?(conflicts)

        constraints = Constraints.new(definition).compile(&block)
        @rules[key] = Rule.new(property, definition.version, cardinality, definition.scope, conflicts, constraints)
      end
    end
  end
end
