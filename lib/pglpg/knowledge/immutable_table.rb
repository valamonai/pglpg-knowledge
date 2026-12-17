# frozen_string_literal: true

module Pglpg
  module Knowledge
    module ImmutableTable
      def self.protect!(connection, name)
        function = connection.quote_table_name("#{name}_immutable")
        connection.execute(<<~SQL)
          CREATE FUNCTION #{function}() RETURNS trigger LANGUAGE plpgsql AS $body$
          BEGIN
            RAISE EXCEPTION 'records are immutable';
          END
          $body$
        SQL
        connection.execute(<<~SQL)
          CREATE TRIGGER preserve_records BEFORE UPDATE OR DELETE ON #{connection.quote_table_name(name)}
            FOR EACH ROW EXECUTE FUNCTION #{function}()
        SQL
      end
    end
    private_constant :ImmutableTable
  end
end
