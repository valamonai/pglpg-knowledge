# frozen_string_literal: true

module Pglpg
  module Knowledge
    STAGES = %i[ingestion acceptance publishing].freeze
    Constraint = Data.define(:name, :arguments, :stages, :severity)
    Violation = Data.define(:path, :rule, :severity, :stage) do
      def message_key = "pglpg.knowledge.#{rule}"
    end

    Validation = Data.define(:statement, :violations) do
      def errors = violations.select { |issue| issue.severity == :error }
      def warnings = violations.select { |issue| issue.severity == :warning }
      def valid? = errors.empty?
    end

    # The adapter resolves a permitted citation ID to its canonical target.
    CitationLink = Data.define(:statement_key, :stance)

    class Constraints
      def initialize(definition)
        @definition = definition
        @items = []
      end

      def compile(&block)
        instance_exec(&block) if block
        @items.freeze
      end

      private

      def constraint(name, *arguments, on: STAGES, severity: :error)
        stages = Array(on).uniq
        if stages.empty? || !(stages - STAGES).empty? || !%i[error warning].include?(severity)
          raise ConfigurationError, "invalid constraint stage or severity"
        end
        unless valid_arguments?(name, arguments)
          raise ConfigurationError, "invalid constraint or arguments for #{@definition.id}"
        end

        @items << Constraint.new(name, arguments.freeze, stages.freeze, severity)
      end

      def valid_arguments?(name, args)
        case name
        when :integer
          @definition.datatype == :quantity && args.empty?
        when :minimum, :maximum
          @definition.datatype == :quantity && args.size == 1 &&
            (args.first.is_a?(Integer) || (args.first.is_a?(BigDecimal) && args.first.finite?))
        when :required_qualifier
          args.size == 1 && @definition.qualifiers.key?(args.first)
        when :allowed_qualifiers
          (args - @definition.qualifiers.keys).empty?
        when :citation_required
          args.empty?
        else
          false
        end
      end
    end
    private_constant :Constraints
  end
end
