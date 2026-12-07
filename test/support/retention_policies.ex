defmodule Ryker.RetentionPolicies do
  @moduledoc """
  Reviewable retention ownership for every PostgreSQL table Ryker creates.

  A schema-coverage test (`Ryker.Retention.PolicyTest`) compares this list
  with the migrated database. New tables therefore cannot silently become
  permanent merely because a pruning query was forgotten. Only tests read it,
  so it lives with them; the pruning itself is `Ryker.Retention.Data`'s.
  """

  @type class ::
          :operational
          | :conversation_memory
          | :closed_work
          | :episode_history
          | :audit
          | :cascade
          | :kept
          | :routing_examples
          | :work_examples
  @type policy :: %{class: class(), table: String.t(), why: String.t()}

  @policies [
    %{
      table: "flywheel_runs",
      class: :kept,
      why:
        "operator processing coverage and interruption custody; no source bodies, preserved so a later pass cannot forget a gap"
    },
    %{
      table: "flywheel_receipts",
      class: :kept,
      why:
        "source record identities and versions only; preserve analyzed coverage independently of source retention and human ratings"
    },
    %{
      table: "flywheel_findings",
      class: :kept,
      why:
        "operator engineering proposals, decisions, task links and outcome history; pseudonymized technical descriptions rather than copies of private source content"
    },
    %{
      table: "installation_settings",
      class: :kept,
      why:
        "the single installation identity and monotonic settings revision; every lease owner, global fact and custody pin is keyed under it"
    },
    %{
      table: "settings_edits",
      class: :audit,
      why:
        "actor, domain and content fingerprints of settings saves expire at the audit horizon; current values and revisions live in their domain rows"
    },
    %{
      table: "retention_settings",
      class: :kept,
      why: "current retention horizons; cleanup reads them, never expires them"
    },
    %{
      table: "slack_settings",
      class: :kept,
      why: "verified Slack identity, desired enabled state, operators and incident invitees"
    },
    %{
      table: "github_settings",
      class: :kept,
      why: "verified GitHub App identity and desired enabled state"
    },
    %{
      table: "github_binding_settings",
      class: :kept,
      why:
        "exact verified installation, repository and actor identities for one connected repository"
    },
    %{
      table: "github_repository_events",
      class: :operational,
      why:
        "authenticated webhook delivery identity, quiet-routing disposition and connection lag evidence"
    },
    %{
      table: "github_delivery_cursors",
      class: :kept,
      why: "where the delivery poller stopped reading an App's deliveries, one row per App"
    },
    %{
      table: "github_issue_workflows",
      class: :kept,
      why:
        "one issue's current plan, request revision and reconciled comment receipt; preserved with its saved plan history so an old action cannot become current again"
    },
    %{
      table: "github_issue_plans",
      class: :kept,
      why:
        "saved user-reviewable plan versions, inspected commit and frozen issue content; these are durable documents, independent of transient Work and ingress retention"
    },
    %{
      table: "github_issue_requests",
      class: :kept,
      why:
        "exact approved plan or issue snapshot, actor and saved outcome; retained with plan history and request deduplication so pruning cannot authorize the same action twice"
    },
    %{
      table: "github_issue_triage_reads",
      class: :cascade,
      why:
        "bounded frozen related-issue evidence belongs to its saved triage request through a cascading foreign key; later GitHub edits never rewrite the evidence behind its outcome"
    },
    %{
      table: "github_issue_indexes",
      class: :kept,
      why:
        "repository-scoped refresh lease and backfill cursor; retained across restarts and disabled triage so historical issues do not restart automatic work"
    },
    %{
      table: "github_indexed_issues",
      class: :cascade,
      why:
        "current search documents, embeddings and last-triaged fingerprints belong to their repository index; fresh reads replace documents or remove unavailable issues, and the index foreign key cascades deletion"
    },
    %{
      table: "github_ci_repairs",
      class: :kept,
      why:
        "per-pull-request generation, spent repair budget, current observation and comment custody; retention must never grant another automatic attempt"
    },
    %{
      table: "github_ci_repair_rounds",
      class: :kept,
      why:
        "immutable head, CI evidence and outcome for each spent repair attempt; retained with the repair ledger after ingress and execution history expire"
    },
    %{
      table: "browser_test_reports",
      class: :cascade,
      why:
        "bounded visual-test observations and revision evidence belong to their Work turn and leave through its cascading foreign key at the audit horizon; image bytes follow artifact retention separately"
    },
    %{
      table: "publication_settings",
      class: :kept,
      why: "publication identity and desired state; existing branch namespaces depend on it"
    },
    %{
      table: "integration_credentials",
      class: :kept,
      why:
        "encrypted integration credentials and their verification status; values remain unreadable without the deployment root key"
    },
    %{
      table: "integration_credential_events",
      class: :audit,
      why:
        "content-free credential create, replace, verify and delete receipts expire at the audit horizon"
    },
    %{
      table: "emisar_connection_settings",
      class: :kept,
      why: "verified named Emisar account identities, endpoints and desired monitoring state"
    },
    %{
      table: "report_settings",
      class: :kept,
      why:
        "whether the weekly report posts, where, on which day and at which local time; each week it was sent for is kept in weekly_reports"
    },
    %{
      table: "learning_settings",
      class: :kept,
      why: "background learning choice; disabling pauses starts without touching budgets"
    },
    %{
      table: "work_settings",
      class: :kept,
      why: "the enrolled worker workspace Work is placed on; losing it strands placement"
    },
    %{
      table: "repository_settings",
      class: :kept,
      why: "connected repositories, display metadata and base branch"
    },
    %{
      table: "removed_repository_names",
      class: :kept,
      why:
        "the GitHub name of each removed repository, so the requests, usage and knowledge that keep its ref still read owner/repo"
    },
    %{
      table: "environment_settings",
      class: :kept,
      why:
        "named environments channels, Chat and webhook sources select, their Emisar account and the default"
    },
    %{
      table: "environment_repository_settings",
      class: :kept,
      why:
        "each environment's repositories, whether its work may change each, and the default, the one it changes unless it picks another"
    },
    %{
      table: "policy_bindings",
      class: :kept,
      why: "historical local-policy settings; retained as history, never execution authority"
    },
    %{
      table: "webhook_source_settings",
      class: :kept,
      why: "inbound source presets, mappings, secret references and destinations"
    },
    %{
      table: "pricing_rates",
      class: :kept,
      why:
        "versioned estimate rates; historical estimates resolve against the rate effective at the time"
    },
    %{
      table: "model_instruction_settings",
      class: :kept,
      why:
        "current explicit operator settings and monotonic scope revisions; clearing removes text without resetting edit custody"
    },
    %{
      table: "model_instruction_edits",
      class: :audit,
      why:
        "actor and revision fingerprints expire at the audit horizon; no historical instruction text is duplicated here"
    },
    %{
      table: "conversation_learning_batches",
      class: :kept,
      why:
        "Learning.Batches retains content-free start budgets, retry decisions and scope fences so pruning or restart cannot buy new model execution"
    },
    %{
      table: "control_plane_conversations",
      class: :kept,
      why:
        "each Chat conversation's chosen environment: a current setting without message content, read for every new message in that conversation"
    },
    %{
      table: "console_sign_in_links",
      class: :operational,
      why:
        "a link that signs one person in to the console once, kept as its token's digest; it leaves when it expires, used or not"
    },
    %{
      table: "console_sessions",
      class: :operational,
      why:
        "a browser signed in to the console, kept as its cookie token's digest; it leaves 30 days after its last use, or when it signs out"
    },
    %{
      table: "control_plane_people",
      class: :kept,
      why:
        "each person Tailscale Serve or Cloudflare Access named: their login and the name it last gave, one row per person, so pages name them on what they sent or changed"
    },
    %{
      table: "conversation_learning_inputs",
      class: :cascade,
      why:
        "exclusive input assignment belongs to its Inbox source and learning batch; their foreign keys cascade deletion, while prompt expiry must not permit reprocessing"
    },
    %{
      table: "conversation_learning_runs",
      class: :conversation_memory,
      why:
        "learning prompts and results expire with inherited sources; batch outcome receipts remain"
    },
    %{
      table: "conversation_knowledge",
      class: :conversation_memory,
      why:
        "derived topic text expires with its oldest source; compact topic/version receipts remain"
    },
    %{
      table: "conversation_knowledge_sources",
      class: :conversation_memory,
      why: "source text copies expire by generation; revision fences prevent replay resurrection"
    },
    %{
      table: "conversation_knowledge_revisions",
      class: :conversation_memory,
      why:
        "historical derived text expires with its supporting source generation; audit identities remain"
    },
    %{
      table: "conversation_observations",
      class: :conversation_memory,
      why: "source-linked notes expire at the memory horizon; monotonic revision receipts remain"
    },
    %{
      table: "slack_session_stop_notices",
      class: :operational,
      why:
        "Retry queued stop confirmations within operational retention. Admission keeps the decision."
    },
    %{
      table: "slack_thread_status_receipts",
      class: :operational,
      why: "actual Slack status acknowledgments expire at the operational horizon"
    },
    %{
      table: "admission_attempts",
      class: :operational,
      why:
        "classifier artifacts expire with source custody; compact attempts cascade with ingress"
    },
    %{
      table: "answer_feedback",
      class: :operational,
      why:
        "how people took Ryker's answers (reactions, edits, asking again, routing's read of their next message, reviews) expires at the operational horizon, or with its request when that goes first"
    },
    %{
      table: "improvement_candidates",
      class: :operational,
      why:
        "requests people were unhappy with, with Ryker's diagnosis and a person's decision, expire at the operational horizon after their last change; an accepted case is training data, kept for the routing examples window while those are kept; forgetting a message, topic or channel it quotes erases its words at once"
    },
    %{
      table: "improvement_analysis_runs",
      class: :cascade,
      why:
        "each self-analysis turn's exact prompt and answer leave with their candidate; their words are erased at the operational horizon once the turn has stopped, and at once when a person forgets what they quote"
    },
    %{
      table: "repository_knowledge",
      class: :kept,
      why:
        "one row per repository: when its RYKER.md is next checked, and the last document Ryker wrote from it, which Work is briefed with; it is the refresh schedule and the repository's knowledge"
    },
    %{
      table: "work_completion_reviews",
      class: :cascade,
      why:
        "completion review words expire with their parent Work turn once the reviewer has stopped and its session is discarded; compact receipts leave with the turn at the audit horizon"
    },
    %{
      table: "repository_knowledge_runs",
      class: :operational,
      why:
        "each model turn that read a repository, with its prompt and answer; a stopped one leaves at the operational horizon once its session is gone, except the one that wrote the current RYKER.md"
    },
    %{
      table: "weekly_report_reviews",
      class: :operational,
      why:
        "weekly advisory prompts and recommendations are erased when a source expires or is forgotten; compact custody remains until the remote run stopped, its session was cleaned up and dependent reports expired"
    },
    %{
      table: "weekly_reports",
      class: :operational,
      why:
        "each week's report and each preview sent from Settings, its channel and its post's delivery custody; one delivered or blocked leaves at the operational horizon, and never within two weeks of its send time, so no week is posted twice"
    },
    %{
      table: "local_routing_comparisons",
      class: :operational,
      why:
        "the local routing model's answer to one routing prompt and how it compared; it leaves with its message's bodies, and at once when a person forgets a message, topic or channel its prompt quotes"
    },
    %{
      table: "conversation_rollups",
      class: :conversation_memory,
      why: "bounded derived continuity retained after source-summary compaction"
    },
    %{
      table: "conversation_summaries",
      class: :conversation_memory,
      why: "latest typed derived situation for one exact conversation"
    },
    %{
      table: "conversation_summary_drafts",
      class: :operational,
      why: "turn-scoped summary staged until validated result acceptance"
    },
    %{
      table: "coop_model_buckets",
      class: :audit,
      why:
        "durable principal concurrency policy and provider cooldown shared by all account aliases"
    },
    %{
      table: "coop_model_import_receipts",
      class: :audit,
      why:
        "the spent delivery ID prevents a pasted bundle from restoring access after account removal"
    },
    %{
      table: "coop_model_permits",
      class: :operational,
      why:
        "release proof permits retention pruning, unresolved upstream holds keep their capacity reservation"
    },
    %{
      table: "coop_model_runs",
      class: :cascade,
      why: "run identity and credential grant audit belong to the exact session and placement"
    },
    %{
      table: "operator_fleet_jobs",
      class: :audit,
      why:
        "request fingerprint prevents replay from starting a second paid job after episode retention"
    },
    %{
      table: "coop_session_placements",
      class: :audit,
      why: "immutable worker placement and authority generation for one Coop session"
    },
    %{
      table: "coop_worker_certificates",
      class: :audit,
      why: "issued, rotated, expired, and revoked worker transport identities"
    },
    %{
      table: "coop_worker_commands",
      class: :operational,
      why: "bounded idempotent worker command and result journal"
    },
    %{
      table: "coop_worker_enrollment_tokens",
      class: :operational,
      why: "short-lived single-use bootstrap secret digest and consumption receipt"
    },
    %{
      table: "coop_worker_events",
      class: :operational,
      why: "ordered remote session event staging before local projection"
    },
    %{
      table: "coop_worker_output_transfers",
      class: :cascade,
      why: "temporary verified output bytes owned by one worker command"
    },
    %{
      table: "coop_worker_review_patch_transfers",
      class: :cascade,
      why: "temporary verified review patch owned by one worker command"
    },
    %{
      table: "coop_session_evidence",
      class: :episode_history,
      why:
        "worker-exported network and bound-task snapshots for one session; the bodies expire with that episode's history and are never rebuilt from a later capture"
    },
    %{
      table: "coop_worker_workspace_checkpoints",
      class: :cascade,
      why: "encrypted portable workspace snapshot owned by one completed worker command"
    },
    %{
      table: "coop_workers",
      class: :kept,
      why: "current operator-authorized worker and certificate registry"
    },
    %{
      table: "delivery_routing_responses",
      class: :operational,
      why: "one reaction or quick reply routing sent without Work, and its transport receipt"
    },
    %{
      table: "delivery_routing_question_receipts",
      class: :kept,
      why:
        "scoped content-free platform message identities prevent provider rereads from resurrecting withdrawn question prose after its input and history are pruned; no question, requester or source ancestry is retained"
    },
    %{
      table: "emisar_approval_messages",
      class: :cascade,
      why:
        "Independent review-message receipt and frozen route leave with the asking Work turn at the audit horizon; approval execution remains owned by its watch."
    },
    %{
      table: "episode_emisar_approvals",
      class: :episode_history,
      why: "governed action state retained with the episode that requested it"
    },
    %{
      table: "episode_routing_digests",
      class: :cascade,
      why:
        "the derived routing summary of one episode's retained inputs; it cascades with the episode row and is rebuilt from the ledger on the next admission"
    },
    %{
      table: "episode_input_origins",
      class: :cascade,
      why:
        "per-message origin projection of admitted-input events; deleted with the episode's events at the history horizon and with the episode row, and rebuilt from the ledger"
    },
    %{
      table: "episode_case_records",
      class: :kept,
      why:
        "the compact record of finished work: problem, evidence-backed cause, attempted actions, outcome and links, captured before the raw episode is reclaimed and expiring only by explicit deletion"
    },
    %{
      table: "episode_correlation_claims",
      class: :cascade,
      why:
        "trusted occurrence identities owned by one episode; they cascade with the episode row and are never rebuilt from prose"
    },
    %{
      table: "episode_kernel_episodes",
      class: :episode_history,
      why: "the durable aggregate and its routing identity"
    },
    %{
      table: "episode_kernel_events",
      class: :cascade,
      why: "the indivisible event stream of one episode"
    },
    %{
      table: "episode_operator_reviews",
      class: :audit,
      why: "append-only local acknowledgement of one exact terminal episode version"
    },
    %{
      table: "episode_publication_followups",
      class: :cascade,
      why: "monitoring state owned by one publication"
    },
    %{
      table: "episode_publication_lifecycle_events",
      class: :cascade,
      why: "publication history owned by one publication"
    },
    %{
      table: "episode_event_subscriptions",
      class: :episode_history,
      why: "webhook cursor, polling fallback, and resolution for an episode wait"
    },
    %{
      table: "episode_publications",
      class: :episode_history,
      why: "review and publication evidence attached to an episode"
    },
    %{
      table: "github_push_offers",
      class: :cascade,
      why:
        "the PR question and maintainer decision expire with the publication that owns the commit"
    },
    %{
      table: "episode_schedule_occurrences",
      class: :episode_history,
      why: "the account of each durable schedule firing"
    },
    %{
      table: "episode_schedules",
      class: :episode_history,
      why:
        "operator-confirmed recurring work; a finished schedule with no occurrence left goes at the history horizon"
    },
    %{
      table: "memory_review_receipts",
      class: :cascade,
      why: "review and undo receipts follow their original finding or learned topic"
    },
    %{
      table: "finding_reviews",
      class: :cascade,
      why: "filing and grouping history belongs to its original investigation finding"
    },
    %{
      table: "episode_state_record_responses",
      class: :cascade,
      why: "an answer owned by one episode state record"
    },
    %{
      table: "episode_state_records",
      class: :episode_history,
      why: "goals, evidence, waits, findings, and offers in the episode trace"
    },
    %{
      table: "episode_work_activity",
      class: :episode_history,
      why:
        "replay identity follows episode history; tool and progress bodies expire with operational input or turn custody"
    },
    %{
      table: "episode_work_sessions",
      class: :audit,
      why:
        "immutable Coop authority binding and cleanup receipt; a Work session goes with its episode at the audit horizon, and a discarded routing, learning, analysis or knowledge session at the operational horizon"
    },
    %{
      table: "episode_work_state_tool_calls",
      class: :operational,
      why:
        "the arguments and error of each state-tool call as Ryker received and answered it; deleted when the turn's bodies expire"
    },
    %{
      table: "episode_work_knowledge_exposures",
      class: :cascade,
      why: "content-free revocation fences for knowledge disclosed to one native session"
    },
    %{
      table: "episode_work_source_exposures",
      class: :cascade,
      why: "content-free source receipts for memory disclosed to one native session"
    },
    %{
      table: "episode_work_turns",
      class: :episode_history,
      why:
        "logical turn history whose large transport bodies expire earlier; the recorded input selection and its selection ledger are content-free counts and identities that survive body pruning"
    },
    %{
      table: "execution_usage",
      class: :kept,
      why: "compact content-free execution accounting must survive operational artifact deletion"
    },
    %{
      table: "ingress_inbox_entries",
      class: :operational,
      why:
        "normalized source transport and classifier custody; the raw source envelope is a body and is pruned with the content"
    },
    %{
      table: "ingress_input_artifact_references",
      class: :cascade,
      why: "input-artifact ownership released when the normalized source body is pruned"
    },
    %{
      table: "input_artifacts",
      class: :operational,
      why: "authenticated downloaded attachment bytes"
    },
    %{
      table: "input_custody_transitions",
      class: :cascade,
      why: "append-only queue history owned by one retained ingress input"
    },
    %{
      table: "memory_review_items",
      class: :audit,
      why: "operator keep edit merge forget and dismiss decisions over bounded memory"
    },
    %{
      table: "operational_memory_entries",
      class: :conversation_memory,
      why: "bounded confirmed memory; active answer-confirmed global facts survive transcript TTL"
    },
    %{
      table: "operator_behaviors",
      class: :episode_history,
      why:
        "operator-confirmed preference, guidance, or standing authority, kept while in force; one that ended keeps only a digest of its words and goes at the history horizon"
    },
    %{
      table: "person_fact_withdrawals",
      class: :kept,
      why:
        "content-free person cutoffs and withdrawn source identities, kept independently of current facts so retention and later learning never let old inputs undo forgetting"
    },
    %{
      table: "person_facts",
      class: :kept,
      why:
        "what people said about themselves (a birthday, the name they go by), kept until they take it back, edit or delete the message, its channel goes, or an operator forgets them on Memory; a forgotten one keeps no words"
    },
    %{
      table: "platform_actions",
      class: :episode_history,
      why: "host-authorized Slack or GitHub action intent and exact provider receipt"
    },
    %{
      table: "ryker_runtime_progress",
      class: :kept,
      why: "one bounded payload-free current scheduler heartbeat per runtime lane"
    },
    %{
      table: "failure_dismissals",
      class: :audit,
      why:
        "a person's choice to leave a failure as it is, kept to the audit horizon; a failure still failing the same way then shows once more"
    },
    %{
      table: "ryker_operator_actions",
      class: :audit,
      why: "idempotent privileged retry and replay decision ledger"
    },
    %{
      table: "retention_operator_actions",
      class: :audit,
      why: "local operator recovery and unmerged-discard decision ledger"
    },
    %{
      table: "routing_examples",
      class: :routing_examples,
      why:
        "redacted copies of routing decisions kept for training, only while a person keeps them on, for their own window counted from the decision; a forgotten one keeps only its identity until then"
    },
    %{
      table: "routing_example_feedback",
      class: :cascade,
      why:
        "copies of the feedback about a routing example's request (its kind, value, category and time; never who gave it or a note's words) leave with their example, and at once when a person's forgetting empties it"
    },
    %{
      table: "work_examples",
      class: :work_examples,
      why:
        "redacted copies of settled Work turns kept for training, only while a person keeps them on, for their own window counted from when the turn settled; a forgotten one keeps only its identity until then"
    },
    %{
      table: "work_example_feedback",
      class: :cascade,
      why:
        "copies of the feedback about a work example's request (its kind, value, category and time; never who gave it or a note's words) leave with their example, and at once when a person's forgetting empties it"
    },
    %{
      table: "schema_migrations",
      class: :kept,
      why: "Ecto migration ledger required to open and upgrade the database"
    },
    %{
      table: "slack_channel_configurations",
      class: :kept,
      why: "saved operator channel configuration"
    },
    %{
      table: "slack_channel_membership_events",
      class: :audit,
      why: "membership transition ledger"
    },
    %{
      table: "slack_channel_memberships",
      class: :kept,
      why: "current bounded workspace membership projection"
    },
    %{
      table: "slack_channel_setting_audit",
      class: :audit,
      why: "operator-facing configuration decision ledger"
    },
    %{
      table: "slack_configuration_actions",
      class: :cascade,
      why: "actions owned by one temporary configuration session"
    },
    %{
      table: "slack_configuration_sessions",
      class: :operational,
      why: "temporary App Home and channel setup conversation"
    },
    %{
      table: "slack_incident_room_lifecycle_events",
      class: :cascade,
      why: "platform lifecycle owned by one incident room"
    },
    %{
      table: "slack_incident_rooms",
      class: :closed_work,
      why: "closed incident collaboration surface"
    },
    %{
      table: "slack_interaction_audit",
      class: :audit,
      why: "denied controls and stale-message repaint custody"
    },
    %{
      table: "slack_source_audits",
      class: :audit,
      why: "zero-copy Slack source invocation metadata without returned source bodies"
    },
    %{
      table: "slack_task_cards",
      class: :closed_work,
      why: "presentation projection for a task episode"
    },
    %{
      table: "github_processing_reactions",
      class: :kept,
      why:
        "only active or unresolved App reaction custody; the reconciler deletes settled absent rows, and pending cleanup must survive history retention"
    },
    %{
      table: "slack_thread_statuses",
      class: :operational,
      why: "current generation-fenced Slack status intent, retry, and delivery receipt"
    },
    %{
      table: "standing_assignment_runs",
      class: :episode_history,
      why: "the account and dedupe receipt of one assignment firing"
    },
    %{
      table: "standing_rule_inventories",
      class: :episode_history,
      why:
        "the complete standing-rule inventory and verdicts recorded when one input processed; it expires with that input's history and is never rebuilt from today's rules"
    },
    %{
      table: "work_candidate_responses",
      class: :operational,
      why:
        "exact attempt bodies expire with their owning turn; compact receipts cascade with turn history"
    },
    %{
      table: "work_input_artifact_references",
      class: :cascade,
      why: "input-artifact ownership released with the frozen Work transport body"
    },
    %{
      table: "work_output_artifacts",
      class: :operational,
      why: "generated bytes owned by one logical work turn"
    }
  ]

  @spec all() :: [policy()]
  def all, do: @policies

  @spec fetch(String.t()) :: {:ok, policy()} | :error
  def fetch(table) do
    case Enum.find(@policies, &(&1.table == table)) do
      nil -> :error
      policy -> {:ok, policy}
    end
  end
end
