defmodule Ryker.Work.ValidatorTest do
  use ExUnit.Case, async: true
  alias Ryker.Work.{Final, Validator}

  @now ~U[2026-08-28 12:00:00.000000Z]

  # Triage owns one GitHub result. Citing an ordinary evidence record must
  # not add another acknowledgement, while offers still need their controls.
  test "a saved issue result keeps evidence without repeating its acknowledgement" do
    recorded =
      File.read!("testdata/github/issue-triage-duplicate-acknowledgement.json") |> Jason.decode!()

    candidate =
      put_in(recorded["candidate"]["outcome"]["record_refs"], ["record:evidence:1"])["candidate"]
      |> Jason.encode!()

    for {kind, delivery} <- [
          {"evidence", :none},
          {"finding", :none},
          {"guidance_offer", :reply},
          {"task_offer", :reply}
        ] do
      context =
        context(records: %{"record:evidence:1" => record(kind)})
        |> Map.put("saved_issue_reply", true)

      assert {:accept, accepted} = Validator.validate(candidate, context, @now)
      assert accepted.result.delivery == delivery
    end
  end

  test "a complete reply accepts only existing records and artifacts without policing its prose" do
    candidate =
      candidate(
        %{
          "artifact_refs" => ["artifact:memory-chart:1"],
          "record_refs" => ["record:source:1"],
          "state" => "complete"
        },
        "I cannot yet explain the cause, but the requested file is attached."
      )

    context =
      context(%{
        artifacts: ["artifact:memory-chart:1"],
        records: %{"record:source:1" => record("source_citation")}
      })

    assert {:accept, accepted} = Validator.validate(candidate, context, @now)
    assert accepted.final.state == :complete
    assert accepted.result.continuation == %{"kind" => "complete"}
    assert accepted.result.delivery == :reply
    assert accepted.result.delivery_document == Final.delivery_document(accepted.final)
  end

  test "an answer that names its episode delivers only its message" do
    # Once answers could name their episode, the title rode into every
    # delivery document. Delivery accepts exactly the message fields, so each
    # accepted reply blocked as invalid_delivery_message and its episode stayed
    # "working": the chat showed Working under the question and Needs
    # attention on the answer that never arrived.
    candidate =
      Jason.encode!(%{
        "decision_reason" => nil,
        "delivery" => "reply",
        "message" => "Howdy! What can I help you with?",
        "outcome" => empty_outcome(),
        "title" => "Greeting"
      })

    assert {:accept, accepted} = Validator.validate(candidate, context(), @now)
    assert accepted.final.title == "Greeting"

    assert accepted.result.delivery_document |> Map.keys() |> Enum.sort() ==
             ~w(decision_reason delivery message outcome)
  end

  test "Slack typed entities are repaired in the same turn unless host authority permits them" do
    message = "Could [@Bruno](slack-user:U123) review this?"
    candidate = candidate(empty_outcome(), message)

    assert {:reject, violations} = Validator.validate(candidate, context(), @now)
    assert Enum.any?(violations, &String.contains?(&1, "non-Slack reply"))

    slack_mentions = %{
      "broadcasts" => [],
      "channels" => ["slack:T123:C456"],
      "user_groups" => [],
      "users" => ["slack-user:U123"],
      "workspace_ref" => "T123"
    }

    assert {:accept, _accepted} =
             Validator.validate(candidate, context(slack_mentions: slack_mentions), @now)

    denied = candidate(empty_outcome(), "Notify [@channel](slack-broadcast:channel).")

    assert {:reject, denied_violations} =
             Validator.validate(denied, context(slack_mentions: slack_mentions), @now)

    assert Enum.any?(denied_violations, &String.contains?(&1, "not authorized"))
  end

  test "shadow accepts read-only evidence but rejects every visible or effectful result" do
    records = %{
      "record:evidence:1" => record("evidence"),
      "record:offer:1" => record("task_offer")
    }

    assert {:reject, violations} =
             Validator.validate(
               candidate(
                 %{
                   "artifact_refs" => [],
                   "record_refs" => ["record:evidence:1", "record:offer:1"],
                   "state" => "complete"
                 },
                 "I would investigate this alert."
               ),
               context(execution_mode: "shadow", records: records),
               @now
             )

    assert Enum.any?(violations, &String.contains?(&1, "observe-only shadow"))
    assert Enum.any?(violations, &String.contains?(&1, "record:offer:1"))

    shadow_result =
      Jason.encode!(%{
        "decision_reason" => "Would record the current probe as supporting evidence.",
        "delivery" => "none",
        "message" => nil,
        "outcome" => %{
          "artifact_refs" => [],
          "record_refs" => ["record:evidence:1"],
          "state" => "complete"
        }
      })

    assert {:accept, accepted} =
             Validator.validate(
               shadow_result,
               context(execution_mode: "shadow", records: records),
               @now
             )

    assert accepted.result.delivery == :none
  end

  test "engineering completion requires clean committed changes from this workspace" do
    final = candidate(empty_outcome(), "The requested implementation is complete.")

    assert {:reject, dirty_violations} =
             Validator.validate(
               final,
               context(workspace: workspace_changes(staged: 1, committed: 0)),
               @now
             )

    assert Enum.any?(dirty_violations, &String.contains?(&1, "uncommitted"))

    assert {:reject, unchanged_violations} =
             Validator.validate(
               final,
               context(workspace: workspace_changes(committed: 0)),
               @now
             )

    assert Enum.any?(unchanged_violations, &String.contains?(&1, "no committed task changes"))

    # Engineering work cannot claim the tree it inherited from the selected source
    # as its own completed change, whether that source is a branch, a pull request
    # or one exact commit.
    assert {:reject, inherited_tree_violations} =
             Validator.validate(
               final,
               context(
                 workspace:
                   workspace_changes(
                     committed: 1,
                     fork_tree: "tree-source",
                     admitted_source_tree: "tree-source"
                   )
               ),
               @now
             )

    assert Enum.any?(
             inherited_tree_violations,
             &String.contains?(&1, "beyond the admitted source")
           )

    # Review-only work that starts from the same source may finish unchanged only
    # when it committed nothing at all; that is the committed_count rule above.
    assert {:accept, _reviewed} =
             Validator.validate(
               final,
               context(
                 workspace:
                   workspace_changes(
                     committed: 2,
                     fork_tree: "tree-current",
                     admitted_source_tree: "tree-source"
                   )
               ),
               @now
             )

    assert {:accept, _accepted} =
             Validator.validate(
               final,
               context(workspace: workspace_changes(committed: 1)),
               @now
             )
  end

  # A no-commit verification passed 31 tests, but two completion rejections
  # made it ask the person to resolve a conflict the host had invented.
  test "verification completes on its evidence without committing a source change" do
    fixture = Jason.decode!(File.read!("test/ryker/work/fixtures/verification_only_task.json"))

    final =
      fixture["candidate"]
      |> Map.update!("message", &(String.split(&1, "\n\nAutomatic completion") |> hd()))
      |> put_in(["outcome", "state"], "complete")
      |> Jason.encode!()

    workspace =
      workspace_changes(
        committed: 0,
        fork_tree: "tree-source",
        admitted_source_tree: "tree-source"
      )
      |> Map.put("purpose", "verification")
      |> Map.put("admitted_source_commit", "fork")

    assert {:accept, accepted} = Validator.validate(final, context(workspace: workspace), @now)
    assert accepted.final.state == :complete
  end

  test "local verification compares submitted edits and requires a matching worker digest" do
    workspace = Map.put(workspace_changes(staged: 1, untracked: 1), "purpose", "verification")
    final = candidate(empty_outcome(), "Checked.")

    matching = Map.put(workspace, "submitted_input_unchanged", true)
    assert {:accept, _} = Validator.validate(final, context(workspace: matching), @now)

    changed = Map.put(workspace, "submitted_input_unchanged", false)
    assert {:reject, reasons} = Validator.validate(final, context(workspace: changed), @now)
    assert Enum.any?(reasons, &String.contains?(&1, "submitted working copy"))
  end

  test "verification cannot complete with changed source or new commits" do
    for changes <- [workspace_changes(committed: 1), workspace_changes(staged: 1)] do
      workspace = Map.put(changes, "purpose", "verification")

      assert {:reject, violations} =
               Validator.validate(
                 candidate(empty_outcome(), "Checked."),
                 context(workspace: workspace),
                 @now
               )

      assert Enum.any?(violations, &String.contains?(&1, "verification"))
    end
  end

  test "verification of a selected branch preserves its inherited commits without adding one" do
    workspace =
      workspace_changes(
        committed: 1,
        fork_tree: "tree-source",
        admitted_source_tree: "tree-source"
      )
      |> Map.put("purpose", "verification")
      |> Map.put("admitted_source_commit", "fork")

    final = candidate(empty_outcome(), "The selected branch passed its checks.")
    assert {:accept, _accepted} = Validator.validate(final, context(workspace: workspace), @now)

    assert {:reject, _violations} =
             Validator.validate(
               final,
               context(workspace: Map.put(workspace, "fork_head", "new-commit")),
               @now
             )
  end

  test "generated artifacts are refused when the bound platform cannot deliver bytes" do
    candidate =
      candidate(
        %{
          "artifact_refs" => ["artifact:chart:1"],
          "record_refs" => [],
          "state" => "complete"
        },
        "The chart is attached."
      )

    assert {:reject, [violation]} =
             Validator.validate(
               candidate,
               context(artifacts: ["artifact:chart:1"], artifact_delivery_supported: false),
               @now
             )

    assert violation =~ "bound destination"
    assert violation =~ "artifact_refs"
  end

  test "a claimed image deliverable is repaired before delivery when no artifact exists" do
    # The release matrix caught a false PNG attachment claim, and the focused
    # requalification repeated it twice in three runs after prompt guidance.
    for message <- [
          "Created synthetic-request-rate.png with all seven supplied values.",
          "synthetic-request-rate.png — the requested synthetic chart."
        ] do
      assert {:reject, [violation]} =
               Validator.validate(candidate(empty_outcome(), message), context(), @now)

      assert violation =~ "Do not claim or present a generated file"
      assert violation =~ "outcome.artifact_refs"
      assert violation =~ "runtime's writable output directory"
      refute violation =~ "instead of copying it into the repository or .coop-output"
    end
  end

  test "a generated output cannot be omitted after the host has assigned its artifact reference" do
    # One focused release-matrix run generated valid PNG bytes but finalized a
    # stale no-reference reply after Coop assigned the artifact at handoff.
    artifact_ref = "artifact_b39495d8382ba3aac88194e3"

    candidate =
      candidate(
        empty_outcome(),
        "The chart rendered, but the host did not return an artifact reference."
      )

    assert {:reject, [violation]} =
             Validator.validate(
               candidate,
               context(
                 artifacts: [artifact_ref],
                 artifact_metadata: [
                   %{"id" => artifact_ref, "name" => "generated-1.png"}
                 ]
               ),
               @now
             )

    assert violation =~ artifact_ref
    assert violation =~ "outcome.artifact_refs"
  end

  test "a generated filename is repaired to its exact host-issued artifact reference" do
    candidate =
      candidate(
        %{
          "artifact_refs" => ["handoff-summary.png"],
          "record_refs" => [],
          "state" => "complete"
        },
        "The handoff chart is attached."
      )

    assert {:reject, [violation]} =
             Validator.validate(
               candidate,
               context(
                 artifact_metadata: [
                   %{
                     "id" => "artifact_6a93368352971a8d9c7aebf6",
                     "name" => "handoff-summary.png"
                   }
                 ],
                 artifacts: ["artifact_6a93368352971a8d9c7aebf6"]
               ),
               @now
             )

    assert violation =~ "handoff-summary.png"
    assert violation =~ "artifact_6a93368352971a8d9c7aebf6"
    assert violation =~ "Replace outcome.artifact_refs"
  end

  test "one rejection returns every actionable reference and visibility violation" do
    document = %{
      "decision_reason" => "No visible response is needed.",
      "delivery" => "none",
      "message" => nil,
      "outcome" => %{
        "artifact_refs" => ["artifact:missing"],
        "record_refs" => ["record:missing"],
        "state" => "complete"
      }
    }

    assert {:reject, violations} =
             Validator.validate(
               Jason.encode!(document),
               context(visible_reply_required: true),
               @now
             )

    assert length(violations) == 3
    assert Enum.any?(violations, &String.contains?(&1, "explicit human request"))
    assert Enum.any?(violations, &String.contains?(&1, "record:missing"))
    assert Enum.any?(violations, &String.contains?(&1, "artifact:missing"))
  end

  test "finalization waits for unresolved platform actions" do
    pending_ref = "platform-action:pending"

    assert {:reject, [violation]} =
             Validator.validate(
               candidate(
                 %{
                   "artifact_refs" => [],
                   "record_refs" => [pending_ref],
                   "state" => "complete"
                 },
                 "I am still acknowledging this."
               ),
               context(records: %{pending_ref => platform_action("reaction", "pending")}),
               @now
             )

    assert violation =~ "platform actions are unresolved"
    assert violation =~ pending_ref
  end

  test "a reaction-only final requires a delivered add covering the sole current human input" do
    delivered_ref = "platform-action:delivered"
    source_item_ref = "1787832000.000100"
    current_input = current_human_input("input:current", source_item_ref)

    reaction_only =
      Jason.encode!(%{
        "decision_reason" => "The delivered reaction fully acknowledges this social message.",
        "delivery" => "none",
        "message" => nil,
        "outcome" => %{
          "artifact_refs" => [],
          "record_refs" => [delivered_ref],
          "state" => "complete"
        }
      })

    assert {:accept, accepted} =
             Validator.validate(
               reaction_only,
               context(
                 records: %{
                   delivered_ref =>
                     platform_action("reaction", "delivered",
                       action: "add",
                       current_human_inputs: [current_input],
                       source_item_ref: source_item_ref
                     )
                 },
                 visible_reply_required: true
               ),
               @now
             )

    assert accepted.result.delivery == :none

    non_answers = [
      platform_action("reaction", "delivered",
        action: "remove",
        current_human_inputs: [current_input],
        source_item_ref: source_item_ref
      ),
      platform_action("reaction", "delivered",
        action: "add",
        current_human_inputs: [current_input],
        source_item_ref: "1787832000.000200"
      ),
      platform_action("reaction", "delivered",
        action: "add",
        current_human_inputs: [
          current_input,
          current_human_input("input:second", "1787832000.000200")
        ],
        source_item_ref: source_item_ref
      )
    ]

    Enum.each(non_answers, fn action ->
      assert {:reject, violations} =
               Validator.validate(
                 reaction_only,
                 context(
                   records: %{delivered_ref => action},
                   visible_reply_required: true
                 ),
                 @now
               )

      assert Enum.any?(violations, &String.contains?(&1, "explicit human request"))
    end)
  end

  test "a waiting result must reference exactly one matching durable wait" do
    wait = %{
      "deadline_at" => nil,
      "kind" => "wait",
      "wait_kind" => "input",
      "wait_ref" => "wait:operator:1"
    }

    candidate =
      candidate(
        %{
          "artifact_refs" => [],
          "record_refs" => ["record:question:1", "record:source:1"],
          "state" => "waiting_for_input"
        },
        "Which deployment should I inspect?"
      )

    context =
      context(
        records: %{
          "record:question:1" => record("operator_input", wait),
          "record:source:1" => record("source_citation")
        }
      )

    assert {:accept, accepted} = Validator.validate(candidate, context, @now)
    assert accepted.result.continuation == wait

    wrong_state =
      candidate(
        %{
          "artifact_refs" => [],
          "record_refs" => ["record:question:1"],
          "state" => "waiting_for_event"
        },
        "I will wait for the rollout."
      )

    assert {:reject, [violation]} = Validator.validate(wrong_state, context, @now)
    assert violation =~ "waiting_for_event"
    assert violation =~ "event wait"
  end

  # VA1 lost a verified rollout update after three candidates repeated the
  # same nonexistent evidence ref. Keep the exact malformed ref and the open wait.
  test "a rollout answer can drop an unknown optional ref and keep its verified follow-up" do
    document =
      "testdata/work/rollout-unknown-evidence-reference.json" |> File.read!() |> Jason.decode!()

    [wait_ref, first_goal, second_goal, third_goal, finding_ref, unknown_ref] =
      document["outcome"]["record_refs"]

    continuation = %{
      "deadline_at" => nil,
      "kind" => "wait",
      "wait_kind" => "event",
      "wait_ref" => wait_ref
    }

    context =
      context(
        records: %{
          wait_ref => record("event_wait", continuation),
          first_goal => record("goal_state"),
          second_goal => record("goal_state"),
          third_goal => record("goal_state"),
          finding_ref => record("finding")
        }
      )

    assert {:reject, [violation]} = Validator.validate(Jason.encode!(document), context, @now)
    assert violation =~ unknown_ref
    assert violation =~ "Remove it if optional"
    assert violation =~ "Keep valid refs and open waits"

    repaired = update_in(document["outcome"]["record_refs"], &List.delete(&1, unknown_ref))
    assert {:accept, accepted} = Validator.validate(Jason.encode!(repaired), context, @now)
    assert accepted.result.continuation == continuation
    assert accepted.result.delivery_document["message"] == document["message"]

    # Three rejected answers left rollout verification undelivered. A source
    # citation cannot stand in for a missing goal or the episode's open wait.
    for ref <- [first_goal, wait_ref] do
      broken =
        update_in(
          repaired["outcome"]["record_refs"],
          &List.replace_at(&1, Enum.find_index(&1, fn item -> item == ref end), ref <> "0")
        )

      assert {:reject, errors} = Validator.validate(Jason.encode!(broken), context, @now)
      message = Enum.find(errors, &String.contains?(&1, "unknown ref"))
      assert message =~ "get_work_state"
      assert message =~ ~r/\b#{Regex.escape(ref)}\b/
      refute message =~ "cite_source"
    end

    without_wait = update_in(repaired["outcome"]["record_refs"], &List.delete(&1, wait_ref))
    assert {:reject, [_ | _]} = Validator.validate(Jason.encode!(without_wait), context, @now)
  end

  # Two rollout reports exhausted all three corrections on copied receipt
  # IDs. Name each bad ref and the usable alternatives on the same correction.
  test "a correction groups missing receipts and preserves the one open wait" do
    document =
      "testdata/work/rollout-unknown-evidence-reference.json" |> File.read!() |> Jason.decode!()

    [wait, first, second, third, finding, bad_evidence] = document["outcome"]["record_refs"]

    continuation = %{
      "deadline_at" => nil,
      "kind" => "wait",
      "wait_kind" => "event",
      "wait_ref" => wait
    }

    records = %{
      wait => record("event_wait", continuation),
      first => record("goal_state"),
      second => record("goal_state"),
      third => record("goal_state"),
      finding => record("finding")
    }

    validation = context(records: records)
    # Two malformed goal IDs and one missing wait ID in a single draft.
    invalid = [wait <> "0", first <> "0", second <> "0", third, finding, bad_evidence]
    bad = put_in(document["outcome"]["record_refs"], invalid)
    assert {:reject, errors} = Validator.validate(Jason.encode!(bad), validation, @now)
    assert [repair] = Enum.filter(errors, &String.contains?(&1, "unknown ref"))
    for ref <- invalid -- [third, finding], do: assert(repair =~ ref)
    assert repair =~ "get_work_state"
    assert repair =~ ~r/\b#{Regex.escape(first)}\b/
    assert repair =~ ~r/\b#{Regex.escape(second)}\b/
    assert repair =~ ~r/\b#{Regex.escape(wait)}\b/
    refute repair =~ third

    corrected = put_in(document["outcome"]["record_refs"], [wait, first, second, third, finding])

    assert {:accept, %{result: result}} =
             Validator.validate(Jason.encode!(corrected), validation, @now)

    assert result.continuation == continuation
  end

  test "an Emisar approval record is the exact event wait for a pending approval" do
    continuation = %{
      "deadline_at" => "2099-08-29T12:00:00.000000Z",
      "kind" => "wait",
      "wait_kind" => "event",
      "wait_ref" => "record:emisar:approval:1"
    }

    candidate =
      candidate(
        %{
          "artifact_refs" => [],
          "record_refs" => ["record:emisar:approval:1"],
          "state" => "waiting_for_event"
        },
        "Approval is required in Emisar. GitHub and Slack cannot approve this action."
      )

    context =
      context(
        records: %{
          "record:emisar:approval:1" => record("emisar_approval", continuation)
        }
      )

    assert {:accept, accepted} = Validator.validate(candidate, context, @now)
    assert accepted.result.continuation == continuation
    assert accepted.final.record_refs == ["record:emisar:approval:1"]
  end

  test "an autonomous correction report can retain its timer without an impossible final" do
    # Corrected rollout reviews still need their timer for a later recheck; the
    # timer's quiet policy must not forbid the required substantive report.
    continuation = %{
      "deadline_at" => "2099-08-29T12:00:00.000000Z",
      "kind" => "wait",
      "wait_kind" => "event",
      "wait_ref" => "record:wait:timer"
    }

    requirement = %{
      "description" => "Report both revisions and changes.",
      "guidance_ref" => "behavior:guidance",
      "requirement_ref" => "requirement:output",
      "revision" => 1,
      "result" => %{
        "guidance_ref" => "behavior:guidance",
        "requirement_ref" => "requirement:output",
        "revision" => 1,
        "record_ref" => "record:result",
        "status" => "blocked",
        "detail" => "The proposed revision is unavailable.",
        "evidence_refs" => ["record:evidence"]
      }
    }

    records = %{
      "record:wait:timer" => record("event_wait", continuation) |> Map.put("wait_mode", "timer"),
      "record:result" => record("guidance_result"),
      "record:evidence" => record("evidence")
    }

    result =
      candidate(
        %{
          "artifact_refs" => [],
          "record_refs" => Map.keys(records),
          "state" => "waiting_for_event"
        },
        "The baseline is established, but the proposed revision is unavailable; I will check again after the wait."
      )

    assert {:accept, _} =
             Validator.validate(
               result,
               context(
                 records: records,
                 guidance_requirements: [requirement],
                 visible_reply_required: false
               ),
               @now
             )
  end

  # Four changed deployments produced real health reports on 2026-10-28;
  # all four were suppressed solely because a later health-check timer existed.
  test "a measured deployment update can be delivered while its follow-up timer stays armed" do
    fixture =
      Path.join(__DIR__, "fixtures/autonomous_deployment_timer_reply.json")
      |> File.read!()
      |> Jason.decode!()

    continuation = fixture["wait"]["continuation"]
    timer_ref = fixture["wait"]["record_ref"]

    records =
      Map.new(fixture["candidate"]["outcome"]["record_refs"], fn ref ->
        kind = if String.starts_with?(ref, "record:finding:"), do: "finding", else: "evidence"

        value =
          if ref == timer_ref,
            do: record("event_wait", continuation) |> Map.put("wait_mode", "timer"),
            else: record(kind)

        {ref, value}
      end)

    {:ok, now, 0} = DateTime.from_iso8601(fixture["now"])
    candidate = Jason.encode!(fixture["candidate"])

    # The 2026-12-04 rollout report reused a nonexistent evidence ID in all
    # three candidates. The repair must tell the model how to replace it while
    # keeping the valid wait that owns the follow-up.
    invalid_ref = "record:evidence:0e4dummy"

    invalid_candidate =
      update_in(fixture["candidate"], ["outcome", "record_refs"], &[invalid_ref | &1])
      |> Jason.encode!()

    assert {:reject, [correction]} =
             Validator.validate(
               invalid_candidate,
               context(records: records, visible_reply_required: false),
               now
             )

    assert correction =~ invalid_ref
    assert correction =~ "cite_source"
    assert correction =~ "returned record_ref"
    assert correction =~ "Keep valid refs"

    assert {:accept, accepted} =
             Validator.validate(
               candidate,
               context(records: records, visible_reply_required: false),
               now
             )

    assert accepted.result.delivery == :reply

    assert Map.delete(accepted.result.continuation, "deadline_at") ==
             Map.delete(continuation, "deadline_at")

    {:ok, expected_deadline, 0} = DateTime.from_iso8601(continuation["deadline_at"])

    {:ok, actual_deadline, 0} =
      DateTime.from_iso8601(accepted.result.continuation["deadline_at"])

    assert DateTime.compare(actual_deadline, expected_deadline) == :eq
    assert accepted.result.delivery_document["message"] == fixture["candidate"]["message"]

    # Reporting current health does not silently finish or discard the future check.
    finished = put_in(fixture["candidate"], ["outcome", "state"], "complete") |> Jason.encode!()

    assert {:reject, violations} =
             Validator.validate(
               finished,
               context(records: records, visible_reply_required: false),
               now
             )

    assert Enum.any?(
             violations,
             &String.contains?(&1, "complete cannot reference a pending durable wait")
           )
  end

  # Twice an undelivered post-check answer was replaced after a source refresh.
  # The replacement kept the observations and the next timer, then went quiet.
  test "a future check does not answer a person's request for the results already in hand" do
    wait_ref = "record:wait:follow-up"

    continuation = %{
      "kind" => "wait",
      "wait_kind" => "event",
      "wait_ref" => wait_ref,
      "deadline_at" => "2099-08-29T12:00:00.000000Z"
    }

    records = %{
      "record:evidence:health" => record("evidence"),
      "record:evidence:schedule" => record("evidence"),
      "record:finding:checked" => record("finding"),
      wait_ref => Map.put(record("event_wait", continuation), "wait_mode", "timer")
    }

    outcome = %{
      "state" => "waiting_for_event",
      "record_refs" => Map.keys(records),
      "artifact_refs" => []
    }

    silent =
      Jason.encode!(%{
        "decision_reason" =>
          "The same request already has fresh portal health and backup schedule results. The existing post-apply follow-up is still open.",
        "delivery" => "none",
        "message" => nil,
        "outcome" => outcome
      })

    human = context(records: records, visible_reply_required: true)
    assert {:reject, [correction]} = Validator.validate(silent, human, @now)
    assert correction =~ "results"

    reply = candidate(outcome, "All three backends are healthy. Backups run daily at 00:10 UTC.")
    assert {:accept, %{result: result}} = Validator.validate(reply, human, @now)
    assert result.delivery == :reply
    assert result.continuation == continuation

    automatic = context(records: records, visible_reply_required: false)
    assert {:accept, %{result: quiet}} = Validator.validate(silent, automatic, @now)
    assert quiet.delivery == :none
    assert quiet.continuation == continuation
  end

  test "timer replies and quiet waits both preserve the scheduled continuation" do
    continuation = %{
      "deadline_at" => "2099-08-29T12:00:00.000000Z",
      "kind" => "wait",
      "wait_kind" => "event",
      "wait_ref" => "record:wait:timer"
    }

    records = %{
      "record:wait:timer" =>
        record("event_wait", continuation)
        |> Map.put("wait_mode", "timer")
    }

    timer_reply =
      candidate(
        %{
          "artifact_refs" => [],
          "record_refs" => ["record:wait:timer"],
          "state" => "waiting_for_event"
        },
        "The 30-second durable wait is armed."
      )

    assert {:accept, accepted} =
             Validator.validate(
               timer_reply,
               context(records: records, visible_reply_required: false),
               @now
             )

    assert accepted.result.delivery == :reply
    assert accepted.result.continuation == continuation

    # A person who asks for something later is told when it will happen. "In 3 minutes, tell me
    # what time it is in Berlin" was answered on time, but its arming turn's "I'll tell you the
    # Berlin time here in three minutes." was refused, so nothing was said until then (Slack as
    # Andrew, 2026-10-10).
    confirmed =
      candidate(
        %{
          "artifact_refs" => [],
          "record_refs" => ["record:wait:timer"],
          "state" => "waiting_for_event"
        },
        "I'll tell you the Berlin time here in three minutes."
      )

    assert {:accept, confirmed} =
             Validator.validate(
               confirmed,
               context(records: records, visible_reply_required: true),
               @now
             )

    assert confirmed.result.delivery == :reply

    silent_wait =
      Jason.encode!(%{
        "decision_reason" => "The timer will resume this episode at its scheduled time.",
        "delivery" => "none",
        "message" => nil,
        "outcome" => %{
          "artifact_refs" => [],
          "record_refs" => ["record:wait:timer"],
          "state" => "waiting_for_event"
        }
      })

    assert {:accept, accepted} =
             Validator.validate(
               silent_wait,
               context(records: records, visible_reply_required: true),
               @now
             )

    assert accepted.result.delivery == :none
    assert accepted.result.continuation == continuation
  end

  test "invalid JSON and an elapsed event wait receive self-contained correction text" do
    assert {:reject, [invalid_json]} = Validator.validate("not json", context(), @now)
    assert invalid_json =~ "not valid JSON"
    assert invalid_json =~ "attached output schema"

    elapsed = %{
      "deadline_at" => "2026-08-28T11:59:59.000000Z",
      "kind" => "wait",
      "wait_kind" => "event",
      "wait_ref" => "wait:rollout:1"
    }

    candidate =
      candidate(
        %{
          "artifact_refs" => [],
          "record_refs" => ["record:wait:1"],
          "state" => "waiting_for_event"
        },
        "I will check after the event."
      )

    assert {:reject, [violation]} =
             Validator.validate(
               candidate,
               context(records: %{"record:wait:1" => record("event_wait", elapsed)}),
               @now
             )

    assert violation =~ "record:wait:1"
    assert violation =~ "deadline"
    assert violation =~ "new wait"
  end

  test "every malformed final receives the correction for the field that is wrong" do
    valid = Jason.decode!(candidate(empty_outcome(), "Done."))

    cases = [
      {"[]", "not a JSON object"},
      {Jason.encode!(Map.delete(valid, "outcome")), "top-level object"},
      {Jason.encode!(%{valid | "delivery" => "later"}), "delivery must"},
      {Jason.encode!(%{valid | "message" => " "}), "message must"},
      {Jason.encode!(%{valid | "decision_reason" => "hidden"}), "provide message"},
      {Jason.encode!(%{valid | "outcome" => nil}), "outcome must"},
      {Jason.encode!(put_in(valid, ["outcome", "state"], "unknown")), "outcome.state"},
      {Jason.encode!(put_in(valid, ["outcome", "state"], "blocked")), "required blocked"},
      {Jason.encode!(put_in(valid, ["outcome", "record_refs"], ["bad ref"])),
       "outcome.record_refs"},
      {Jason.encode!(put_in(valid, ["outcome", "artifact_refs"], ["bad ref"])),
       "outcome.artifact_refs"},
      {Jason.encode!(put_in(valid, ["outcome", "state"], "waiting_for_input")),
       "must reference the durable"}
    ]

    Enum.each(cases, fn {encoded, expected} ->
      assert {:reject, [violation]} = Validator.validate(encoded, context(), @now)
      assert violation =~ expected
    end)

    assert {:reject, [violation]} = Validator.validate(:not_json, context(), @now)
    assert violation =~ "not valid JSON"
  end

  test "validation context rejects malformed host records before judging the model" do
    candidate = candidate(empty_outcome(), "Done.")

    cases = [
      {nil, :type},
      {%{}, :fields},
      {Map.put(context(), "visible_reply_required", "yes"), :boolean},
      {Map.put(context(), "artifact_delivery_supported", "yes"), :boolean},
      {Map.put(context(), "artifact_refs", "artifact:1"), :artifact_refs},
      {Map.put(context(), "artifact_refs", ["artifact:1", "artifact:1"]), :artifact_refs},
      {Map.put(context(), "records", []), :records},
      {Map.put(context(), "records", %{"bad ref" => record("source")}), :record},
      {Map.put(context(), "records", %{"record:1" => %{"kind" => "source"}}), :record},
      {Map.put(context(), "records", %{"record:1" => record("source", "wait")}), :continuation},
      {Map.put(context(), "records", %{
         "record:1" => record("source", %{"kind" => "unknown"})
       }), :continuation}
    ]

    Enum.each(cases, fn {invalid_context, field} ->
      assert Validator.validate(candidate, invalid_context, @now) ==
               {:error, {:invalid_work_validation_context, field}}
    end)

    assert Validator.validate(candidate, context(), :not_a_datetime) ==
             {:error, {:invalid_work_validation_context, :now}}
  end

  test "a human question can retain one exact event-only watch without making it the active wait" do
    # The missing-project incident needed a human answer and continued custody of
    # the same Terraform run. Requiring a single record made those incompatible.
    input = %{
      "deadline_at" => nil,
      "kind" => "wait",
      "wait_kind" => "input",
      "wait_ref" => "record:question"
    }

    event = %{
      "deadline_at" => nil,
      "kind" => "wait",
      "wait_kind" => "event",
      "wait_ref" => "record:watch"
    }

    records = %{
      "record:question" => record("input_request", input),
      "record:watch" => record("event_wait", event)
    }

    outcome =
      empty_outcome(%{
        "record_refs" => ["record:watch", "record:question"],
        "state" => "waiting_for_input"
      })

    assert {:accept, accepted} =
             Validator.validate(
               candidate(outcome, "Which project hosts this application?"),
               context(records: records),
               @now
             )

    assert accepted.result.continuation == input

    timed =
      put_in(
        records,
        ["record:watch", "continuation", "deadline_at"],
        "2099-08-28T12:30:00.000000Z"
      )

    assert {:reject, _} =
             Validator.validate(
               candidate(outcome, "Which project?"),
               context(records: timed),
               @now
             )
  end

  # Episode 0b0c3590 in production, 2026-09-13: a question plus TWO open
  # event-only watches. Every possible answer was invalid — referencing all
  # three failed "exactly one durable input wait", and dropping the extras
  # failed "open durable waits cannot be abandoned". The turn burned its three
  # attempts and blocked with output_contract_failed, on the very answer an
  # operator had just typed. A correction the model cannot satisfy is our bug.
  test "a question keeps continuation alongside more than one event-only watch" do
    input = %{
      "deadline_at" => nil,
      "kind" => "wait",
      "wait_kind" => "input",
      "wait_ref" => "record:question"
    }

    watch = fn ref ->
      %{"deadline_at" => nil, "kind" => "wait", "wait_kind" => "event", "wait_ref" => ref}
    end

    records = %{
      "record:question" => record("input_request", input),
      "record:watch-one" => record("event_wait", watch.("record:watch-one")),
      "record:watch-two" => record("event_wait", watch.("record:watch-two"))
    }

    outcome =
      empty_outcome(%{
        "record_refs" => ["record:watch-one", "record:question", "record:watch-two"],
        "state" => "waiting_for_input"
      })

    assert {:accept, accepted} =
             Validator.validate(
               candidate(outcome, "Which project hosts this application?"),
               context(records: records),
               @now
             )

    # The question owns continuation; the watches stay armed and are not it.
    assert accepted.result.continuation == input

    # A timed wait is still not an event-only watch, so it cannot ride along.
    timed =
      put_in(records, ["record:watch-two", "continuation", "deadline_at"], "2099-08-28T12:30:00Z")

    assert {:reject, _} =
             Validator.validate(
               candidate(outcome, "Which project?"),
               context(records: timed),
               @now
             )
  end

  # 2026-10-08, two production turns: a task ran two Emisar actions that each
  # needed approval, so two approval waits were open, with a watch on the
  # Terraform run beside them. No answer was valid: referencing all three
  # failed "exactly one durable event wait", and leaving one out failed "open
  # durable waits cannot be abandoned". Both turns spent their three attempts
  # and blocked. The approval that expires first owns the wait; the others
  # ride along, and whichever settles first resumes the task.
  test "a task waits on several pending approvals at once, with a source watch beside them" do
    approval = fn ref, deadline ->
      record("emisar_approval", %{
        "deadline_at" => deadline,
        "kind" => "wait",
        "wait_kind" => "event",
        "wait_ref" => ref
      })
    end

    watch = %{
      "deadline_at" => nil,
      "kind" => "wait",
      "wait_kind" => "event",
      "wait_ref" => "record:watch"
    }

    records = %{
      "record:approval-later" =>
        approval.("record:approval-later", "2099-08-29T12:00:00.000000Z"),
      "record:approval-sooner" =>
        approval.("record:approval-sooner", "2099-08-28T12:00:00.000000Z"),
      "record:watch" => record("event_wait", watch)
    }

    outcome =
      empty_outcome(%{
        "record_refs" => ["record:approval-later", "record:watch", "record:approval-sooner"],
        "state" => "waiting_for_event"
      })

    message = "Both actions wait for approval in Emisar."

    assert {:accept, accepted} =
             Validator.validate(candidate(outcome, message), context(records: records), @now)

    assert accepted.result.continuation == records["record:approval-sooner"]["continuation"]

    # A watch with a deadline beside them owns the wait instead: it times out
    # only while it does, and the approvals are watched on their own.
    timed =
      put_in(
        records,
        ["record:watch", "continuation", "deadline_at"],
        "2099-08-28T12:30:00.000000Z"
      )

    assert {:accept, accepted} =
             Validator.validate(candidate(outcome, message), context(records: timed), @now)

    assert accepted.result.continuation == timed["record:watch"]["continuation"]
  end

  # The same family: a task that asks a question while an Emisar approval is
  # pending had no valid answer either, and the model has no tool to end a
  # wait. The question owns the wait; the approval rides beside it, and its
  # outcome waits for the answer (`Ryker.Emisar.Approvals`).
  test "a question can be asked while an approval is pending" do
    question = %{
      "deadline_at" => nil,
      "kind" => "wait",
      "wait_kind" => "input",
      "wait_ref" => "record:question"
    }

    records = %{
      "record:question" => record("input_request", question),
      "record:approval" =>
        record("emisar_approval", %{
          "deadline_at" => "2099-08-29T12:00:00.000000Z",
          "kind" => "wait",
          "wait_kind" => "event",
          "wait_ref" => "record:approval"
        })
    }

    outcome =
      empty_outcome(%{
        "record_refs" => ["record:approval", "record:question"],
        "state" => "waiting_for_input"
      })

    assert {:accept, accepted} =
             Validator.validate(
               candidate(outcome, "While the restart waits for approval: which region?"),
               context(records: records),
               @now
             )

    assert accepted.result.continuation == question
  end

  # And the last of it: an approval whose deadline passed before the answer
  # was ready could not be waited on ("elapsed deadline") or left behind
  # ("cannot be abandoned"). Emisar cancels the run of an expired approval
  # within minutes and the watcher reports that, so the wait drops the
  # deadline instead.
  test "an approval past its deadline is waited on until Emisar ends its run" do
    approval = %{
      "deadline_at" => "2026-08-28T11:59:00.000000Z",
      "kind" => "wait",
      "wait_kind" => "event",
      "wait_ref" => "record:approval"
    }

    outcome =
      empty_outcome(%{"record_refs" => ["record:approval"], "state" => "waiting_for_event"})

    assert {:accept, accepted} =
             Validator.validate(
               candidate(outcome, "The restart still waits for approval in Emisar."),
               context(records: %{"record:approval" => record("emisar_approval", approval)}),
               @now
             )

    assert accepted.result.continuation == %{approval | "deadline_at" => nil}
  end

  # Episode 8e0de29c, 2026-10-08: a task stopped with two Emisar approvals
  # pending and a timer set for a post-apply health check. The timer's time
  # came while the task was stopped, so it never fired. The retry saw it
  # overdue, set a one-second timer to run the check, and stopped again:
  # naming all four waits failed "exactly one durable event wait", and naming
  # the new timer alone failed "cannot be abandoned" for the approvals and the
  # overdue timer. Three attempts, and the approvals expired the next morning.
  # The deadlines are the production ones, moved to @now.
  test "a timer holds the wait beside approvals, and a timer past its deadline is left out" do
    wait = fn ref, deadline ->
      %{"deadline_at" => deadline, "kind" => "wait", "wait_kind" => "event", "wait_ref" => ref}
    end

    timer = fn ref, deadline ->
      %{"continuation" => wait.(ref, deadline), "kind" => "event_wait", "wait_mode" => "timer"}
    end

    records = %{
      "record:approval-a" =>
        record("emisar_approval", wait.("record:approval-a", "2026-08-29T00:04:40.034772Z")),
      "record:approval-b" =>
        record("emisar_approval", wait.("record:approval-b", "2026-08-29T00:04:40.092123Z")),
      "record:overdue" => timer.("record:overdue", "2026-08-28T00:42:57.000000Z"),
      "record:check" => timer.("record:check", "2026-08-28T12:09:34.000000Z")
    }

    waiting = fn refs ->
      Jason.encode!(%{
        "decision_reason" =>
          "Post-apply findings are preserved; the overdue health follow-up remains pending.",
        "delivery" => "none",
        "message" => nil,
        "outcome" => empty_outcome(%{"record_refs" => refs, "state" => "waiting_for_event"})
      })
    end

    # The retry's first answer named all four.
    assert {:reject, [due]} =
             Validator.validate(waiting.(Map.keys(records)), context(records: records), @now)

    assert due =~ ~s(deadlines passed: "record:overdue".)
    assert due =~ "Leave them out of outcome.record_refs"

    # Its second and third named the new timer alone.
    assert {:reject, [abandoned]} =
             Validator.validate(waiting.(["record:check"]), context(records: records), @now)

    assert abandoned =~ ~s(abandoned: "record:approval-a", "record:approval-b".)

    # The answer it needed: the timer owns the wait and the approvals ride along.
    pending = ["record:approval-a", "record:approval-b", "record:check"]

    assert {:accept, accepted} =
             Validator.validate(waiting.(pending), context(records: records), @now)

    assert accepted.result.continuation == records["record:check"]["continuation"]

    # A later timer and a source watch ride along too.
    beside =
      Map.merge(records, %{
        "record:later" => timer.("record:later", "2026-08-28T13:00:00.000000Z"),
        "record:watch" => record("event_wait", wait.("record:watch", nil))
      })

    assert {:accept, accepted} =
             Validator.validate(
               waiting.(pending ++ ["record:later", "record:watch"]),
               context(records: beside),
               @now
             )

    assert accepted.result.continuation == records["record:check"]["continuation"]

    # With only the overdue timer open, the task may finish.
    finished =
      Jason.encode!(%{
        "decision_reason" => nil,
        "delivery" => "reply",
        "message" => "The health check ran: every replica is ready.",
        "outcome" => empty_outcome()
      })

    assert {:accept, _accepted} =
             Validator.validate(
               finished,
               context(records: Map.take(records, ["record:overdue"])),
               @now
             )
  end

  # Two watches with nothing else open had no valid answer: naming both failed "exactly one
  # durable event wait", and naming one failed "cannot be abandoned". The first owns the wait and
  # an event for either wakes the task (`Ryker.Admission`).
  test "a task may watch several runs at once" do
    watch = fn ref ->
      record("event_wait", %{
        "deadline_at" => nil,
        "kind" => "wait",
        "wait_kind" => "event",
        "wait_ref" => ref
      })
    end

    records = %{
      "record:run-b" => watch.("record:run-b"),
      "record:run-a" => watch.("record:run-a")
    }

    outcome =
      empty_outcome(%{
        "record_refs" => ["record:run-b", "record:run-a"],
        "state" => "waiting_for_event"
      })

    assert {:accept, accepted} =
             Validator.validate(
               candidate(outcome, "I am watching both runs."),
               context(records: records),
               @now
             )

    assert accepted.result.continuation == records["record:run-a"]["continuation"]
  end

  test "waiting and complete outcomes name exactly one compatible durable wait" do
    input_wait = %{
      "deadline_at" => nil,
      "kind" => "wait",
      "wait_kind" => "input",
      "wait_ref" => "wait:input"
    }

    second_input_wait = %{input_wait | "wait_ref" => "wait:second"}

    records = %{
      "record:input:1" => record("operator_input", input_wait),
      "record:input:2" => record("operator_input", second_input_wait),
      "record:source" => record("source")
    }

    cases = [
      {empty_outcome(%{"record_refs" => ["record:input:1"]}), "complete cannot reference"},
      {empty_outcome(%{
         "record_refs" => ["record:source"],
         "state" => "waiting_for_input"
       }), "include the existing question's ref"},
      {empty_outcome(%{
         "record_refs" => ["record:source"],
         "state" => "waiting_for_event"
       }), "include the existing wait ref"},
      {empty_outcome(%{
         "record_refs" => ["record:input:1", "record:input:2"],
         "state" => "waiting_for_input"
       }), "exactly one durable input wait"},
      {empty_outcome(%{
         "record_refs" => ["record:input:1", "record:input:2"],
         "state" => "waiting_for_event"
       }), "exactly one durable event wait"}
    ]

    Enum.each(cases, fn {outcome, expected} ->
      assert {:reject, violations} =
               Validator.validate(candidate(outcome, "Waiting."), context(records: records), @now)

      assert Enum.any?(violations, &String.contains?(&1, expected))
    end)
  end

  test "a complete result cannot abandon an open durable wait" do
    wait = %{
      "deadline_at" => "2099-08-28T12:30:00.000000Z",
      "kind" => "wait",
      "wait_kind" => "event",
      "wait_ref" => "wait:deployment:1"
    }

    complete = candidate(empty_outcome(), "The rollout is complete.")

    assert {:reject, [violation]} =
             Validator.validate(
               complete,
               context(records: %{"record:wait:1" => record("event_wait", wait)}),
               @now
             )

    assert violation =~ "record:wait:1"
    assert violation =~ "cannot be abandoned"
    assert violation =~ "outcome.record_refs"
  end

  test "a deliberate no-delivery result is accepted with its audited reason" do
    encoded =
      Jason.encode!(%{
        "decision_reason" => "This is the exact duplicate already handled above.",
        "delivery" => "none",
        "message" => nil,
        "outcome" => empty_outcome()
      })

    assert {:accept, accepted} = Validator.validate(encoded, context(), @now)
    assert accepted.result.delivery == :none
    assert accepted.result.decision_reason =~ "exact duplicate"
  end

  defp candidate(outcome, message) do
    Jason.encode!(%{
      "decision_reason" => nil,
      "delivery" => "reply",
      "message" => message,
      "outcome" => outcome
    })
  end

  defp empty_outcome(overrides \\ %{}) do
    Map.merge(
      %{"artifact_refs" => [], "record_refs" => [], "state" => "complete"},
      overrides
    )
  end

  test "a repository can retain an unavailable required check without manufacturing a source event" do
    # The exporter invented a future Slack instruction to keep its committed work
    # open. A real capability failure also needs a disposition that cannot publish.
    ref = "record:goal_state:verification"

    goal = %{
      "id" => "checks",
      "requested_outcome" => "Verify the candidate",
      "state" => "blocked",
      "blocked_ref" => ref
    }

    records = %{ref => %{"kind" => "goal_state", "continuation" => nil}}

    final =
      candidate(
        empty_outcome(%{"state" => "blocked", "record_refs" => [ref]}),
        "The required check cannot run on this worker."
      )

    validation =
      context(
        open_required_goals: [goal],
        records: records,
        workspace: Map.put(workspace_changes(staged: 1, committed: 0), "bound_task", true)
      )

    assert {:accept, %{result: result}} = Validator.validate(final, validation, @now)
    assert result.delivery_document["outcome"]["state"] == "blocked"

    assert result.continuation == %{
             "kind" => "wait",
             "wait_kind" => "event",
             "wait_ref" => ref,
             "deadline_at" => nil
           }

    assert {:reject, _} = Validator.validate(final, %{validation | "workspace" => nil}, @now)

    # A repository named by a plan alone has no working copy that the host can checkpoint.
    assert {:reject, _} =
             Validator.validate(
               final,
               update_in(validation["workspace"], &Map.delete(&1, "bound_task")),
               @now
             )

    other = %{
      "id" => "lint",
      "requested_outcome" => "Run the independent checks",
      "state" => "ready"
    }

    assert {:reject, _} =
             Validator.validate(
               final,
               %{validation | "open_required_goals" => [goal, other]},
               @now
             )

    dependent = Map.put(other, "blocked_by_dependency", true)

    assert {:accept, _} =
             Validator.validate(
               final,
               %{validation | "open_required_goals" => [goal, dependent]},
               @now
             )

    for wait_kind <- ["input_request", "emisar_approval", "event_wait"] do
      wait_ref = "record:pending"

      wait =
        record(wait_kind, %{
          "kind" => "wait",
          "wait_kind" => if(wait_kind == "input_request", do: "input", else: "event"),
          "deadline_at" => nil,
          "wait_ref" => wait_ref
        })

      pending = put_in(validation, ["records", wait_ref], wait)
      assert {:reject, _} = Validator.validate(final, pending, @now)

      with_wait =
        final
        |> Jason.decode!()
        |> put_in(["outcome", "record_refs"], [ref, wait_ref])
        |> Jason.encode!()

      assert {:reject, _} = Validator.validate(with_wait, pending, @now)
    end

    silent =
      final
      |> Jason.decode!()
      |> Map.merge(%{
        "delivery" => "none",
        "message" => nil,
        "decision_reason" => "Cannot run the check."
      })
      |> Jason.encode!()

    assert {:reject, errors} = Validator.validate(silent, validation, @now)
    assert Enum.any?(errors, &String.contains?(&1, "visible reply"))

    assert {:reject, _} =
             Validator.validate(final, %{validation | "open_required_goals" => []}, @now)

    assert {:reject, _} =
             Validator.validate(
               final,
               %{
                 validation
                 | "open_required_goals" => [%{goal | "blocked_ref" => "record:goal_state:newer"}]
               },
               @now
             )
  end

  # A stale goal and an evidence typo cost an entire follow-up. A valid
  # historical goal ID still cannot stand in for today's required blocker.
  test "a blocked report names the exact current blocker with any missing evidence" do
    current = "record:goal_state:newer"
    stale = "record:goal_state:verification"

    goal = %{
      "id" => "checks",
      "requested_outcome" => "Verify the candidate",
      "state" => "blocked",
      "blocked_ref" => current
    }

    validation =
      context(
        open_required_goals: [goal],
        records: %{current => record("goal_state"), stale => record("goal_state")}
      )
      |> Map.put("read_only_checks_open", true)

    report = fn refs ->
      candidate(
        empty_outcome(%{"state" => "blocked", "record_refs" => refs}),
        "The required check cannot run on this worker."
      )
    end

    assert {:reject, errors} =
             Validator.validate(report.([stale, "record:evidence:0e4dummy"]), validation, @now)

    assert Enum.any?(errors, &String.contains?(&1, "get_work_state"))
    assert Enum.any?(errors, &String.contains?(&1, current))
    assert {:reject, _} = Validator.validate(report.([stale]), validation, @now)
    assert {:accept, %{result: result}} = Validator.validate(report.([current]), validation, @now)
    assert result.continuation["wait_ref"] == current
  end

  test "a disposable check ends after reporting its blocker without waiting for an event" do
    # An incident received the partial result, but its verification task stayed
    # open indefinitely. There was no watcher and only an operator could close it.
    ref = "record:goal_state:verification"
    detail = "The overlap and its control were not run."
    final = candidate(empty_outcome(%{"state" => "blocked", "record_refs" => [ref]}), detail)

    goal = %{
      "id" => "checks",
      "requested_outcome" => "Verify the candidate",
      "state" => "blocked",
      "blocked_ref" => ref
    }

    workspace =
      workspace_changes([])
      |> Map.merge(%{
        "bound_task" => true,
        "purpose" => "verification",
        "fork_head" => "base",
        "goal_ids" => ["record:task_offer:verification"]
      })

    validation =
      context(
        open_required_goals: [goal],
        records: %{ref => record("goal_state")},
        workspace: workspace
      )

    assert {:accept, %{result: result}} = Validator.validate(final, validation, @now)
    assert result.continuation == %{"kind" => "complete"}
    assert result.delivery == :reply
    assert result.delivery_document["outcome"]["state"] == "blocked"
    assert result.delivery_document["outcome"]["record_refs"] == [ref]
    assert result.delivery_document["message"] == detail

    dirty = put_in(validation["workspace"]["unstaged_count"], 1)
    assert {:reject, _} = Validator.validate(final, dirty, @now)
    changed = put_in(validation["workspace"]["submitted_input_unchanged"], false)
    assert {:reject, _} = Validator.validate(final, changed, @now)

    fleet = put_in(validation["workspace"]["goal_ids"], ["operator-fleet-job:verification"])
    assert {:accept, %{result: held}} = Validator.validate(final, fleet, @now)
    assert held.continuation["wait_ref"] == ref
  end

  test "a report can retain two blocked read-only checks and one resumption owner" do
    # Two release observations each spent every correction on the same accepted
    # goal states (service data and backups). The report had both blockers.
    data = "record:goal_state:data"
    backups = "record:goal_state:backups"

    goal = fn id, ref ->
      %{
        "id" => id,
        "requested_outcome" => "Verify #{id}",
        "state" => "blocked",
        "blocked_ref" => ref
      }
    end

    validation =
      context(
        open_required_goals: [goal.("data", data), goal.("backups", backups)],
        records: %{data => record("goal_state"), backups => record("goal_state")}
      )
      |> Map.put("read_only_checks_open", true)

    final =
      candidate(
        empty_outcome(%{"state" => "blocked", "record_refs" => [backups, data]}),
        "The service data and backups could not be verified from the available sources."
      )

    assert {:accept, %{result: result}} = Validator.validate(final, validation, @now)
    assert result.delivery_document["outcome"]["record_refs"] == [backups, data]
    assert result.continuation["wait_ref"] == data
  end

  # A goal was accepted with an outcome of up to 500 characters, as the tool
  # schema counts them, and validation measured the same outcome in bytes: an
  # outcome written in Ukrainian passed plan_goal and then made every final an
  # invalid validation context, a correction the model could never satisfy
  # (2026-10-08).
  test "an open goal's outcome is measured in characters, as it was accepted" do
    outcome = "Перевірити, що сервіс оплати відповідає після розгортання. " |> String.duplicate(5)
    assert Ryker.Text.char_length(outcome) <= 500 and byte_size(outcome) > 500

    goals = [%{"id" => "check-service", "requested_outcome" => outcome, "state" => "working"}]

    complete =
      candidate(%{"artifact_refs" => [], "record_refs" => [], "state" => "complete"}, "Done.")

    assert {:reject, [violation]} =
             Validator.validate(complete, context(open_required_goals: goals), @now)

    assert violation =~ "check-service"
  end

  test "automated receipts may keep an already delivered question open without another reply" do
    # Three cancellation receipts produced two extra replies to the same
    # unanswered question on 2026-10-27: the host forbade a silent input wait.
    wait = %{
      "kind" => "wait",
      "wait_kind" => "input",
      "wait_ref" => "record:question",
      "deadline_at" => nil
    }

    question = record("input_request", wait) |> Map.put("delivered", true)

    document = %{
      "decision_reason" =>
        "Cancellation was already reported; the verification question is unchanged.",
      "delivery" => "none",
      "message" => nil,
      "outcome" => %{
        "state" => "waiting_for_input",
        "record_refs" => ["record:question"],
        "artifact_refs" => []
      }
    }

    assert {:accept, accepted} =
             Validator.validate(
               Jason.encode!(document),
               context(records: %{"record:question" => question}),
               @now
             )

    assert accepted.result.delivery == :none
    assert accepted.result.continuation == wait

    undelivered = Map.put(question, "delivered", false)

    assert {:reject, violations} =
             Validator.validate(
               Jason.encode!(document),
               context(records: %{"record:question" => undelivered}),
               @now
             )

    assert Enum.any?(violations, &String.contains?(&1, "not been delivered"))

    another = put_in(undelivered, ["continuation", "wait_ref"], "record:new-question")

    two_questions =
      put_in(document, ["outcome", "record_refs"], ["record:question", "record:new-question"])

    assert {:reject, violations} =
             Validator.validate(
               Jason.encode!(two_questions),
               context(
                 records: %{"record:question" => question, "record:new-question" => another}
               ),
               @now
             )

    assert Enum.any?(violations, &String.contains?(&1, "not been delivered"))

    assert {:reject, violations} =
             Validator.validate(
               Jason.encode!(document),
               context(records: %{"record:question" => question}, visible_reply_required: true),
               @now
             )

    assert Enum.any?(violations, &String.contains?(&1, "explicit human request"))
  end

  defp context(overrides \\ []) do
    overrides = Map.new(overrides)
    artifacts = Map.get(overrides, :artifacts, [])

    %{
      "artifact_delivery_supported" => Map.get(overrides, :artifact_delivery_supported, true),
      "artifact_metadata" =>
        Map.get(overrides, :artifact_metadata, Enum.map(artifacts, &%{"id" => &1, "name" => &1})),
      "artifact_refs" => artifacts,
      "execution_mode" => Map.get(overrides, :execution_mode, "live"),
      "guidance_requirements" => Map.get(overrides, :guidance_requirements, []),
      "open_required_goals" => Map.get(overrides, :open_required_goals, []),
      "records" => Map.get(overrides, :records, %{}),
      "slack_mentions" => Map.get(overrides, :slack_mentions),
      "visible_reply_required" => Map.get(overrides, :visible_reply_required, false),
      "workspace" => Map.get(overrides, :workspace)
    }
  end

  defp workspace_changes(overrides) do
    overrides = Map.new(overrides)

    %{
      "base_commit" => "base",
      "committed_count" => Map.get(overrides, :committed, 0),
      "conflict_count" => Map.get(overrides, :conflicts, 0),
      "fork_head" => "fork",
      "fork_tree" => Map.get(overrides, :fork_tree, "tree-current"),
      "admitted_source_tree" => Map.get(overrides, :admitted_source_tree),
      "goal_ids" => ["implement-feature"],
      "repository" => "ryker",
      "staged_count" => Map.get(overrides, :staged, 0),
      "unstaged_count" => Map.get(overrides, :unstaged, 0),
      "untracked_count" => Map.get(overrides, :untracked, 0)
    }
  end

  defp record(kind, continuation \\ nil),
    do: %{"continuation" => continuation, "kind" => kind}

  defp platform_action(kind, status, overrides \\ []) do
    overrides = Map.new(overrides)

    %{
      "action" => Map.get(overrides, :action, "add"),
      "action_kind" => kind,
      "continuation" => nil,
      "current_human_inputs" =>
        Map.get(overrides, :current_human_inputs, [
          current_human_input("input:current", "1787832000.000100")
        ]),
      "kind" => "platform_action",
      "source_item_ref" => Map.get(overrides, :source_item_ref, "1787832000.000100"),
      "status" => status,
      "tool" => "set_slack_reaction"
    }
  end

  defp current_human_input(input_ref, source_item_ref) do
    %{"input_ref" => input_ref, "source_item_ref" => source_item_ref}
  end
end
