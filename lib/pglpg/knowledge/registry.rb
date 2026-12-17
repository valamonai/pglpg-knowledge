# frozen_string_literal: true

module Pglpg
  module Knowledge
    Rule = Data.define(:property, :version, :cardinality, :scope)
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

      private

      def single(property, version: nil) = register(property, version, :single)
      def multiple(property, version: nil) = register(property, version, :multiple)

      def resolve(property, version)
        return vocabulary.definition_for(property) if version.nil?

        vocabulary.definition_for(property, version:)
      end

      def register(property, version, cardinality)
        definition = resolve(property, version)
        key = [property, definition.version].freeze
        raise ConfigurationError, "duplicate property and version" if @rules.key?(key)

        @rules[key] = Rule.new(property, definition.version, cardinality, definition.scope)
      end
    end
  end
end
