defmodule Ryker.Repo.Migrations.RetireBundledRoutingModel do
  use Ecto.Migration

  def up do
    schema = String.replace(prefix() || "public", "\"", "\"\"")

    execute("""
    WITH retired AS (
      UPDATE "#{schema}".work_settings
         SET local_routing_mode = 'off', local_routing_endpoint = NULL, local_routing_model = NULL
       WHERE local_routing_endpoint ~* '^http://routing-model(:[0-9]+)?(/|$)'
       RETURNING id
    )
    UPDATE "#{schema}".local_routing_comparisons
       SET status = 'failed', next_attempt_at = NULL, last_error = 'Bundled comparison server retired.',
           updated_at = timezone('UTC', now())
     WHERE status = 'pending' AND EXISTS (SELECT 1 FROM retired)
    """)
  end

  # The previous release also accepts an operator-supplied comparison server.
  def down, do: :ok
end
