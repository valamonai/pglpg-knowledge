# frozen_string_literal: true

module Pglpg
  module Knowledge
    module PostgresInsert
      def self.call(model, attributes, unique_by:, **options)
        # Scoped reads and model find callbacks must still run through the
        # normal lookup. An INSERT result has not passed either of them.
        direct = model.is_a?(Class) && !model.default_scopes? && !model.current_scope &&
                 model.all.values.empty? && model._find_callbacks.empty?
        columns = direct ? model.column_names : [model.primary_key]
        result = model.insert_all([attributes], unique_by:, returning: columns, **options)
        created = !result.empty?
        row = model.instantiate(result.first) if direct && created
        [row, created]
      end
    end
    private_constant :PostgresInsert
  end
end
