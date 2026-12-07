defmodule Ryker.StateTools.Catalog do
  @moduledoc false
  alias Ryker.Continuity
  alias Ryker.Ingress
  alias Ryker.JSONSchema
  alias Ryker.Records
  alias Ryker.Schedules
  alias Ryker.StateTools.{BrowserTools, ChartTools}
  alias Ryker.Work

  @maximum_automation_proposals 4
  @source_kinds Ingress.Adapters.default() |> Map.keys() |> Enum.sort()

  @spec source_kinds() :: [String.t()]
  def source_kinds, do: @source_kinds

  @doc "How many proposals one propose_automation call may carry."
  @spec maximum_automation_proposals() :: pos_integer()
  def maximum_automation_proposals, do: @maximum_automation_proposals

  @spec tools([atom()]) :: [map()]
  def tools(capabilities) do
    [
      get_work_state_tool(),
      tool(
        "read_skill",
        "Read a procedure by name from this turn's work.skills. Each read returns the revision listed in the briefing. Use it when its description matches the request, within the task's existing permissions.",
        %{"name" => reference(64)}
      ),
      cite_source_tool(),
      record_finding_tool(),
      ChartTools.tool(),
      BrowserTools.tool(),
      request_input_tool(),
      if(:event_waits in capabilities, do: wait_for_tool()),
      list_automations_tool(),
      get_automation_tool(),
      propose_automation_tool(capabilities),
      plan_goal_tool(),
      update_goal_tool(),
      request_task_tool(),
      search_memory_tool(),
      propose_memory_tool(),
      propose_preference_tool(),
      remember_answer_tool(),
      remember_correction_tool(),
      record_guidance_result_tool(),
      update_conversation_summary_tool(),
      record_feedback_tool()
    ]
    |> Enum.reject(&is_nil/1)
  end

  defp record_guidance_result_tool do
    tool(
      "record_guidance_result",
      "Record one required output of the exact guidance in work.operator_context.guidance. Copy its behavior_ref as guidance_ref, revision, and requirement_ref. satisfied reports what the evidence establishes; blocked explains missing evidence and the alternative sources tried; not_applicable cites the current task and explains why the instruction condition does not apply. Never use non-applicability to excuse a missing requested output. evidence_refs must be current cite_source records from this episode. Include this result and those evidence refs in the final outcome. This records coverage, never proof that prose is correct or permission to act.",
      %{
        "guidance_ref" => reference(256),
        "revision" => integer(1, 9_223_372_036_854_775_807),
        "requirement_ref" => reference(256),
        "status" => enum(~w(satisfied blocked not_applicable)),
        "detail" => text(2_000),
        "evidence_refs" => array(reference(256), 1, 12)
      },
      ~w(detail evidence_refs guidance_ref requirement_ref revision status)
    )
  end

  defp get_work_state_tool do
    tool(
      "get_work_state",
      "Read this episode's durable state: its newest records, up to limit, oldest first, its platform actions, its publication, and up to three related confirmed-task publication receipts within the current frozen repository read set. Related receipts are context only, grant no mutation authority, and do not prove current pull-request state.",
      %{"limit" => integer(1, 100)},
      ~w(limit)
    )
  end

  defp remember_correction_tool do
    tool(
      "remember_correction",
      "Remember an explicit authenticated human correction for future work, without another confirmation. source_event_ref is the source_event_id of a current human input; instruction is an exact quote of that person's requested reusable rule, never a suggestion inferred from unhappiness or a bot's text. subject names the rule. scope is repository for a rule about the current bound repository, workspace for general reusable corrections, conversation only when the person explicitly limits the rule to this conversation; private or shared source conversations must stay conversation-scoped. Repository guidance lasts until revoked unless the person gives a deadline; put that exact UTC deadline in expires_at. requirements lists only the concrete outputs the correction requires (empty for purely stylistic guidance). For a correction to this automation, use its standing_assignments assignment_ref so it applies to later runs of that automation. guidance_ref and expected_revision name the exact current guidance being replaced, or both null for a new rule. Include the returned record_ref in your final outcome to show the saved guidance and its management controls. This saves guidance only and grants no action authority; an inferred rule still uses propose_memory.",
      %{
        "assignment_ref" => JSONSchema.nullable(reference(256)),
        "expires_at" => JSONSchema.nullable(timestamp()),
        "expected_revision" => JSONSchema.nullable(integer(1, 9_223_372_036_854_775_807)),
        "guidance_ref" => JSONSchema.nullable(reference(256)),
        "instruction" => text(4_000),
        "requirements" => array(text(1_000), 0, 8),
        "scope" => enum(~w(workspace repository conversation)),
        "source_event_ref" => reference(256),
        "subject" => text(120)
      },
      ~w(assignment_ref expected_revision guidance_ref instruction requirements scope source_event_ref subject)
    )
  end

  defp cite_source_tool do
    tool(
      "cite_source",
      "Preserve one observation. Distinguish what someone reported from what you actually inspected. For a direct measurement include an exact source_excerpt from the output and its source_ref: Emisar run ID or URL, GitHub Actions job URL, or the source_ref on a file in a GitHub pull request files result. Write observation in plain language. A chat message or a review comment documents what its author said.",
      %{
        "observation" => text(4_000),
        "source_excerpt" =>
          describe(
            JSONSchema.nullable(text(4_000)),
            "One complete diagnostic output, patch or log line, exactly as returned. Omit for reported information."
          ),
        "observed_at" =>
          describe(
            JSONSchema.nullable(timestamp()),
            "When the source measured this observation, as an ISO 8601 UTC timestamp. Omit or use null when the source does not provide a measurement time. Never substitute the current time, recording time, or a time guessed from prose."
          ),
        "relation" => enum(~w(supports contradicts context)),
        "source_ref" => source(500),
        "subject" =>
          describe(
            text(120),
            "A short, specific title for this observation, usually 2–6 words: Application readiness, Database backups, or VM CPU. Distinguish what each observation measures; do not repeat a broad episode title. Keep dates, times, URLs, and run identifiers out of the title."
          ),
        "supersedes" => array(reference(256), 0, 10)
      },
      ~w(observation relation source_ref subject supersedes)
    )
  end

  defp request_input_tool do
    question =
      object(
        %{
          "choices" => array(text(240), 0, 10),
          "text" => text(2_000)
        },
        ~w(choices text)
      )

    tool(
      "request_input",
      "Record one durable question for a material human decision or missing fact. Ask the whole question in the final reply: people see the reply and, under it, only the answer choices; context and question text here are kept for the record. For one reusable fact, set remember with its subject and exact workload/environment/repository applicability; this asks to remember an authorized answer across this customer's conversations, not to set a universal default. Omit remember for ordinary decisions, secrets, or unrelated chat. A reusable fact must have exactly one question.",
      %{
        "context" => JSONSchema.nullable(text(2_000)),
        "questions" => array(question, 1, 3),
        "remember" =>
          JSONSchema.nullable(
            object(
              %{"subject" => text(120), "applicability" => text(1_000)},
              ~w(subject applicability)
            )
          )
      },
      ~w(questions)
    )
  end

  defp record_finding_tool do
    tool(
      "record_finding",
      "Classify each observation. checkpoint: routine rollout readiness, normal job completion, repeated health checks or simple status updates belong on the request timeline. Use explained, unexplained, expected or out_of_scope only for a material investigation conclusion that changes what someone would do or check. Each record has one status, so conclusions with different statuses are separate records. This does not send a message, change infrastructure or open an incident. cause_evidence takes at most ten refs returned by cite_source in this episode: the ones the conclusion rests on. status says what that evidence establishes. explained: it shows why this happened. unexplained: the problem is confirmed but its cause is not established; evidence of the problem itself, such as an alert, an error rate or a running allocation, does not explain it. expected: it shows the behavior is intended or normal; say how in reason. out_of_scope: it lies outside this request; say why in reason. Distinguish checked-out intent from verified deployed state.",
      %{
        "what" => text(4_000),
        "status" => enum(~w(unexplained explained expected out_of_scope checkpoint)),
        "cause_evidence" => array(reference(256), 0, 10),
        "reason" => JSONSchema.nullable(text(2_000)),
        "scope" => JSONSchema.nullable(text(2_000))
      },
      ~w(what status cause_evidence reason scope)
    )
  end

  defp wait_for_tool do
    trigger = %{
      "oneOf" => [
        object(
          %{
            "delay" =>
              describe(
                text(64),
                "Positive duration using s, m and h, for example 10m, 1h30m or 1.5h; exact microsecond precision, maximum 365 days. Measured from this wait record's original creation, not the final reply or a retry. The scheduled wake must be strictly before deadline."
              ),
            "type" => const("after")
          },
          ~w(delay type)
        ),
        object(
          %{
            "at" =>
              describe(
                timestamp(),
                "Explicit UTC timestamp strictly before deadline. This is the scheduled wake; deadline is only the hard timeout."
              ),
            "type" => const("at")
          },
          ~w(at type)
        ),
        object(
          %{
            "cursor" => JSONSchema.nullable(open_object()),
            "match" =>
              describe(
                open_object(),
                "Recursive subset of input.content (the raw event payload), using exact values for stable lifecycle identity (for example run_id). In work.inputs.items or work.current_inputs.items, the raw payload is item.content.content, below the ingress envelope. Do not wrap match in content. If that payload contains run_id and status, match only run_id, not {content: {run_id: ...}}. Actor metadata belongs to the envelope: do not put actor in match unless the raw payload itself contains it. Preserve any nesting within the raw payload. This is not JSONPath or a query language. Do not match a transient status that the next update will change."
              ),
            "poll_after" =>
              describe(
                JSONSchema.nullable(timestamp()),
                "Null for event-only monitoring. Set a timestamp only when a fallback check is actually needed; it must not exceed deadline."
              ),
            "source_kind" =>
              describe(
                JSONSchema.nullable(reference(120)),
                "Exact input envelope's source.kind for the expected event, not a vendor name inside input.content. In a Work input item, read item.content.source.kind. A Terraform or Grafana Slack notification uses slack, even if its content says terraform or grafana. Null leaves the source kind unconstrained."
              ),
            "type" => const("source_event")
          },
          ~w(match poll_after type)
        )
      ]
    }

    tool(
      "wait_for",
      "Create one durable wait. Choose the matcher before the first call: another call with different arguments does not amend the existing wait. When only lifecycle status is needed and notifications are reliable, use an event-only source_event: set poll_after, deadline, and on_timeout to null, specify source_kind and a nonempty stable identity match. No timer or polling is scheduled; the next matching notification resumes this episode. Add an explicit deadline and timeout action only when a timeout is required; a null poll_after then wakes only at that deadline. A non-null poll_after adds a fallback check at or before deadline. after and at require a future deadline and timeout action.",
      %{
        "deadline" => JSONSchema.nullable(timestamp()),
        "on_timeout" => JSONSchema.nullable(text(2_000)),
        "trigger" => trigger,
        "verification" => text(2_000)
      }
    )
  end

  defp list_automations_tool do
    tool(
      "list_automations",
      "Find visible durable automations before reading or changing one.",
      %{
        "channel_ref" => JSONSchema.nullable(reference(256)),
        "enabled" => JSONSchema.nullable(%{"type" => "boolean"}),
        "limit" => integer(1, 50),
        "query" => JSONSchema.nullable(text(500)),
        "trigger_type" => JSONSchema.nullable(enum(~w(time source_event)))
      },
      ~w(limit)
    )
  end

  defp get_automation_tool do
    tool("get_automation", "Read one exact visible automation and recent run state.", %{
      "automation_id" => reference(256),
      "run_limit" => integer(1, 20)
    })
  end

  defp propose_automation_tool(capabilities) do
    create =
      object(
        %{
          "action" => const("create"),
          "automation_id" => JSONSchema.nullable(reference(256)),
          "context_channel" => JSONSchema.nullable(reference(256)),
          "delivery_channel" => JSONSchema.nullable(reference(256)),
          "expires_at" => JSONSchema.nullable(timestamp()),
          "hold" => JSONSchema.nullable(text(128)),
          "patch" => open_object(),
          "prompt" => text(12_000),
          "repository" => JSONSchema.nullable(reference(256)),
          "revision" => JSONSchema.nullable(integer(1, 2_147_483_647)),
          "start_tasks" =>
            describe(
              %{"type" => "boolean"},
              "For source_event only: explicitly authorize at most one engineering task per matching input in repository, within the prompt's scope. Only enable when the person requested autonomous fixes. Omitted or false keeps the rule read-only. A writable repository is required."
            ),
          "title" => text(120),
          "trigger" => automation_trigger(capabilities)
        },
        ~w(action patch prompt title trigger)
      )

    mutation =
      object(
        %{
          "action" => enum(~w(update pause resume delete)),
          "automation_id" => reference(256),
          "patch" => open_object(),
          "revision" => integer(1, 2_147_483_647)
        },
        ~w(action automation_id patch revision)
      )

    proposal = %{"oneOf" => [create, mutation]}

    tool("propose_automation", "Offer one atomic set of automation changes for confirmation.", %{
      "proposals" => array(proposal, 1, @maximum_automation_proposals)
    })
  end

  defp request_task_tool do
    tool(
      "request_task",
      "Start authorized engineering work with start=true, or propose work with start=false. Clear human requests need no second confirmation. Autonomous starts require either the matching standing assignment's repository-write grant or operator_context.proactive_fixes true for an incident verification or evidence-backed code fix. Incident offers always require confirmation. Engineering may target any writable repository of this environment. The conversation checkout stays read-only; start=true asks the host to resolve that repository's separate task policy. A target without a writable task policy permits an inert proposal, not execution. Kind defaults to engineering.",
      %{
        "authority_limits" => array(text(500), 1, 20),
        "assignment_ref" =>
          describe(
            JSONSchema.nullable(reference(256)),
            "For a start under a standing assignment, its exact assignment_ref with authority_ceiling repository_write. Omit for an explicit human request or a proactive channel fix. instruction_ref still names the current triggering input's source_event_id."
          ),
        "instruction_ref" =>
          describe(
            reference(256),
            "For start=true, the exact source_event_id of the current human instruction or current input triggering the authorized assignment or proactive channel fix. For a pending proposal, its source instruction or exact open task_offer ref."
          ),
        "kind" => enum(~w(engineering incident)),
        "return_to_incident" =>
          describe(
            %{"type" => "boolean"},
            "For a disposable verification of an incident hypothesis, set true to return the measured result to this investigation. Use with purpose verification. Proactive channels can start this check under their current repository policy."
          ),
        "purpose" =>
          describe(
            enum(~w(implementation verification)),
            "Engineering task purpose. Use verification for a requested test, audit, review or proactive incident experiment: it uses a separate task workspace and the project test services, finishes on evidence without a commit, and never creates a publication candidate. Omitted means implementation, which requires committed changes. This does not expand repository or tool authority."
          ),
        "offer_ref" =>
          describe(
            JSONSchema.nullable(reference(256)),
            "For start=true approving an existing proposal, its exact open task_offer ref. The host starts that saved brief unchanged instead of creating another task. instruction_ref still names the current human approval's source_event_id. Otherwise omit."
          ),
        "prompt" =>
          describe(
            text(12_000),
            "The task brief. Lead with the user-visible problem and the intended outcome, then the proposed change, the scope and what you will check. Name the repository you will edit and any you only read. Do not paste a forensic trace, a function-and-line inventory or an error transcript as the request, and never widen or narrow the requested scope while rewriting it; keep the exact original in source_refs."
          ),
        "repository" =>
          describe(
            JSONSchema.nullable(reference(256)),
            "Configured target: required (non-null) for engineering; null is allowed for incident. It may be any repository of this environment: work.repository_ref or the relevant supplied work.workspace.companions[].name, whichever the task changes. Never substitute generic primary, an unrelated companion, or an unoffered path/GitHub slug. Ask for configuration only if no matching supplied target exists."
          ),
        "repository_source" =>
          describe(
            JSONSchema.nullable(Work.RepositorySource.json_schema()),
            ~s(Optional source inside the task's repository that the new linked work starts from: {"kind":"default"}, {"kind":"branch","name":"<branch>"}, {"kind":"pull_request","number":<n>} or {"kind":"commit","sha":"<full lowercase object id>"}. Null means the configured default branch. It requires a non-null repository, never changes this session's workspace, and never authorizes pushing to the selected branch or pull request.)
          ),
        "source_refs" => array(reference(256), 0, 20),
        "start" =>
          describe(
            %{"type" => "boolean"},
            "Start engineering work now when explicitly requested, covered by an authorized assignment, or verifying an incident hypothesis or addressing its established cause while operator_context.proactive_fixes is true. Use false for a suggestion without that authority or an incident offer. Draft publication follows the configured repository policy; merge and deployment remain separate."
          ),
        "success_checks" => array(text(1_000), 1, 20),
        "title" => text(120)
      },
      ~w(authority_limits instruction_ref prompt repository source_refs success_checks title)
    )
  end

  defp plan_goal_tool do
    tool(
      "plan_goal",
      "Create one durable goal node in an explicit lifecycle stage. stage is planning, implementation or self_review; Workspace setup, Draft PR, CI and Review and merge are host-owned and can never be claimed here. A child goal belongs to its parent's stage. Parent and prerequisite goals must already exist; the frozen repository context permits at most one to three independent working goals, and a parent heading does not consume that limit. Use successor_of to record a new attempt at an already terminal goal in the same stage: the original keeps its result and is never reopened.",
      %{
        "authority" => enum(~w(read_only repository_write governed_operation)),
        "completion_contract" => text(2_000),
        "id" => reference(120),
        "kind" => enum(~w(check engineering operation schedule)),
        "parent_goal_id" => JSONSchema.nullable(reference(120)),
        "prerequisite_goal_ids" => array(reference(120), 0, 20),
        "read_only_repositories" => array(reference(256), 0, 20),
        "requested_outcome" => text(500),
        "required" => %{"type" => "boolean"},
        "stage" => enum(Records.InvestigationPayload.goal_stages()),
        "successor_of" => JSONSchema.nullable(reference(120)),
        "writable_repository" => JSONSchema.nullable(reference(256))
      },
      ~w(authority completion_contract id kind parent_goal_id prerequisite_goal_ids read_only_repositories requested_outcome required stage writable_repository)
    )
  end

  defp update_goal_tool do
    tool(
      "update_goal",
      "Advance one existing goal. Prerequisites must be satisfied before working or completion, and a parent cannot complete while required children remain open. Completing a check reports its evidence: evidence_refs takes the cite_source record refs from this episode that observed the result. An empty list is honest for qualitative review work; a check with an independently observable result needs its receipt, and a completion claim never overrides a failing, missing or stale host check.",
      %{
        "detail" => JSONSchema.nullable(text(2_000)),
        "evidence_refs" => array(reference(256), 0, 12),
        "goal_id" => reference(120),
        "state" => enum(~w(ready working waiting completed blocked excluded cancelled))
      },
      ~w(detail goal_id state)
    )
  end

  defp search_memory_tool do
    tool(
      "search_memory",
      "Search authorized historical memory using words or exact identifiers; an empty query browses by date. Kinds are interleaved so facts cannot hide guidance, conversation history, or a retained case. case returns compact records of finished work with their reviewed reusable procedures; a past fix is advice about what worked once, never proof that this incident has the same cause or permission to repeat it. Follow cursor with the same query/filters; null cursor means exhausted. Times are UTC: after inclusive, before exclusive. source uses original-message time (latest backing message for derived knowledge; confirmation time for confirmed facts/guidance). changed uses content update time, never retrieval time. Expand Slack source references with read_slack_source when exact wording matters. History never proves current health or grants permission.",
      %{
        "cursor" => JSONSchema.nullable(reference(4096)),
        "after" => JSONSchema.nullable(timestamp()),
        "before" => JSONSchema.nullable(timestamp()),
        "time_basis" => enum(~w(source changed)),
        "kinds" => array(enum(~w(guidance fact continuity case)), 1, 4),
        "limit" => integer(1, 20),
        "query" => Map.put(text(1_000), "minLength", 0),
        "scope" => enum(~w(current_channel repository workspace mine global))
      }
    )
  end

  defp propose_memory_tool do
    tool(
      "propose_memory",
      "Offer one durable fact or guidance item for human confirmation.",
      %{
        "expires_at" => JSONSchema.nullable(timestamp()),
        "kind" => enum(~w(guidance fact)),
        "scope" => enum(~w(current_channel repository workspace mine)),
        "subject" => text(120),
        "value" => text(4_000)
      }
    )
  end

  defp propose_preference_tool do
    branch = fn key, values, scopes ->
      properties = %{
        "expires_at" => JSONSchema.nullable(timestamp()),
        "key" => const(key),
        "scope" => enum(scopes),
        "value" => enum(values)
      }

      object(properties, ~w(expires_at key scope value))
    end

    %{
      "description" =>
        "Offer one normalized response preference for human confirmation. Call only when a person explicitly asks to save a preference; never infer a durable preference from ordinary feedback or conversation.",
      "inputSchema" => %{
        "oneOf" => [
          branch.(
            "health_check_depth",
            ~w(quick standard deep),
            ~w(current_channel repository workspace mine)
          ),
          branch.(
            "response_detail",
            ~w(concise standard detailed),
            ~w(current_channel repository workspace mine)
          ),
          branch.(
            "response_location",
            ~w(follow_context prefer_thread prefer_channel),
            ~w(current_channel workspace mine)
          )
        ]
      },
      "name" => "propose_preference"
    }
  end

  defp remember_answer_tool do
    tool(
      "remember_answer",
      "Save the answer to an explicitly reusable request_input question in this episode: the reply's own words for the fact, trimmed, with nothing added. Call only when the authenticated reply actually supplies that fact; an unrelated or ambiguous reply needs clarification. The host verifies the exact answered question, original revision and operator authority, and derives installation-global applicability from the question; a Slack answer is kept only from a public channel, since every conversation recalls it. No second memory confirmation is needed. Existing proposals still use propose_memory. Say remembered only after this tool succeeds; saved facts never grant action authority or prove current health.",
      %{"question_ref" => reference(256), "value" => text(4_000)}
    )
  end

  defp update_conversation_summary_tool do
    tool(
      "update_conversation_summary",
      "Stage a bounded derived situation summary. It becomes durable only if this turn's exact final candidate is accepted.",
      %{"state" => Continuity.ConversationSummaryState.json_schema()}
    )
  end

  defp record_feedback_tool do
    tool(
      "record_feedback",
      "Record one actionable product-feedback item without replacing the reply.",
      %{
        "category" => enum(~w(correctness usefulness ux latency routing other)),
        "details" => JSONSchema.nullable(text(4_000)),
        "response_question" => JSONSchema.nullable(text(2_000)),
        "sentiment" => enum(~w(negative suggestion positive)),
        "summary" => text(1_000),
        "target_message_ref" => JSONSchema.nullable(reference(256))
      }
    )
  end

  defp automation_trigger(capabilities) do
    trigger_types =
      if :schedules in capabilities, do: ~w(time source_event), else: ["source_event"]

    %{
      "additionalProperties" => true,
      "properties" => %{
        "at" => timestamp(),
        "day" => integer(1, 31),
        "every_seconds" => integer(300, 31_536_000),
        "filter" =>
          describe(
            open_object(),
            "Exact recursive subset of the observed input.content payload. Read a real matching event to choose stable fields. This is not a text search or query language; an empty filter matches every event from this input adapter in the bound channel."
          ),
        "recurrence" =>
          describe(
            enum(Schedules.ScheduleRecurrence.kinds()),
            "daily runs every day and weekdays runs Monday to Friday, both at time; weekly runs on one weekday at time. For any other set of days, propose one weekly schedule per day."
          ),
        "source_kind" =>
          describe(
            enum(@source_kinds),
            "Exact input envelope source.kind, not a vendor mentioned inside it. Terraform and Grafana notifications posted to Slack use slack. Derive the filter from an observed event, not its vendor name."
          ),
        "starts_at" => JSONSchema.nullable(timestamp()),
        "time" => text(32),
        "timezone" => text(128),
        "type" => enum(trigger_types),
        "weekday" => enum(~w(monday tuesday wednesday thursday friday saturday sunday))
      },
      "required" => ["type"],
      "type" => "object"
    }
  end

  defp tool(name, description, properties, required \\ nil) do
    %{
      "description" => description,
      "inputSchema" => object(properties, required || Map.keys(properties)),
      "name" => name
    }
  end

  defp object(properties, required) do
    %{
      "additionalProperties" => false,
      "properties" => properties,
      "required" => Enum.sort(required),
      "type" => "object"
    }
  end

  defp array(items, minimum, maximum) do
    %{
      "items" => items,
      "maxItems" => maximum,
      "minItems" => minimum,
      "type" => "array",
      "uniqueItems" => true
    }
  end

  defp enum(values), do: %{"enum" => values, "type" => "string"}
  defp const(value), do: %{"const" => value, "type" => "string"}

  defp integer(minimum, maximum),
    do: %{"maximum" => maximum, "minimum" => minimum, "type" => "integer"}

  defp reference(maximum),
    do: %{
      "maxLength" => maximum,
      "minLength" => 1,
      "pattern" => "^[A-Za-z0-9_.:-]+$",
      "type" => "string"
    }

  # Where an observation came from, as the model has it: a URL, a file path, a
  # pack (`gcp-monitoring@0.3.9`), an Emisar run or a Slack message ref. The
  # ref pattern above refused every URL, and four well-formed citations (an
  # Emisar run, a pack catalog, a file on GitHub, a pinned pack) were lost on
  # 2026-09-27/28, each read on the Timeline as "Failed". Up to the 500
  # characters the evidence record keeps as its source's name.
  defp source(maximum),
    do: %{"maxLength" => maximum, "minLength" => 1, "pattern" => "^\\S+$", "type" => "string"}

  defp text(maximum), do: %{"maxLength" => maximum, "minLength" => 1, "type" => "string"}
  defp timestamp, do: %{"format" => "date-time", "type" => "string"}
  defp open_object, do: %{"additionalProperties" => true, "type" => "object"}
  defp describe(schema, description), do: Map.put(schema, "description", description)
end
