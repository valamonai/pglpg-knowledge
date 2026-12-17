# frozen_string_literal: true

module Pglpg
  module Knowledge
    class Validator
      def initialize(registry, builder, stage)
        raise ArgumentError, "unknown validation stage" unless STAGES.include?(stage)

        @registry = registry
        @vocabulary = registry.vocabulary
        @builder = builder
        @stage = stage
        @issues = []
      end

      def validate(input, accepted:, &support)
        @statement = build(input)
        return result unless @statement

        @rule = @registry.rule(@statement.property, version: @statement.definition_version)
        @qualifiers = @statement.qualifiers.group_by(&:property)
        @scope = @vocabulary.scope_key(@statement)
        check_completeness
        check_selection(accepted) unless @stage == :ingestion
        @rule.constraints.each do |constraint|
          apply(constraint, support) if constraint.stages.include?(@stage)
        end
        result
      end

      private

      def build(input)
        attributes = input.is_a?(Statements::Statement) ? input.to_attributes : input
        raise ArgumentError, "expected a statement or attribute hash" unless attributes.is_a?(Hash)

        missing = %i[subject property value] - attributes.keys
        missing.each { |name| issue([name], :required) }
        return unless missing.empty?

        @builder.build(**attributes)
      rescue Statements::ValidationError => e
        issue(e.path, e.code)
        nil
      end

      def issue(path, name, severity = :error)
        @issues << Violation.new(path.freeze, name, severity, @stage)
      end

      def result = Validation.new(@statement, @issues.freeze)

      def check_completeness
        severity = @stage == :ingestion ? :warning : :error
        issue([:value], :unknown_value, severity) if @statement.value == Statements::Values.unknown
        return if @scope

        issue([:qualifiers], :incomplete_scope, severity)
      end

      # Only compare the proposed effective selections, never all candidates.
      def check_selection(accepted)
        raise ArgumentError, "expected an array of accepted statements" unless accepted.is_a?(Array)

        return if accepted.empty? || !@scope

        identity = @vocabulary.identity_key(@statement)
        accepted.each_with_index do |other, index|
          next unless @vocabulary.scope_key(other) == @scope
          next if @vocabulary.identity_key(other) == identity

          if @rule.cardinality == :single
            issue([:accepted, index], :single_value)
          elsif @registry.compare(@statement, other) == :conflicting
            issue([:accepted, index], :conflict)
          end
        end
      end

      def apply(constraint, support)
        name, args, severity = constraint.name, constraint.arguments, constraint.severity
        case name
        when :required_qualifier
          values = @qualifiers.fetch(args.first, [])
          unless values.any? { |pair| !Statements::Values.special?(pair.value) }
            issue([:qualifiers, args.first], name, severity)
          end
        when :allowed_qualifiers
          (@qualifiers.keys - args).each { |q| issue([:qualifiers, q], name, severity) }
        when :citation_required
          @supported = support && support.call(@statement) unless defined?(@supported)
          issue([:citations], name, severity) unless @supported
        else
          numeric(name, args.first, severity)
        end
      end

      def numeric(name, limit, severity)
        quantity = @statement.value
        return if Statements::Values.special?(quantity)

        definition = @vocabulary.definition_for(@rule.property, version: @rule.version)
        factor = definition.conversions.fetch(quantity.unit, 1)
        %i[amount min max].each do |part|
          number = quantity.public_send(part)
          next if number.nil?

          converted = number.to_r * factor
          valid = case name
                  when :integer then converted.denominator == 1
                  when :minimum then converted >= limit.to_r
                  when :maximum then converted <= limit.to_r
                  end
          issue([:value, part], name, severity) unless valid
        end
      end
    end
    private_constant :Validator
  end
end
