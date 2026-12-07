defmodule Ryker.Records.RecordPayloadTest do
  use ExUnit.Case, async: true
  alias Ryker.Fixtures.TaskOffer
  alias Ryker.Records.RecordPayload

  test "credential values cannot be filed as investigation evidence or proposed as reusable facts" do
    text = "RYKER_CHECKPOINT_KEY=synthetic-example"

    for {kind, payload} <- [
          {"evidence",
           %{
             "claim_id" => "inspect",
             "source_type" => "emisar",
             "source_name" => "inspect",
             "observation" => text
           }},
          {"memory_offer",
           %{
             "kind" => "alias",
             "repository" => nil,
             "scope" => "conversation",
             "visibility" => "conversation",
             "subject" => "Deployment",
             "value" => text,
             "expires_in" => "7d"
           }}
        ] do
      assert RecordPayload.prepare(kind, payload, "record:test") ==
               {:error, {:invalid_state_record, :credential_material}}
    end
  end

  test "a reusable question freezes the fact and its applicability, not a global default" do
    payload = %{
      "choices" => [],
      "question" => "Which GCP project should I use for the portal health and backup checks?",
      "remember" => %{
        "subject" => "GCP project",
        "applicability" => "Production portal in AndrewDryga/emisar"
      }
    }

    assert {:ok, prepared} = RecordPayload.prepare("input_request", payload, "record:input:1")

    assert RecordPayload.prepare(
             "input_request",
             put_in(payload, ["remember", "subject"], "RYKER_CHECKPOINT_KEY=synthetic-example"),
             "record:input:1"
           ) == {:error, {:invalid_state_record, :credential_material}}

    assert prepared.payload == payload
    assert prepared.continuation["wait_kind"] == "input"

    assert RecordPayload.prepare(
             "input_request",
             put_in(payload, ["remember", "applicability"], ""),
             "record:input:1"
           ) == {:error, {:invalid_state_record, :remember}}
  end

  test "source wait validation matches the durable subscription byte limits" do
    trigger = %{
      "type" => "source_event",
      "source_kind" => "github",
      "match" => %{"run_id" => "run-one"},
      "cursor" => nil,
      "poll_after" => "2026-09-07T12:00:00Z",
      "on_timeout" => "Report verification gap."
    }

    payload = %{
      "deadline_at" => "2026-09-07T13:00:00Z",
      "event_matcher" => trigger,
      "kind" => "source_event",
      "verification" => "Verify the deployment."
    }

    for {field, oversized} <- [
          {"source_kind", String.duplicate("a", 121)},
          {"cursor", %{"value" => String.duplicate("x", 16_373)}},
          {"cursor", %{"value" => String.duplicate("é", 8_187)}},
          {"cursor", %{"value" => String.duplicate("\n", 8_187)}}
        ] do
      invalid = put_in(payload, ["event_matcher", field], oversized)

      assert RecordPayload.prepare("event_wait", invalid, "record:source:1") ==
               {:error, {:invalid_state_record, :event_matcher}}
    end

    for cursor <- [
          %{"value" => String.duplicate("x", 16_372)},
          %{"value" => String.duplicate("é", 8_186)},
          %{"value" => String.duplicate("\n", 8_186)}
        ] do
      assert byte_size(Ryker.CanonicalJSON.encode!(cursor)) == 16_384
    end

    for source <- [nil, String.duplicate("a", 120)],
        cursor <- [
          nil,
          %{},
          %{"value" => String.duplicate("x", 16_372)},
          %{"value" => String.duplicate("é", 8_186)},
          %{"value" => String.duplicate("\n", 8_186)}
        ] do
      valid =
        payload
        |> put_in(["event_matcher", "source_kind"], source)
        |> put_in(["event_matcher", "cursor"], cursor)

      assert {:ok, _prepared} = RecordPayload.prepare("event_wait", valid, "record:source:1")
    end
  end

  test "timer waits reject malformed schedules before they become durable promises" do
    for trigger <- [
          %{"type" => "after", "delay" => "ten minutes"},
          %{"type" => "after", "delay" => "0s"},
          %{"type" => "after", "delay" => "-1m"},
          %{"type" => "after", "delay" => "1d"},
          %{"type" => "after", "delay" => "1m trailing"},
          %{"type" => "after", "delay" => "0.0000001s"},
          %{"type" => "after", "delay" => "8761h"},
          %{"type" => "after", "delay" => String.duplicate("9", 63) <> "h"},
          %{"type" => "after", "delay" => "1m", "at" => "2026-09-07T12:00:00Z"},
          %{"type" => "at", "at" => "tomorrow"},
          %{"type" => "at", "at" => "2026-09-07T12:00:00+01:00"},
          %{"type" => "at", "at" => "2026-09-07T13:00:00Z"},
          %{"type" => "at", "at" => "2026-09-07T14:00:00Z"}
        ] do
      payload = %{
        "deadline_at" => "2026-09-07T13:00:00Z",
        "event_matcher" => Map.put(trigger, "on_timeout", "Report the verification gap."),
        "kind" => trigger["type"],
        "verification" => "Verify the deployment after observation."
      }

      assert RecordPayload.prepare("event_wait", payload, "record:timer:1") ==
               {:error, {:invalid_state_record, :event_matcher}},
             "accepted invalid timer #{inspect(trigger)}"
    end
  end

  test "timer delays accept exact positive compound and fractional s m h durations" do
    for delay <- ["10m", "1h30m", "1.5h", ".5s", "1.s", "+1m", "0.000001s", "8760h"] do
      payload = %{
        "deadline_at" => "2027-09-08T13:00:00Z",
        "event_matcher" => %{
          "type" => "after",
          "delay" => delay,
          "on_timeout" => "Report the verification gap."
        },
        "kind" => "after",
        "verification" => "Verify after observation."
      }

      assert {:ok, %{payload: ^payload}} =
               RecordPayload.prepare("event_wait", payload, "record:timer:1")
    end
  end

  test "rejects non-object records and unsafe repository or matcher values" do
    assert RecordPayload.prepare("unknown", %{}, "record:1") ==
             {:error, {:invalid_state_record, :kind}}

    for kind <- [
          "task_offer",
          "publication_offer",
          "schedule_offer",
          "automation_change_offer",
          "memory_offer",
          "preference_offer",
          "guidance_offer",
          "standing_assignment_offer",
          "input_request",
          "event_wait"
        ] do
      assert RecordPayload.prepare(kind, "not-an-object", "record:1") ==
               {:error, {:invalid_state_record, :payload}}
    end

    assert RecordPayload.prepare(
             "task_offer",
             TaskOffer.payload(%{
               "kind" => "incident",
               "prompt" => "Investigate.",
               "repository" => "unsafe/repository",
               "title" => "Incident"
             }),
             "record:1"
           ) == {:error, {:invalid_state_record, :repository}}

    assert {:ok, _prepared} =
             RecordPayload.prepare(
               "task_offer",
               TaskOffer.payload(%{
                 "kind" => "incident",
                 "prompt" => "Investigate.",
                 "repository" => "ryker",
                 "title" => "Incident"
               }),
               "record:1"
             )

    assert RecordPayload.prepare(
             "event_wait",
             %{
               "deadline_at" => "2026-08-29T12:00:00.000000Z",
               "event_matcher" => "not-an-object",
               "kind" => "deployment",
               "verification" => "Verify it."
             },
             "record:1"
           ) == {:error, {:invalid_state_record, :event_matcher}}

    assert RecordPayload.prepare(
             "event_wait",
             %{
               "deadline_at" => 42,
               "event_matcher" => %{},
               "kind" => "deployment",
               "verification" => "Verify it."
             },
             "record:1"
           ) == {:error, {:invalid_state_record, :deadline_at}}
  end

  test "engineering task offers retain the exact approved checklist and authority" do
    payload = %{
      "authority_limits" => ["must not deploy"],
      "instruction_ref" => "input:trusted:1",
      "kind" => "engineering",
      "prompt" => "Change the parser without widening its authority.",
      "repository" => "ryker",
      "repository_source" => nil,
      "source_refs" => ["artifact:incident:1"],
      "success_checks" => ["focused tests pass", "retry remains idempotent"],
      "title" => "Fix parser retries"
    }

    assert {:ok, %{payload: ^payload}} =
             RecordPayload.prepare("task_offer", payload, "record:task_offer:1")

    assert RecordPayload.prepare(
             "task_offer",
             put_in(payload["success_checks"], []),
             "record:task_offer:1"
           ) == {:error, {:invalid_state_record, :success_checks}}
  end

  test "automation changes preserve one exact revision-fenced before and after definition" do
    before = %{
      "automation_id" => "schedule:daily-health",
      "context_channel" => "slack:T123:C456",
      "delivery_channel" => "slack:T123:C456",
      "expires_at" => nil,
      "next_occurrence_at" => "2026-08-30T13:00:00.000000Z",
      "prompt" => "Inspect current service health.",
      "repository" => nil,
      "revision" => 1,
      "status" => "active",
      "title" => "Daily service health",
      "trigger" => %{
        "recurrence" => "daily",
        "time" => "13:00:00",
        "timezone" => "Etc/UTC",
        "type" => "time"
      }
    }

    payload = %{
      "action" => "pause",
      "after" => before |> Map.put("revision", 2) |> Map.put("status", "paused"),
      "automation_id" => before["automation_id"],
      "automation_kind" => "time",
      "before" => before,
      "patch" => %{},
      "revision" => 1
    }

    assert {:ok, prepared} =
             RecordPayload.prepare(
               "automation_change_offer",
               payload,
               "record:automation_change_offer:1"
             )

    assert prepared.payload == payload

    assert RecordPayload.prepare(
             "automation_change_offer",
             Map.put(payload, "revision", 0),
             "record:automation_change_offer:2"
           ) == {:error, {:invalid_state_record, :revision}}
  end

  test "durable behavior offers stay inside closed host-enforced catalogs" do
    assert {:ok, preference} =
             RecordPayload.prepare(
               "preference_offer",
               %{
                 "expires_in" => "90d",
                 "key" => "health_check_depth",
                 "repository" => nil,
                 "scope" => "operator",
                 "value" => "deep"
               },
               "record:preference:1"
             )

    assert preference.payload["value"] == "deep"

    assert RecordPayload.prepare(
             "preference_offer",
             %{
               "expires_in" => "90d",
               "key" => "response_location",
               "repository" => "ryker",
               "scope" => "repository",
               "value" => "prefer_thread"
             },
             "record:preference:2"
           ) == {:error, {:invalid_state_record, :preference}}

    assert {:ok, guidance} =
             RecordPayload.prepare(
               "guidance_offer",
               %{
                 "expires_in" => "30d",
                 "repository" => nil,
                 "scope" => "conversation",
                 "subject" => "Terraform review style",
                 "summary" => "Lead with availability risk and drift.",
                 "text" =>
                   "When reviewing Terraform here, lead with availability risk and drift, not resource counts.",
                 "visibility" => "conversation"
               },
               "record:guidance:1"
             )

    assert guidance.payload["subject"] == "Terraform review style"

    assert {:ok, response_location} =
             RecordPayload.prepare(
               "preference_offer",
               %{
                 "expires_in" => "7d",
                 "key" => "response_location",
                 "repository" => nil,
                 "scope" => "conversation",
                 "value" => "prefer_thread"
               },
               "record:preference:location"
             )

    assert response_location.payload["value"] == "prefer_thread"

    for {scope, repository, visibility} <- [
          {"operator", nil, "private"},
          {"repository", "ryker", "conversation"},
          {"repository", "ryker", "workspace"},
          {"workspace", nil, "workspace"}
        ] do
      assert {:ok, _guidance} =
               RecordPayload.prepare(
                 "guidance_offer",
                 %{
                   "expires_in" => "365d",
                   "repository" => repository,
                   "scope" => scope,
                   "subject" => "review_style",
                   "summary" => "Keep the exact trusted scope.",
                   "text" => "Keep the exact trusted scope and never widen authority.",
                   "visibility" => visibility
                 },
                 "record:guidance:#{scope}:#{visibility}"
               )
    end

    assert RecordPayload.prepare(
             "guidance_offer",
             %{
               "expires_in" => "30d",
               "repository" => nil,
               "scope" => "operator",
               "subject" => "review_style",
               "summary" => "Unsafe visibility.",
               "text" => "This should not widen private operator guidance.",
               "visibility" => "workspace"
             },
             "record:guidance:invalid-visibility"
           ) == {:error, {:invalid_state_record, :visibility}}
  end

  # A standing rule is a source-event automation (`propose_automation`). The
  # trigger form the retired importer wrote has had no producer since
  # 2026-09-10, could not be paused or edited as an automation, and is
  # refused (2026-10-04 review).
  test "a standing rule in the retired trigger form is refused" do
    for {trigger, action} <- [
          {"terraform_plan", "review_terraform_plan"},
          {"deployment", "verify_deployment"},
          {"operational_alert", "triage_alert"}
        ] do
      assert RecordPayload.prepare(
               "standing_assignment_offer",
               %{
                 "action" => action,
                 "expires_in" => "30d",
                 "repository" => nil,
                 "source_filter" => "any",
                 "task" => "Handle only the exact matching event.",
                 "trigger" => trigger
               },
               "record:assignment:#{trigger}"
             ) == {:error, {:invalid_state_record, :payload}}
    end
  end

  test "operational memory offers are typed, scoped, and non-executable" do
    assert {:ok, prepared} =
             RecordPayload.prepare(
               "memory_offer",
               %{
                 "expires_in" => "90d",
                 "kind" => "repository_binding",
                 "repository" => nil,
                 "scope" => "conversation",
                 "subject" => "primary_repository",
                 "value" => "ryker",
                 "visibility" => "conversation"
               },
               "record:memory_offer:1"
             )

    assert prepared.payload["value"] == "ryker"
    assert prepared.continuation == nil

    assert RecordPayload.prepare(
             "memory_offer",
             %{
               "expires_in" => "90d",
               "kind" => "entity_relationship",
               "repository" => nil,
               "scope" => "workspace",
               "subject" => "checkout",
               "value" => "production database password is secret",
               "visibility" => "conversation"
             },
             "record:memory_offer:2"
           ) == {:error, {:invalid_state_record, :visibility}}

    assert {:ok, repository_memory} =
             RecordPayload.prepare(
               "memory_offer",
               %{
                 "expires_in" => "365d",
                 "kind" => "repository_binding",
                 "repository" => "ryker",
                 "scope" => "repository",
                 "subject" => "primary_repository",
                 "value" => "ryker",
                 "visibility" => "conversation"
               },
               "record:memory_offer:repository"
             )

    assert repository_memory.payload["repository"] == "ryker"
  end

  test "schedule offers bind recurrence, expiry, and repository authority before confirmation" do
    expiry = "2026-09-30T12:00:00.000000Z"

    payload = %{
      "authority" => "repository_write",
      "expires_at" => expiry,
      "recurrence" => %{"kind" => "daily", "time" => "09:00:00"},
      "repository" => "ryker",
      "task" => "Review repository health.",
      "timezone" => "Etc/UTC",
      "title" => "Daily repository health"
    }

    assert {:ok, prepared} = RecordPayload.prepare("schedule_offer", payload, "record:schedule:1")
    assert prepared.payload["expires_at"] == expiry
    assert prepared.payload["repository"] == "ryker"

    assert RecordPayload.prepare(
             "schedule_offer",
             %{payload | "authority" => "read_only", "repository" => "ryker"},
             "record:schedule:crossed-authority"
           ) == {:error, {:invalid_state_record, :repository}}

    assert RecordPayload.prepare(
             "schedule_offer",
             %{payload | "expires_at" => "not-a-date"},
             "record:schedule:invalid-expiry"
           ) == {:error, {:invalid_state_record, :expires_at}}
  end

  test "publication offers contain only inert human-facing draft PR metadata" do
    assert {:ok, prepared} =
             RecordPayload.prepare(
               "publication_offer",
               %{
                 "body" => "Implements the requested retry boundary and focused coverage.",
                 "title" => "Fix retry reconciliation"
               },
               "record:publication_offer:1"
             )

    assert prepared.continuation == nil
    assert prepared.subject_ref == nil

    assert RecordPayload.prepare(
             "publication_offer",
             %{
               "body" => "Publish it.",
               "repository" => "attacker/other",
               "title" => "Unsafe"
             },
             "record:publication_offer:1"
           ) == {:error, {:invalid_state_record, :fields}}
  end

  test "the aggregate canonical payload remains bounded" do
    assert {:ok, _prepared} =
             RecordPayload.prepare(
               "task_offer",
               TaskOffer.payload(%{
                 "prompt" => String.duplicate("x", 12_000),
                 "title" => String.duplicate("t", 120)
               }),
               "record:1"
             )

    invalid_utf8 = <<255>>

    assert RecordPayload.prepare(
             "task_offer",
             TaskOffer.payload(%{"prompt" => invalid_utf8, "title" => "Invalid"}),
             "record:1"
           ) == {:error, {:invalid_state_record, :prompt}}
  end

  # Offers once came in three shapes, and every one was still accepted from a new turn, though
  # only the task tool writes offers and it always writes the newest (2026-10-04 review; every
  # live offer has it).
  test "a task offer in a shape Ryker no longer writes is refused" do
    current = TaskOffer.payload()

    for older <- [
          Map.take(current, ~w(kind prompt repository title)),
          Map.delete(current, "repository_source")
        ] do
      assert RecordPayload.prepare("task_offer", older, "record:task_offer:1") ==
               {:error, {:invalid_state_record, :fields}}
    end

    assert {:ok, %{payload: ^current}} =
             RecordPayload.prepare("task_offer", current, "record:task_offer:1")
  end
end
