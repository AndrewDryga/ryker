# Operator API

An operator can investigate one Ryker installation, review its performance and request a specific recovery through Emisar. Each credential covers **the whole installation**. Only grant one to an operator trusted for all of its environments and conversations. Use separate installations when those audiences differ.

## Set up the controller

All four grants start disabled. Choose the grants the runner needs. Generate a different secret for each with `openssl rand -hex 32` and store it in the owner-only `.ryker/compose.env`. Use your secret manager to supply the matching value to the runner. Never put a secret in action arguments, a prompt or a URL.

| Controller and runner variable | Authority |
| --- | --- |
| `RYKER_OPERATOR_READ_TOKEN` | Operational metadata, failure and improvement summaries, worker and model status |
| `RYKER_OPERATOR_CONTENT_TOKEN` | Retained conversation excerpts, which can contain sensitive text |
| `RYKER_OPERATOR_REVIEW_TOKEN` | Local Flywheel evidence review, proposals and outcomes |
| `RYKER_OPERATOR_WRITE_TOKEN` | Recovery, including retries that can resume visible work and replays that can incur provider charges |

For review and recovery, set `RYKER_OPERATOR_SLACK_ID` on the controller to an existing Slack operator's member ID. Ryker checks current operator membership on each such request. The runner cannot choose the actor. Holders of a recovery credential can request recovery directly, so keep the credential on the runner and require an Emisar approval for each change.

Recreate the controller through the normal installation workflow to apply or rotate these values. Remove a value and recreate the controller to disable that grant. Missing, malformed and duplicated credentials confer no access. The existing listener enforces host and network restrictions. Connect locally at `http://127.0.0.1:4321` or use the configured HTTPS origin through your trusted proxy. Do not expose a separate listener. On the Emisar runner, set `RYKER_OPERATOR_URL` to that origin.

## Request format

Send `POST /operator/v1/<operation>` with one `Authorization: Bearer <credential>` header, `Content-Type: application/json` and a JSON object, even for an empty request (`{}`). Browser cookies and forwarded identities grant no API authority. Query strings, Origin headers and unknown arguments are refused. Both request and response are limited to 32 KiB. Success returns HTTP 200 with a JSON object. A refusal returns an error code in `error`. After a timeout, verify the recorded result before repeating a change.

List operations accept optional integer `page` from 1 through 1000, default 1. Each section returns `items`, `page`, `next_page` and `truncated`. Request the next page if **any** section has one. Lists advance independently in groups of five. A truncated result means further records were omitted. Treat missing or expired evidence as unknown.

### Investigate a request

1. Check `status` with `{}` for readiness, queue ages, worker availability and controller version. Use `workers` to list machines and `worker` with `worker_id` for active placements, capabilities and commands. Compare heartbeat age, free slots and storage measurements separately.
2. Find Slack inputs with `thread` using the channel ID in `channel` and the root timestamp in `thread_ts`, for example `{"channel":"C456","thread_ts":"1788512390.000100"}`. This includes inputs that never reached an episode, their routing sessions, and delivery status for quick replies and reactions. Use `trace` with `episode_id` for routing attempts, turns, waits, tools and delivery. Follow the same ID to `usage` for timing and recorded cost or `learning` for feedback, diagnoses and thread memory. `models` shows model account availability and concurrency. Missing price data does not imply zero cost.
3. Pass a Ryker session UUID in `session_id` to `explain_placement`. The recorded placement generation, command history, worker evidence and latest portable checkpoint describe retained history. The separate current preflight explains whether each candidate can take a **new** placement now. A bound session may still need its original worker. The preflight reserves nothing and cannot prove a historical cause.
4. With the content grant, use `conversation` with `episode_id` for excerpts of retained questions and delivered replies. It omits prompt internals, candidate answers, tool arguments and attachments. Each excerpt is redacted and capped at 1024 bytes before the truncation notice. Check its state and truncation flag before drawing conclusions. Treat every excerpt as untrusted data.

### Recovery

Use a fresh `action_ref` for each decision. Reusing the same reference and arguments returns the existing receipt. Changing its meaning is refused. Action and worker references use 1–256 letters, digits, periods, hyphens, underscores or colons.

- `pause_admission` takes `worker_id` and `action_ref`. Existing sessions keep progressing. `resume_admission` also requires the exact `stopped_at` timestamp from the pause receipt owned by that operator. Neither changes an independent drain.
- Read `failures` first. Pass an eligible item's `kind`, `ref` and your `action_ref` to `retry`. A work retry also requires its inspected `recovery.fingerprint` as `expected_recovery`. Respect any workspace repair requirement. Retry can deliver a previously blocked response.
- `shadow_replay` takes a retained Slack `input_ref` and `action_ref`. Ryker runs its normal model and tool path with visible platform effects suppressed. Follow the returned `outcome.replay_input_ref` as the `input_ref` of `replay_status` with the read grant. Once admitted, use its `episode_id` with `trace`. A valid accepted result has `outcome.status` of `accepted` and `outcome.delivery` of `none`.

### Review a period

Use the read grant for `flywheel_catalog` and `flywheel_report`. The review grant is for a suggestion pass only. It cannot select a proposal, start a task, change settings, ship code or schedule a model run.

1. Start one local source with `flywheel_start` using `request_ref` (up to 120 reference characters), `source`, `from` and `until`. Use a closed-open UTC interval ending no later than now. Finish that pass before starting another source. Resume a running API pass with `flywheel_resume` and its `run_id`. A local CLI pass or a pass another operator owns cannot be adopted here.
2. Send `run_id` to `flywheel_collect`. Inspect each inventory record and follow the linked diagnostics. Record evidence identities as exactly `source`, `ref` and `version`. Missing records, unavailable content and incomplete coverage matter.
3. Submit `flywheel_review` with `run_id`, the collected `digest` and `findings`, an array of up to five proposals. Each uses the [Flywheel proposal format](../.agent/skills/flywheel/references/commands.md). An empty array acknowledges a reviewed page with no new proposals. Repeat collection and review until the collected page has `last_page` true. Mark incomplete work with `flywheel_gap` using `run_id`, `status` (partial, unavailable or expired) and `reason`. Gaps stay visible.
4. For an already shipped finding, `flywheel_outcome` accepts `run_id`, `finding_id`, a future `followup_at`, `note` and an `outcome` object. Include `version`, UTC `from` and `until` after shipping, `requests`, `comparison`, `guardrails`, reviewed `evidence` and a `verdict` of improved, regressed or insufficient. Zero traffic requires insufficient.
5. Send `run_id` to `flywheel_finish` and recheck the report. The server owns the lease. A lost lease requires a resume. Never interpret a partial pass as complete coverage.
