defmodule Ryker.Delivery.PresentationTest do
  # Correction audits hold the installation-wide review lock until the sandbox
  # transaction ends; parallel owners exceeded its one-second lock budget.
  use Ryker.DataCase, async: false
  import Ecto.Query
  alias Ryker.Delivery.{PlatformActionCustody, Presentation}
  alias Ryker.Episodes
  alias Ryker.Episodes.Episode
  alias Ryker.Fixtures.Episodes, as: EpisodeFixtures
  alias Ryker.Fixtures.WorkSessions
  alias Ryker.Records
  alias Ryker.Records.Record
  alias Ryker.Repo
  alias Ryker.Slack.ReplyRecords
  alias Ryker.Work.Custody
  alias Ryker.Work.{Final, Turn}

  @policy_digest String.duplicate("a", 64)

  test "a visible result is renderable only at its exact supported destination" do
    final = final!(:reply)

    assert Presentation.validate(episode("slack"), turn(), final) == :ok
    assert Presentation.validate(episode("github"), turn(), final) == :ok
    assert Presentation.validate(episode("control_plane"), turn(), final) == :ok

    assert Presentation.validate(episode("webhook"), turn(), final) ==
             {:error, {:invalid_delivery_presentation, {:unsupported_transport, "webhook"}}}
  end

  test "required correction audits are presentable without extra cards on Slack and GitHub" do
    # These are actual saved/frozen correction results. The origin transport is
    # a host adapter to run the same retained document through both renderers.
    correction = Ryker.Fixtures.Corrections.correction!()

    assert {:ok, saved} =
             Ryker.StateTools.FixedTools.call("remember_correction", correction.arguments,
               binding: correction.binding,
               answer_authorizer: fn _ -> true end
             )

    later = Ryker.Fixtures.Corrections.later!(correction)
    [guidance] = later.turn.submission["context"]["operator_context"]["guidance"]
    [requirement] = guidance["requirements"]

    assert {:ok, evidence} =
             Records.create(later.state_token, "baseline", "evidence", %{
               "claim_id" => "baseline",
               "source_name" => "deployment history",
               "source_type" => "emisar",
               "observation" => "Retained history identifies the baseline.",
               "relation" => "supports"
             })

    assert {:ok, result} =
             Ryker.StateTools.FixedTools.call(
               "record_guidance_result",
               %{
                 "guidance_ref" => saved["behavior_ref"],
                 "revision" => 1,
                 "requirement_ref" => requirement["requirement_ref"],
                 "status" => "blocked",
                 "detail" => "The proposed revision is unavailable.",
                 "evidence_refs" => [evidence.ref]
               },
               binding: later
             )

    for transport <- ["slack", "github"] do
      Repo.update_all(
        from(origin in Episodes.Origin, where: origin.episode_id == ^later.episode.id),
        set: [transport: transport]
      )

      assert Presentation.validate(
               later.episode,
               later.turn,
               final!(:reply, [result["record_ref"], evidence.ref])
             ) == :ok
    end
  end

  test "a silent result has no platform presentation to validate" do
    assert Presentation.validate(episode("webhook"), turn(), final!(:none)) == :ok
  end

  test "presentation refuses missing durable records and malformed calls" do
    final = final!(:reply, ["record:missing"])

    assert Presentation.validate(episode("slack"), turn(), final) ==
             {:error, :state_record_not_found}

    assert Presentation.validate(%{}, turn(), final) ==
             {:error, {:invalid_delivery_presentation, :document}}
  end

  # A reply cites the reaction it added, as the Work prompt asks, and the
  # validator accepts that ref. Presentation read it as a missing durable
  # record, and the Work executor crashed on the answer: one Slack reply sat
  # for two hours while its turn failed 23 times (2026-09-26).
  test "a reply that cites the reaction it added is presentable, with no card for the reaction" do
    claim = claim!("cited-reaction", "slack")

    assert {:ok, %{action: action}} =
             PlatformActionCustody.enqueue_in_turn(claim, %{
               conversation_ref: claim.episode.destination_conversation_ref,
               document: %{"action" => "add", "emoji_name" => "thumbsup"},
               kind: :reaction,
               source_item_ref: "1787832000.000100",
               thread_ref: "1787832000.000100",
               tool: :set_slack_reaction,
               transport: "slack"
             })

    final = final!(:reply, [action.action_ref])
    assert Presentation.validate(claim.episode, claim.turn, final) == :ok
    assert ReplyRecords.fetch(claim.episode.id, [action.action_ref]) == {:ok, []}
  end

  test "referenced tool evidence with a stored source receipt can be delivered at every destination" do
    for transport <- ["slack", "github", "control_plane"] do
      claim = claim!("cited-observation-#{transport}", transport)
      assert Ryker.Knowledge.KnowledgeSnapshot.expose(claim, []) == :ok
      excerpt = "connection attempt exhausted its deadline"
      source = Ryker.Fixtures.Cases.read_log!(claim.turn, excerpt)

      payload = %{
        "claim_id" => "timeout",
        "source_type" => "emisar",
        "source_name" => "Worker log",
        "source_id" => source,
        "source_excerpt" => excerpt,
        "observation" => "The worker timed out."
      }

      state_token = Records.token(claim.turn)
      assert {:ok, evidence} = Records.create(state_token, "probe", "evidence", payload)
      digest = Ryker.Crypto.sha256_hex(excerpt)
      assert evidence.payload["source_excerpt_digest"] == digest
      assert evidence.directly_observed

      assert Records.create(
               state_token,
               "forged",
               "evidence",
               Map.put(payload, "source_excerpt_digest", digest)
             ) == {:error, {:invalid_state_record, :fields}}

      assert Presentation.validate(claim.episode, claim.turn, final!(:reply, [evidence.ref])) ==
               :ok

      [document] = ReplyRecords.documents(transport, claim.episode.id, [evidence])
      assert document["payload"]["observation"] == payload["observation"]
      refute Map.has_key?(document["payload"], "source_excerpt_digest")
      refute Jason.encode!(document) =~ excerpt
      refute Jason.encode!(document) =~ digest
      assert {:ok, card} = Ryker.Delivery.ChatCard.project(evidence)
      assert card.summary == payload["observation"]
      refute inspect(card) =~ digest
      outcome = Records.Outcomes.verification(claim.turn, [evidence], "complete")
      assert [historical] = outcome["records"]
      assert historical["payload"] == document["payload"]

      resolve = fn candidate ->
        Repo.transaction(fn ->
          Records.DerivedContext.resolve(
            [Records.DerivedContext.record(candidate)],
            claim.episode,
            claim.session.repository_ref,
            claim.session
          )
        end)
      end

      assert {:ok, {:ok, _}} = resolve.(historical)
      tampered = put_in(historical, ["payload", "observation"], "An unsupported claim.")
      assert {:ok, {:error, _}} = resolve.(tampered)
      assert {:ok, {:error, _}} = resolve.(Map.put(historical, "payload", evidence.payload))

      # An already materialized reply can contain the former stored-row projection.
      frozen = Map.put(Record.document(evidence), "payload", evidence.payload)

      for renderer <- [Ryker.Slack.Renderer, Ryker.GitHub.Renderer] do
        assert {:ok, rendered} =
                 renderer.render(%{"message" => "Checked.", "records" => [frozen]})

        refute Jason.encode!(rendered) =~ digest
        invalid = put_in(frozen, ["payload", "unexpected"], true)
        assert {:error, _} = renderer.render(%{"message" => "Checked.", "records" => [invalid]})
      end
    end
  end

  test "audit retention does not spend Slack interactive-card capacity or force a retry" do
    claim = claim!("slack-block-limit", "slack")

    refs =
      Enum.map(1..51, fn index ->
        assert {:ok, record} =
                 Records.create(
                   Records.token(claim.turn),
                   "progress-#{index}",
                   "progress",
                   %{
                     "next_due_at" => nil,
                     "phase" => "checking-#{index}",
                     "summary" => "Completed bounded check #{index}."
                   }
                 )

        record.ref
      end)

    # One blocked answer walked the entire configuration 32 times under
    # the owner lock. A new check must still see a rotated credential.
    final = final!(:reply, refs)
    trace = :trace.session_create(:presentation_cost, self(), [])
    mfa = {Ryker.Config, :get_all_env, 0}

    try do
      assert :trace.process(trace, self(), true, [:call]) == 1
      assert :trace.function(trace, mfa, true, [:call_time]) == 1
      assert Presentation.validate(claim.episode, claim.turn, final) == :ok
      assert {:call_time, calls} = :trace.info(trace, mfa, :call_time)
      assert {_, 1, _, _} = List.keyfind(calls, self(), 0)
    after
      :trace.session_destroy(trace)
    end

    Ryker.Config.put_override(:presentation_test_token, "Completed bounded check 51.")

    assert {:error, {:invalid_delivery_presentation, _}} =
             Presentation.validate(claim.episode, claim.turn, final)

    assert length(Records.retained_records(claim.episode.id)) == 51
  end

  test "Conversation Lab refuses a cited record its native card cannot safely project" do
    claim = claim!("control-plane-card", "control_plane")

    assert {:ok, record} =
             Records.create(Records.token(claim.turn), "lab-card", "memory_offer", %{
               "expires_in" => "90d",
               "kind" => "alias",
               "repository" => nil,
               "scope" => "conversation",
               "subject" => "service",
               "value" => "The API is the primary service.",
               "visibility" => "conversation"
             })

    Repo.update_all(
      from(record_row in Record, where: record_row.id == ^record.id),
      set: [payload: %{"unexpected" => "unsafe"}]
    )

    assert Presentation.validate(
             claim.episode,
             claim.turn,
             final!(:reply, [record.ref])
           ) ==
             {:error, {:invalid_delivery_presentation, {:invalid_control_plane_card, record.ref}}}
  end

  # Found live 2026-10-09: a Chat question answered by typing has no card (the
  # reply asks it, Andrew 2026-10-04), and this check read that as a card it
  # could not render. Asking was refused, waiting without the question was
  # refused, and completing over the open question was refused: a recall
  # question in Chat stopped after three answers, on every model attempt.
  test "Chat accepts a question answered by typing, which has no card" do
    claim = claim!("control-plane-question", "control_plane")

    assert {:ok, question} =
             Records.create(Records.token(claim.turn), "lab-question", "input_request", %{
               "choices" => [],
               "question" =>
                 "Where is the staging Nomad deployment configuration or runbook that names the cluster?"
             })

    assert Presentation.validate(claim.episode, claim.turn, final!(:reply, [question.ref])) == :ok
  end

  defp episode("slack") do
    %Episode{
      active_input_refs: [],
      destination_conversation_ref: "slack:TAC2C82AA8963:C456",
      destination_thread_ref: "1787832000.000100",
      destination_transport: "slack",
      execution_mode: :live,
      id: Ecto.UUID.generate()
    }
  end

  defp episode("github") do
    %Episode{
      active_input_refs: [],
      destination_conversation_ref: "github:main:repository:123",
      destination_thread_ref: "issue:42",
      destination_transport: "github",
      execution_mode: :live,
      id: Ecto.UUID.generate()
    }
  end

  defp episode(transport) do
    %Episode{
      active_input_refs: [],
      destination_conversation_ref: "#{transport}:destination",
      destination_thread_ref: nil,
      destination_transport: transport,
      execution_mode: :live,
      id: Ecto.UUID.generate()
    }
  end

  # A turn with no input of its own answers at the episode's home.
  defp turn, do: %Turn{id: Ecto.UUID.generate(), selected_input_refs: []}

  defp final!(:reply) do
    final!(:reply, [])
  end

  defp final!(:none) do
    {:ok, final} =
      Final.parse(%{
        "decision_reason" => "This duplicate source event needs no visible response.",
        "delivery" => "none",
        "message" => nil,
        "outcome" => %{
          "artifact_refs" => [],
          "record_refs" => [],
          "state" => "complete"
        }
      })

    final
  end

  defp final!(:reply, record_refs) do
    {:ok, final} =
      Final.parse(%{
        "decision_reason" => nil,
        "delivery" => "reply",
        "message" => "The requested review is complete.",
        "outcome" => %{
          "artifact_refs" => [],
          "record_refs" => record_refs,
          "state" => "complete"
        }
      })

    final
  end

  defp claim!(suffix, transport) do
    command =
      EpisodeFixtures.admit_input(%{
        destination: %{
          conversation_ref: "#{transport}:conversation:#{suffix}",
          thread_ref: "#{transport}:thread:#{suffix}",
          transport: transport
        },
        episode_id: Ecto.UUID.generate(),
        episode_key: "presentation:#{suffix}",
        native_input_id: "source:#{suffix}",
        payload: %{"text" => "Please help."},
        turn_ref: "turn:#{suffix}"
      })

    assert {:ok, transition} = Episodes.apply(command)

    assert {:ok, _session} =
             WorkSessions.pin_episode(transition.episode.id, "test", @policy_digest)

    assert {:ok, claim} = Custody.claim_next("worker:#{suffix}", 60)
    claim
  end
end
