defmodule Ryker.Repo.Migrations.AllowRoutingClarifications do
  use Ecto.Migration

  # A clarification owns a request just as reply does, but creates no Work
  # session. Extend only the two checks that enumerate routing actions; keep
  # all retained decisions and their fingerprints untouched.
  def up do
    alter table(:delivery_routing_responses) do
      add(:question_history, :map)
    end

    for {table, name} <- [
          {"ingress_inbox_entries", "ingress_inbox_decision_matches_status"},
          {"standing_assignment_runs", "standing_assignment_run_valid"}
        ] do
      execute("""
      DO $$
      DECLARE definition text;
      BEGIN
        SELECT pg_get_constraintdef(oid) INTO STRICT definition
          FROM pg_constraint WHERE conrelid = '#{table}'::regclass AND conname = '#{name}';
        definition := replace(definition, '''reply''::text', '''reply''::text, ''ask''::text');
        ALTER TABLE #{table} DROP CONSTRAINT #{name};
        EXECUTE 'ALTER TABLE #{table} ADD CONSTRAINT #{name} ' || definition || ' NOT VALID';
      END $$;
      """)

      execute("ALTER TABLE #{table} VALIDATE CONSTRAINT #{name}")
    end
  end

  def down do
    raise "routing clarifications retain request history; restore the pre-deploy backup instead"
  end
end
