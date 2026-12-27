defmodule Ryker.ControlPlane.FailureDismissalMigrationTest do
  use Ryker.MigrationCase
  alias Ryker.ControlPlane.FailureProjection
  alias Ryker.Episodes
  alias Ryker.Fixtures.Episodes, as: Fixtures
  alias Ryker.Fixtures.WorkSessions
  alias Ryker.Operator.FailureDismissal
  alias Ryker.Work

  @version 20_261_227_000_100

  # More specific wording reopened 24 previously acknowledged stops. A later
  # failure must stay visible even if it uses the same outer code.
  test "only unchanged blocked owners inherit a previous acknowledgement" do
    now = Repo.now!()
    left = DateTime.add(now, 60, :second)
    old = blocked!("unchanged")
    changed = blocked!("changed")
    newer = blocked!("newer")
    :ok = migrate_down(@version)

    for {episode, at} <- [{old, left}, {changed, left}, {newer, DateTime.add(now, -60, :second)}] do
      {1, _} =
        Repo.insert_all("failure_dismissals", [
          %{
            kind: "work",
            ref: episode.key,
            failure_summary: "work_execution_blocked",
            left_by: "operator",
            left_at: DateTime.to_naive(at)
          }
        ])
    end

    changed
    |> Ecto.Changeset.change(updated_at: DateTime.add(left, 10, :second))
    |> Repo.update!()

    :ok = migrate_up(@version)

    assert {:ok, %{left_at: ^left}} = FailureProjection.fetch("work", old.key)
    assert {:ok, %{left_at: nil}} = FailureProjection.fetch("work", changed.key)
    assert {:ok, %{left_at: nil}} = FailureProjection.fetch("work", newer.key)
    assert {:ok, open} = FailureProjection.list(%{})
    assert MapSet.new(open, & &1.ref) == MapSet.new([changed.key, newer.key])

    saved = Repo.get_by!(FailureDismissal, kind: "work", ref: old.key)
    assert saved.failure_summary == "work_execution_blocked"
    assert saved.left_at == left
    assert saved.left_by == "operator"
  end

  defp blocked!(suffix) do
    {:ok, %{episode: episode}} =
      Episodes.apply(
        Fixtures.admit_input(%{
          episode_id: Ecto.UUID.generate(),
          episode_key: "ack:" <> suffix,
          native_input_id: "notice:" <> suffix,
          turn_ref: "turn:" <> suffix
        })
      )

    {:ok, _} = WorkSessions.pin_episode(episode.id, "test-policy", String.duplicate("f", 64))
    {:ok, claim} = Work.Custody.claim_next("ack:" <> suffix, 60)
    assert claim.episode.id == episode.id

    claim.turn
    |> Ecto.Changeset.change(
      status: :blocked,
      lease_ref: nil,
      lease_owner: nil,
      lease_expires_at: nil,
      last_error_code: "work_execution_blocked",
      last_error_detail: "work_retry_exhausted: {:work_retry_exhausted, :attempts}"
    )
    |> Repo.update!()

    episode
  end
end
