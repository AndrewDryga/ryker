defmodule Ryker.ControlPlane.FailureListingTest do
  use Ryker.DataCase, async: true
  alias Ryker.ControlPlane.{Activity, FailureProjection, Pages, Projection}
  alias Ryker.ControlPlane.OverviewProjection
  alias Ryker.Delivery.PlatformAction
  alias Ryker.Episodes
  alias Ryker.Episodes.Episode
  alias Ryker.Fixtures.Answers
  alias Ryker.Fixtures.Episodes, as: EpisodeFixtures
  alias Ryker.Fixtures.WorkSessions
  alias Ryker.Operator.Delivery, as: DeliveryOperator
  alias Ryker.Operator.FailureDismissals
  alias Ryker.Slack.AppHome
  alias Ryker.Work.Custody

  setup do
    %{turn: work_turn!()}
  end

  # Blocked replies were read oldest first, a hundred of each kind, and the page
  # then kept the newest hundred of what it had read. Once more than a hundred
  # replies were blocked, the newest ones, the replies people were still
  # waiting for, were cut before anything sorted them, and nothing on the page
  # said that anything was missing.
  test "the newest blocked replies are listed first, and older ones are a page away, never dropped",
       %{turn: turn} do
    base = ~U[2099-01-01 00:00:00.000000Z]

    # Oldest first: refs[0] stopped first, refs[100] most recently.
    refs =
      for index <- 0..100, do: blocked_reply!(turn, index, DateTime.add(base, index, :second))

    newest = List.last(refs)
    oldest = hd(refs)

    assert {:ok, [first | _rest]} = DeliveryOperator.list_blocked(100)
    assert first.delivery_ref == newest

    assert {:ok, page_one} = FailureProjection.list(%{})
    assert length(page_one) == 100
    assert hd(page_one).ref == newest
    refute Enum.any?(page_one, &(&1.ref == oldest))

    listed = page(%{})
    assert listed =~ ~s(href="/failures?page=2")
    assert listed =~ "Older failures"

    assert {:ok, [%{ref: ^oldest}]} = FailureProjection.list(%{"page" => "2"})

    older = page(%{"page" => "2"})
    assert older =~ ~s(href="/failures")
    assert older =~ "Newer failures"
    refute older =~ "page=3"

    # A page that is not a number is the first page, not an error.
    assert {:ok, ^page_one} = FailureProjection.list(%{"page" => "second"})
  end

  # A full page ran the whole projection a second time, every kind and every
  # row's decoration, only to learn whether a next page existed (2026-10-04
  # review). The one read that fills the page also says whether more exist.
  test "a full page of failures is read once, and still knows there are older ones", %{turn: turn} do
    base = ~U[2099-01-01 00:00:00.000000Z]
    for index <- 0..100, do: blocked_reply!(turn, index, DateTime.add(base, index, :second))

    reads = start_supervised!({Agent, fn -> 0 end})

    counting =
      Map.update!(Projection.callbacks(), :failures, fn read ->
        fn params ->
          Agent.update(reads, &(&1 + 1))
          read.(params)
        end
      end)

    page = Pages.page(["failures"], %{}, %{projection: counting})
    assert page.status == 200
    assert page.body =~ ~s(href="/failures?page=2")
    assert Agent.get(reads, & &1) == 1
  end

  test "a page that holds every failure offers no other page", %{turn: turn} do
    blocked_reply!(turn, 0, ~U[2099-01-01 00:00:00.000000Z])

    assert {:ok, [_one]} = FailureProjection.list(%{})
    listed = page(%{})
    refute listed =~ "page=2"
    refute listed =~ "Older failures"
  end

  # Even one dismissal made the last legal page exceed the operator limit.
  test "leaving one failure preserves all valid pages", %{turn: turn} do
    ref = blocked_reply!(turn, 0, ~U[2099-01-01 00:00:00.000000Z])
    assert {:ok, [row]} = FailureProjection.list(%{})
    assert row.ref == ref

    assert {:ok, _dismissal} =
             FailureDismissals.leave(row.kind, ref, row.summary, "operator")

    assert {:ok, %{rows: []}} = FailureProjection.page(%{"page" => "100"})
  end

  # Two different stops used the same outer code and hid the second failure.
  test "a different task stop cause is shown after a dismissal", %{turn: turn} do
    turn =
      turn
      |> Ecto.Changeset.change(
        status: :blocked,
        lease_ref: nil,
        lease_owner: nil,
        lease_expires_at: nil,
        last_error_code: "work_execution_blocked",
        last_error_detail:
          ~S|coop_worker_capacity_unavailable: {:coop_worker_capacity_unavailable, "8faf8d81"}|
      )
      |> Repo.update!()

    assert {:ok, [%{stop_code: "coop_worker_capacity_unavailable"} = row]} =
             FailureProjection.list(%{})

    assert {:ok, _dismissal} =
             Ryker.ControlPlane.Actions.callbacks().leave_failure.(
               "work",
               row.ref,
               FailureDismissals.key(row),
               nil
             )

    assert FailureProjection.list(%{}) == {:ok, []}

    turn
    |> Ecto.Changeset.change(
      last_error_detail:
        ~S|work_retry_exhausted: {:work_retry_exhausted, {:coop_unavailable, "private host"}}|
    )
    |> Repo.update!()

    assert {:ok, %{stop_code: "work_retry_exhausted:coop_unavailable"}} =
             FailureProjection.fetch("work", row.ref)

    assert {:ok, [_new_failure]} = FailureProjection.list(%{})
  end

  # Twenty-one source failures and two stalled validations had the same
  # retry wrapper. Leaving one must not hide the other or a new obligation.
  test "only an unacknowledged stop asks for attention across operator and Slack views", %{
    turn: turn
  } do
    source = "work_retry_exhausted: {:work_retry_exhausted, :coop_worker_source_unavailable}"

    turn =
      turn
      |> Ecto.Changeset.change(
        status: :blocked,
        lease_ref: nil,
        lease_owner: nil,
        lease_expires_at: nil,
        last_error_code: "work_execution_blocked",
        last_error_detail: source
      )
      |> Repo.update!()

    assert {:ok, [row]} = FailureProjection.list(%{})
    assert row.stop_code == "work_retry_exhausted:coop_worker_source_unavailable"

    assert {:ok, _} =
             FailureDismissals.leave("work", row.ref, FailureDismissals.key(row), "operator")

    # Each refresh still fetched all 24 acknowledged turns and their prompts.
    handler = make_ref()
    :ok = :telemetry.attach(handler, [:ryker, :repo, :query], &__MODULE__.work_rows/4, self())

    try do
      assert FailureProjection.list(%{}) == {:ok, []}
      assert_received {:work_rows, n}
      assert n == 0
    after
      :telemetry.detach(handler)
    end

    assert {:ok, %{left_at: %DateTime{}}} = FailureProjection.fetch("work", row.ref)
    assert Activity.list(%{}).views["attention"] == 0
    # An acknowledged stop could crowd a new one off both short attention lists.
    overview = OverviewProjection.overview()
    assert overview.counts.blocked == 1
    assert {overview.needs_attention, slack_stops()} == {[], []}

    turn
    |> Ecto.Changeset.change(
      last_error_detail: "work_retry_exhausted: {:work_retry_exhausted, :attempts}"
    )
    |> Repo.update!()

    assert {:ok, [%{stop_code: "work_retry_exhausted:attempts"}]} = FailureProjection.list(%{})
    assert Activity.list(%{}).views["attention"] == 1
    assert [%{kind: :blocked_work}] = OverviewProjection.overview().needs_attention
    assert [{episode, _}] = slack_stops()
    assert episode.id == turn.episode_id

    assert {:ok, [changed]} = FailureProjection.list(%{})

    assert {:ok, _} =
             FailureDismissals.leave("work", row.ref, FailureDismissals.key(changed), "operator")

    assert FailureProjection.list(%{}) == {:ok, []}

    episode
    |> Ecto.Changeset.change(semantic_version: episode.semantic_version + 1)
    |> Repo.update!()

    assert {:ok, [%{left_at: nil}]} = FailureProjection.list(%{})
  end

  def work_rows(_, _, %{source: "episode_work_turns", result: {:ok, %{num_rows: n}}}, owner)
      when self() == owner, do: send(owner, {:work_rows, n})

  def work_rows(_, _, _, _), do: :ok

  defp slack_stops do
    [EpisodeFixtures.conversation_ref()] |> AppHome.Query.listed_blocked_turns(1) |> Repo.all()
  end

  # Twenty-two automated notices were counted as missing replies to people.
  # A person joining the request must bring it back to the first group.
  test "only requests made entirely of automated notices are grouped as such", %{turn: turn} do
    turn
    |> Ecto.Changeset.change(
      status: :blocked,
      lease_ref: nil,
      lease_owner: nil,
      lease_expires_at: nil,
      last_error_code: "work_execution_blocked",
      last_error_detail:
        "work_retry_exhausted: {:work_retry_exhausted, :coop_worker_source_unavailable}"
    )
    |> Repo.update!()

    refute page(%{}) =~ "Automated notices"

    bot =
      Answers.slack_message!(
        workspace: "T123",
        channel: "C456",
        text: "Run finished",
        actor_kind: :bot,
        actor: "B1",
        slack_audience: :ambient,
        slack_bot_user_ref: "U1",
        ts: "1787832000.000100"
      )

    Answers.decide!(bot, "start_episode", turn.episode_id)

    html = page(%{})
    assert html =~ "Automated notices"
    refute html =~ "Affects people"

    detail =
      Pages.page(["failures", "work", turn.episode_id], %{}, %{projection: Projection.callbacks()})

    assert detail.status == 200
    refute detail.body =~ "The person who asked"
    assert detail.body =~ "automated notice"

    human =
      Answers.slack_message!(
        workspace: "T123",
        channel: "C456",
        text: "Please investigate",
        ts: "1787832001.000100",
        thread: "1787832000.000100"
      )

    Answers.decide!(human, "continue_episode", turn.episode_id)
    assert page(%{}) =~ "Affects people"
    refute page(%{}) =~ "Automated notices"
  end

  defp page(params) do
    page = Pages.page(["failures"], params, %{projection: Projection.callbacks()})
    assert page.status == 200
    page.body
  end

  defp work_turn! do
    episode_id = Ecto.UUID.generate()
    suffix = System.unique_integer([:positive])

    assert {:ok, transition} =
             Episodes.apply(
               EpisodeFixtures.admit_input(%{
                 episode_id: episode_id,
                 episode_key: "failure-listing:#{suffix}",
                 native_input_id: "source:failure-listing:#{suffix}",
                 payload: %{"text" => "Post the summary."},
                 turn_ref: "turn:failure-listing:#{suffix}"
               })
             )

    assert {:ok, _session} =
             WorkSessions.pin_episode(
               transition.episode.id,
               "test-policy",
               String.duplicate("f", 64)
             )

    # The claimant takes the oldest pending work; make it this episode.
    Episode
    |> Repo.get!(episode_id)
    |> Ecto.Changeset.change(updated_at: ~U[2000-01-01 00:00:00.000000Z])
    |> Repo.update!()

    assert {:ok, claim} = Custody.claim_next("work:failure-listing:#{suffix}", 60)
    assert claim.episode.id == episode_id
    claim.turn
  end

  # Structural: one model-requested Slack post that Slack kept refusing.
  defp blocked_reply!(turn, index, stopped_at) do
    action =
      Repo.insert!(%PlatformAction{
        id: Ecto.UUID.generate(),
        episode_id: turn.episode_id,
        turn_id: turn.id,
        action_ref: "platform-action:failure-listing:#{turn.id}:#{index}",
        host_slot: "failure-listing-#{index}",
        tool: :post_slack_message,
        kind: :message,
        transport: "slack",
        conversation_ref: "slack:TLISTING:CLISTING",
        thread_ref: "1787832000.000100",
        document: %{"message" => "Summary #{index}"},
        intent_fingerprint: String.duplicate("e", 64),
        status: :blocked,
        attempt_count: 3,
        last_error_code: "slack_api_error",
        last_error_detail: ~s|{:slack_api_error, "not_in_channel"}|,
        inserted_at: stopped_at,
        updated_at: stopped_at
      })

    action.action_ref
  end
end
