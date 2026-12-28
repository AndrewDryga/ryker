# Elixir ingress and admission

This is Ryker's admission boundary. It accepts a bounded event from a
trusted adapter, stores it before reasoning, asks Coop for one generic model decision, validates that
decision, and commits it with the episode transition in PostgreSQL.

Slack, GitHub, and authenticated webhooks are adapters over the same input contract. Tagged webhook
transforms derive trusted Grafana or configured mapped-JSON identity and bounded fields; generic
admission and the model remain provider-neutral and interpret only the resulting content.

The module composes with the optional Slack Socket Mode, GitHub App, and universal-webhook runtimes.
Each adapter starts only when its strict trusted runtime configuration is present; deployment and live
acceptance remain separate evidence from implementation.

## Trusted envelope

Every adapter produces `Ryker.Ingress.Input` with:

- source and event identity;
- actor identity and source capabilities;
- a host-owned delivery destination;
- occurrence time and revision; and
- arbitrary bounded JSON content.

Content cannot select a channel, thread, episode, model, job settings, or authority. The exact derived
episode command is validated before the input can enter the inbox.

The Slack adapter binds a top-level message to its own thread and preserves an existing reply thread.
The GitHub adapter binds signed issue comments, pull-request reviews, inline review comments, and
issue/pull-request lifecycle events to one configured repository and their exact discussion thread.
It offers GitHub's native reaction set only for live comment types that GitHub can react to.
Every webhook binds the event to the destination in trusted route configuration.

## Universal webhook

The optional listener exposes:

```text
POST /v1/hooks/<configured-route>
Content-Type: application/json or application/*+json
x-responder-event-id: <required unique occurrence ID>
x-responder-item-id: <optional stable item ID shared by revisions; defaults to event ID>
x-responder-event-type: <optional hint>
x-responder-occurred-at: <optional UTC ISO-8601 timestamp>
x-responder-revision: <optional positive integer, default 1>
```

The body may be any JSON value: object, array, string, number, boolean, or null. A `202` response means
the exact input is durably queued; it does not claim that model work has finished. An exact retry
returns the original receipt. Reusing the event identity with different data returns `409`.

`adapter_kind: universal` uses that header contract unchanged. `adapter_kind: grafana` accepts an
authenticated batch of 1–500 Grafana alerts and derives stable alert-cycle and occurrence identities.
`adapter_kind: mapped_json` selects only configured bounded object paths and derives one alert. The
specialized transforms do not require Ryker metadata headers because their authenticated bodies
own source identity; an HMAC request signs those absent header values as empty strings. A Grafana
batch is recorded atomically. The complete configuration and mapping contract is documented in
[`webhooks.md`](webhooks.md).

Routes are explicit settings. Each source owns its own credential reference, destination and
environment, whose repositories its work uses; the payload limit and clock-skew limit are code defaults. The payload cannot
override any of them. The listener defaults to loopback and starts only when at least one webhook
source is enabled.

A configured direct conversation can be the trusted destination for a loopback/manual route by using
`transport: control_plane` and the same exact `control-plane:lab:<uuid>` value for both
`conversation_ref` and `thread_ref`. This exercises webhook ingestion, admission, Work, and local
delivery without posting test traffic to Slack. Arbitrary payload fields still cannot select the conversation,
policy, repository, or any other authority; those remain route configuration.

The settings owner publishes the assembled runtime under these application keys; a test can put the
same shape directly:

```elixir
config :ryker, :admission,
  # The outbound fleet client assembly built for the selected worker workspace;
  # a test passes a fake adapter and client in the same two fields.
  api: Ryker.CoopFleet.Client,
  client: fleet_client,
  policy: "admission-read-only",
  worker_ref: "ryker:admission:local"

config :ryker, :webhooks,
  ip: {127, 0, 0, 1},
  port: 4080,
  routes: %{
    "universal" => %{
      # Production assembly resolves this from the source's encrypted
      # credential reference. Tests may provide fixture bytes directly.
      auth: {:hmac_sha256, "test-only-signing-secret"},
      destination: %{
        transport: "slack",
        conversation_ref: "slack:T0123456789:C0123456789",
        thread_ref: nil
      }
    }
  }
```

Internet exposure belongs behind the normal authenticated ingress proxy; the listener itself needs no
public interface.

Bearer routes send one `Authorization: Bearer <secret>` header. HMAC routes send
`x-responder-timestamp: <Unix seconds>` and
`x-responder-signature: v1=<hex HMAC-SHA256>`. The signed bytes are these newline-separated values in
order:

```text
timestamp
request path
event ID
item ID or empty string
event type or empty string
occurred-at value or empty string
revision value or empty string
raw request body
```

Signing the identity and metadata prevents a captured body from being replayed as a new event. HMAC
timestamps must fall within the route's configured clock-skew window.

For example, signing the exact body bytes in Elixir is:

```elixir
timestamp = Integer.to_string(System.system_time(:second))
path = "/v1/hooks/universal"
event_id = "provider-event-123"
item_id = "provider-item-42"
event_type = "changed"
occurred_at = "2026-08-28T12:00:00Z"
revision = "2"

signed =
  Enum.join(
    [timestamp, path, event_id, item_id, event_type, occurred_at, revision, raw_body],
    "\n"
  )

signature =
  :crypto.mac(:hmac, :sha256, secret, signed)
  |> Base.encode16(case: :lower)

headers = [
  {"x-responder-timestamp", timestamp},
  {"x-responder-signature", "v1=" <> signature},
  {"x-responder-event-id", event_id},
  {"x-responder-item-id", item_id},
  {"x-responder-event-type", event_type},
  {"x-responder-occurred-at", occurred_at},
  {"x-responder-revision", revision}
]
```

## GitHub webhook

The optional GitHub App listener exposes one shared webhook URL. After validating the App-level raw
body signature, the host selects one repository binding from the signed installation and repository
IDs:

```text
POST /v1/github
Content-Type: application/json
X-GitHub-Delivery: <required unique occurrence ID>
X-GitHub-Event: issue_comment | pull_request_review | pull_request_review_comment | issues | pull_request
X-Hub-Signature-256: sha256=<HMAC-SHA256 of the raw request body>
```

The host binding fixes the GitHub App installation, repository numeric ID, repository full name,
webhook secret, Ryker bot identity, and body limit. Signed payload fields can select only an item
inside that repository; they cannot redirect the resulting episode or later delivery to another
repository. Self-authored events, and requests from senders without `write` or `admin` permission on
the repository, are authenticated and acknowledged as ignored before they can spend model or Work
authority.

Supported comment actions normalize into the same `message`, `edit`, and `delete` event kinds used by
other sources. Issue comments on pull requests stay in the PR conversation. Inline review comments
retain their root review-comment thread. GitHub issue and review comments expose exactly GitHub's
supported reaction names: `+1`, `-1`, `laugh`, `confused`, `heart`, `hooray`, `rocket`, and `eyes`.
Deleted comments and top-level review submissions do not advertise a reaction operation.

On an open pull request authored by the bound Ryker App, an authorized person can leave a
top-level comment, start an inline review thread, or submit written feedback as a comment
or a request for changes without mentioning Ryker. After polling expires, a top-level
or inline comment can wake the retained task without restarting polling. If the task is gone,
the signed PR author identifies the App and the comment goes through ordinary admission.
When a reviewer follows up in their own thread on this App's open PR after tracking
ends, Ryker verifies the root comment with GitHub. The parent must belong to this PR
and the same human must have written both comments. Routing sees the reply together
with the original request, even if the root never reached Ryker. Retries preserve
the first parent snapshot. Replies to Ryker's own review findings keep their separate
review and acceptance checks. A comment alone grants no publication authority.

Automatic check and lifecycle notices say “this PR” when the GitHub destination matches
the publishing session's verified binding, repository and PR number. Other destinations
keep the number. A passing check reports the counts without promising merge approval.

When a human comment or review on the App's own open PR starts a new engineering task, Ryker checks
the sender's current Write access and reads the PR from GitHub before taking the task locks.
The PR must still belong to this App, use the same repository for both branches and target
the configured base. Inline comments and submitted reviews must still match the signed PR head.
Ryker pins the checkout and publication target to that PR and commit. If it cannot verify the target, the
task cannot silently publish a new draft. Review and push authorization still apply.

When a new request arrives on a PR, a task tied to another PR can provide context.
Ryker cannot continue that task to answer the request, even if both tasks share a thread.

Supported issue and pull-request lifecycle actions normalize as generic `event` inputs with stable
issue or pull identities across revisions. A lifecycle event for a pull request already published by
Ryker remains publication-owned; an unmatched pull request and every issue lifecycle event use
ordinary generic admission.

GitHub conversation turns can read one of six bounded context sections and search issues/PRs inside
only the configured repository. Repository identity, subject number, review-thread root, credential,
and destination are derived from the active episode. The model chooses only the section, bounded page
cursor, result limit, search text, kind, and state.

An open confirmable offer is rendered with `/ryker confirm <record-ref>`. The Router recognizes
that exact syntax only on a newly created, authenticated issue or inline review comment and consumes
it before model admission. The sender's current Maintain or Admin access was checked on arrival;
it rechecks the exact current
discussion, original settled delivery receipt, offer kind, and repository contributor policy, then
calls the same durable confirmation service used by Slack and direct conversations. Duplicate webhook delivery or a repeated command returns
the existing resource. Cross-thread, stale, malformed, incident-task, and publication commands fail
closed without creating model work. This syntax cannot approve reviews, merge, deploy, or write
repository content.

These are durable settings, edited in the control plane rather than a configuration file:

- **Work › Repositories** holds one row per repository — its reference, display metadata, GitHub
  repository slug and base branch. Coop fetches and publishes code directly; Ryker needs no checkout.
- Worker job settings, under **Settings › Advanced**, select execution settings for each purpose
  (conversational, standard, deep, contributor, schedule). Ryker freezes the complete job and
  source identity before placement; workers do not advertise local policy catalogs.
- **Integrations › GitHub** holds the App identity, and each added repository keeps one verified
  GitHub binding: installation ID, repository ID and the Ryker actor ID. For every webhook that
  would start or continue work, a comment, review, issue or pull request, Ryker asks GitHub for the
  sender's effective repository permission; `write` and `admin` may request work, while `read`,
  `none` and failed checks do not. Newly created `/ryker confirm <offer-ref>` comments require
  current Maintain or Admin access instead, including custom roles with effective Maintain/Admin
  permissions. Any such repository member can confirm without a saved actor entry. The host checks
  this role before applying the command; repeating a confirmation remains idempotent.
- GitHub's private key and webhook secret are entered once through guided setup and kept in encrypted
  credential custody. The verified App identity is saved with the connection; runtime assembly never
  consults environment fallbacks. With a missing, unreadable or unusable credential it leaves GitHub
  out of the running system and every other setting still applies, and each page that shows GitHub's
  state says it is not running and why.

The GitHub App must subscribe to issue comments, pull-request reviews, pull-request review comments,
issues, and pull requests for the conversation and lifecycle paths. Check runs, check suites,
statuses, workflow runs and workflow jobs keep a published pull request's follow-up current, and
installation, installation-repository and repository events keep the bindings' access and
permissions current; deployments, deployment statuses, releases, pushes and review-thread changes
are recorded as repository events.

GitHub needs no route to Ryker. Every half minute `Ryker.GitHub.DeliveryPoller` reads the App's
deliveries, newest first, back to the last one it handled, and routes each one the listener has
not taken, exactly as GitHub would have sent it: same event, delivery id and payload, signed with
the App's webhook secret, so the router's checks and deduplication apply unchanged. Deliveries
older than a day are not replayed, and one read goes back at most ten pages, a thousand
deliveries; it warns when it skips older ones.

The supervised runtime contains both `server` and `tokens` components: `server` owns the shared
webhook listener and trusted bindings, while `tokens` signs short-lived App JWTs and mints the exact
repository-scoped installation token used by delivery and publication. See
**Integrations → GitHub** in the local console for the saved connection and **Settings → Advanced**
for the effective assembled values.

As with the universal listener, public exposure belongs behind the normal ingress proxy. A `202`
means the normalized event is durably queued. `ping` is authenticated and acknowledged without
creating work. An ignored self-authored event, or a request from a sender without write access,
returns `200` and creates no inbox row.

## Durable queue

`Ryker.Ingress.Inbox` is the natural slot for one source occurrence. PostgreSQL stores the exact
normalized input before any model call. Workers claim an eligible row with `FOR UPDATE SKIP
LOCKED`. An opaque expiring lease fences the eventual decision and retry update. Among eligible
conversation heads, a live message from a person gets a 15-minute head start over automation.
A bot message waiting longer can still go first. Within a conversation the earlier message
keeps its place, including when a person follows up on an automated post.

A voice message is recorded before its words are known, so Slack's acknowledgement never waits for
a transcription. It is not eligible until the transcription worker fills in its transcript, or until
three minutes after it arrived, when the claim that takes it records that Ryker could not transcribe
it. Later messages in its conversation keep their place behind it. The event fingerprint leaves out
what Ryker derives from a recording (its transcript, why it has none, or that it is still to come),
so a redelivery before or after the words, and the decision's commit, all read the same event.

A process crash leaves the input claimable after lease expiry. A transient Coop failure releases it
with bounded exponential backoff measured from the time the failure occurred. It does not consume the
episode's model-attempt budget because no episode turn has started yet.

Confirmed failed Coop operations get a fresh durable execution generation; ambiguous transport
failures retain the original operation key for reconciliation. An operation whose outcome Coop
cannot prove leaves explicit blocked custody instead of silently replaying an unsafe mutation.
When a host decision such as an explicit GitHub review is rejected because its snapshot is stale,
the next attempt rebuilds the snapshot under the same retry budget. No model turn is pending.

A cancelled, interrupted or budget-exhausted turn decided nothing, and nothing on the worker can
read the message from it again. It spends its execution generation like a confirmed failed
operation, so the message is read again by a fresh run within the same bounded retry budget: eight
attempts with exponential backoff, while later inputs in the conversation wait behind it. Only when
that budget is spent does the input block for an explicit operator retry, which starts another
fresh run. Nobody is asked to send the message again. Ryker itself never cancels a reading run: an
edited or deleted message is a new input, and a stale revision is superseded when its decision
commits.

A terminal failed model turn, by contrast, blocks immediately: Coop has already finished its own
provider recovery, so automatically resubmitting the frozen request cannot repair its configuration
or account. The input retains the provider's actual error and the next safe execution generation for
an explicit operator retry after repair. A transport timeout while a turn is still running keeps its
existing operation identity and remains retryable.

## Generic model decision

The provider receives one bounded prompt containing:

- the current source, actor kind, event kind, time, and content or compact preview;
- the frozen local backdrop: the thread root, the messages that preceded this one in that exact
  place, and the thread's latest summary when Ryker saved one before this message arrived, with a
  manifest saying what the bundle actually contains;
- when a person's message follows one of Ryker's answers there, when that answer was sent
  (`previous_answer`), so routing can say how the sender feels about it;
- up to twenty opaque candidate episodes from every conversation this source may correlate with;
- each candidate's source-backed digest, lifecycle state, match evidence and allowed relations;
- compact chronological first/latest input previews, which supplement the digest and never replace it.

The exact JSON Schema is attached once as Coop's output contract rather than copied into the prompt.

### Correlation scope

Only joined, non-private, non-externally-shared channels of the same Slack workspace correlate with
each other. Direct messages, private channels, externally shared channels, other workspaces and
every non-Slack transport stay inside their own conversation, and an episode that has gathered
evidence anywhere outside the incoming source's scope is not offered at all — its digest, state and
existence would leak that scope. Reading across conversations never confers posting permission,
repository access or action authority.

An episode is offered only within its Work session's pinned environment and Emisar connection.
The incoming message's frozen Work profile supplies those identities, and acceptance checks the
latest session again. Identical wording, a shared repository, the same sender, and ownership of an
older revision do not join work across that boundary. Within one scope, a channel's default
repository may differ from the repository the existing task selected.
Resuming a frozen briefing rechecks every candidate, including evidence an answer does not select;
an out-of-scope briefing spends its execution generation and is rebuilt before another model turn.
Acceptance holds the conversations and candidate episodes in order through its final scope check
and commit, so a concurrent account refresh cannot change the checked authority. An edit whose
original owner now belongs to another scope stops for operator recovery before calling a model;
it neither moves historical ownership nor repeatedly retries an impossible continuation.

### Bounded retrieval and the best twenty

Five indexed lanes each return up to 50 matches. They cover source-backed identity, the exact
thread, wording, meaning, and recent active work for input without a subject. Routing resolves
the exact source owner separately, so a lane limit cannot hide the episode that owns a revision.
It ranks all eligible matches before limiting the inspection pool to 200, keeping every offered
option and recording why each remaining match was omitted.

- **Identity** matches the links and identifiers the message names: URLs and UUIDs, and the names
  operations gives things, such as hosts and services numbered like pgsql-prod-01, run IDs,
  versions, alert rules like CheckoutLatencyHigh, pull requests like #482, commit hashes and
  domains.
- **Wording** weighs each word by how rare it is in the work that could be offered (BM25's inverse
  document frequency over English stems), leaves out words in more than a quarter of it, and
  scores work by the share of what the message says that its title (most), opening or latest
  message, or other messages also say. Postgres ranks matches by where words appear, not by how
  rare they are, so "change" or "week" used to count as much as "haproxy".
- **Meaning** compares the message's vector with each request's, from a multilingual embedding
  model beside Ryker (`RYKER_EMBEDDINGS_URL`, bge-m3; see [operations](operations.md#search-by-meaning)),
  so the same thing said in other words or in Ukrainian or Spanish about work discussed in English
  is found. It runs only while the server answers; the search goes on by words meanwhile. Each
  search compares the message with every eligible request's vector in SQL, which is instant for
  the tens of requests a scope holds today and fine into the low thousands. Past about 5,000 in one
  correlation scope it needs an index instead (pgvector's HNSW), and the Postgres image would have
  to carry that extension.

Ranking then chooses at most twenty options: a proven occurrence identity first, then a shared
identifier (worth more than any wording), then thread gravity, then relevance (wording and meaning
together; wording the meaning calls unrelated counts for less), then channel proximity, active
state and recency, which halves every day. Work found only by wording or meaning is offered from a
relevance of 0.3. The weights are tuned on the routing search benchmark
(`test/ryker/admission/search_benchmark_test.exs`), which scores where the right work lands for
shared identifiers, wording, paraphrases, other languages, look-alikes, follow-ups without a
subject and new requests, by words and meaning and by words alone. Up to four places are reserved
for supported matches outside the incoming thread, so more than twenty nearby options cannot bury
the one matching episode in another channel; unused reserved places return to the common
pool. The frozen context records every lane's result, what was examined and offered, the feature
values behind each option, and why the cutoff fell where it did. The control plane shows that
receipt beside the frozen context as "Routing evidence", so an operator can tell a bounded search
from a missing one without reading the shortlist and guessing. The episode trace says the rest: an
episode whose evidence arrived in more than one conversation names those conversations, its one
progress home, how many of its trusted signals are still firing and its retained case.

Thread identity is the full transport, conversation and thread triple. The same Slack thread
timestamp in two channels is two different threads and carries no shared gravity.

The model chooses one of:

- `start_episode`: begin new work, optionally linked to older history;
- `continue_episode`: add this input to one offered episode;
- `reply`: answer directly without a longer investigation;
- `ask`: ask one necessary clarification of a person in Slack or Chat before starting Work.
  The question is the single item in `messages`; no repository, execution class or tool authority
  is selected. The request waits durably, and the ordinary routing outbox delivers the question.
  A same-person answer in that thread after delivery resumes the original request. The router
  must continue that request, not treat the short answer as a new assignment. Bots, another
  actor/thread and inputs predating delivery cannot consume the wait. Questions inside work
  already underway still use Work's `request_input`;
- `quick_reply`: for a person writing in Slack or Chat, answer by itself without starting work, in
  `messages` (one to three short messages sent in order), optionally with `reactions` (up to three
  emoji added to the person's message);
- `react`: acknowledge with one to three emoji in `reactions` when the source supports reactions; or
- `ignore`: take no visible action and preserve a short factual reason.

A clarification's complete original instruction is mandatory in its first Work briefing, not a
truncated history preview. Routing and Work receive the exact question under its original frozen
source dependencies; personal facts inherit the existing disclosure ledger and are rechecked for
the current requester. A delivered bot message is not an independent source of its generated text.
Automatic conversation capture replaces known clarification posts with a content-free marker;
only the source-authorized question document supplies their meaning. Minimal scoped message
identities survive history pruning so provider rereads cannot resurrect withdrawn question prose.
Unanswered questions keep their original input and delivery proof through operational retention.
Deleting the original request cancels its wait without starting Work; obsolete unsent questions
retire as cancelled deliveries, not retryable failures.

`messages` is `null` on every action but `quick_reply` and `ask`, and `reactions` on every action but
`quick_reply` and `react` (`invalid_decision: messages` / `reactions`). Every emoji must be one the
source takes: one of the adapter's names when it issues them (`admission_rejected:
reaction_not_allowed`), and none at all where it cannot react (`admission_rejected:
reactions_not_available`). Each message and emoji becomes its own routing response, the messages
first in order and then the emoji, and each is sent only after every earlier one of its message is
delivered. Decisions stored before 2026-09-27 with one `message` or `reaction` were rewritten into
this shape by the migration that introduced it, their fingerprints taken again.

It also chooses one abstract `work_class` for work-producing actions. `reply` requires
`conversational`. `start_episode` and `continue_episode` normally require `standard` or `deep`.
A continuation of the requester's own pending conversational clarification can use
`conversational`. `ask`, `quick_reply`, `react` and `ignore` require `null`. The host maps that
bounded class through the adapter-owned Work profile:

| Work class | Recommended Coop target | Intended use |
| --- | --- | --- |
| `conversational` | `codex:gpt-5.6-terra/medium` | ordinary questions, chat, and small lookups |
| `standard` | `codex:gpt-5.6-sol/medium` | normal investigations and tool-backed work |
| `deep` | `codex:gpt-5.6-sol/xhigh` | difficult, high-ambiguity, or high-consequence reasoning |

An ambient Slack app or bot starting a single standard request can also identify a routine
deployment report in `verification`. The values are `deployment_readiness`, `terraform_apply`,
`github_rollout` and `deployment`. Failures, risk, ambiguous reports, assignments and messages from
people take the ordinary investigation path. Each service keeps its own episode, even when several
services point at one commit. Ryker can observe an unchanged edit of a recently ignored bot message
without a model when the actor, content, destination and Work profile match and there is no candidate
to resume. Changed blocks or attachments need a fresh decision even when the fallback text is unchanged.

The host can use the conversational target for the first check only with matching authority and
placement. Readiness needs an unambiguous repository, commit and linked CI run. Otherwise the
standard investigation starts immediately. See [Deployment verification](elixir-work-runtime.md#deployment-verification).

When the route runs in an environment with more than one read and write repository, the context
carries `repository_choices`, those repositories by ref with the description the operator wrote for
each, and a `start_episode` decision must set `repository` to one of those refs: the repository the
new work is about and may change. The others, and every read-only repository, which is never a
choice, stay mounted read-only beside it. The list is
frozen with the context, so the receipt shows exactly the choices the model had. A standard or deep
continuation answering a routing clarification makes this choice when it starts Work. The selected
repository becomes the primary checkout for the first Work turn. A conversational clarification uses
the default conversational placement with `repository: null`. An already-started continuation
keeps its pinned repository. Every other action, and
every route with one repository or none, sends `null` (`invalid_decision: repository`
for another action, `admission_rejected: repository_not_available` for a route without choices); a
missing or unlisted choice is rejected in the same Coop turn (`admission_rejected:
repository_required` / `repository_not_allowed`). On its default branch the chosen repository
becomes the work's own repository in the frozen Work profile's default placement, which mounts
every repository of the environment, so a Work session kept ready serves it; a `repository_source`
naming a pull request, branch or commit selects the chosen repository's policy for the class and
makes it the session's working copy. Decisions recorded before
2026-09-25 had no `repository` key; the 2026-09-27 migration wrote it as `null`.

When the route already selected a repository, the context carries `repository_source_kinds` and a
`start_episode` decision may also set `repository_source` to one of `{"kind":"default"}`,
`{"kind":"branch","name":"feature/payments"}`, `{"kind":"pull_request","number":514}` or
`{"kind":"commit","sha":"<full lowercase 40- or 64-character object id>"}`. The selector names only
a source inside that repository; it never names a repository, remote, URL, path, tag or raw ref, and
it grants no publication authority. Every other action, and every route without a repository, must
send `null`: `continue_episode`, `reply`, `quick_reply`, `react` and `ignore` keep whatever source their work
already pinned (`invalid_decision: repository_source`), and a selector on a route without a
repository is rejected before an episode exists (`admission_rejected:
repository_source_not_available`). A malformed selector is refused, never repaired. The host
supplies `default` for a new repository-backed episode when the model chose nothing, and the chosen
selector is frozen in the same transaction that pins the Work policy. See
[elixir-work-runtime.md](elixir-work-runtime.md) for how Ryker resolves and Coop fetches and verifies it.

### How the sender feels about the previous answer

When a person writes a new message in Slack or Chat after one of Ryker's answers in the same place
(the latest Work reply or quick reply among the frozen conversation's messages, not an update Work
posted while it ran), the context carries `previous_answer` with the time that answer was sent, and
routing may add `sentiment` beside its decision: how the sender feels about that answer, `feeling`
one of `satisfied`, `neutral`, `frustrated` or `angry`, with a short `reason`, or null when the
message does not react to it. The host keeps it as feedback on the request that answered
(`Ryker.Feedback`), with the message as its source. An app, an alert, an edit, a first message and
an answer the prompt's narrowing dropped are not asked about.

Sentiment is an input, never a dependency. It is not in `required`, and the response format ends its
shape with a branch that accepts anything, so Coop never asks the model to correct it. The host
keeps a feeling it knows and a reason that is plain text of at most 280 characters, leaves out the
rest without a word, and never rejects, repairs or changes a decision because of it: the stored
decision document and its fingerprint do not include it. The routing result card shows it as
"Felt about the last answer" when the host kept one.

The model never returns a provider, model, effort, policy name, repository, credential, or write
authority. Those remain trusted configuration. The three class policies for one route must carry
the same Ryker-derived `authority_digest`. Ryker freezes that authority in the job before
placement; Coop verifies its digest and enforces the settings within its hard limits.
A deeper model is not permission to write. Confirmed
engineering work moves through its separately authorized contributor policy. Existing episodes keep
their already-pinned policy and native Coop session even if a later input is classified differently
or configuration changes.

It cannot return a destination or raw episode ID. A history-only link always keeps the current event's
destination; it never turns an old thread into the new reply target.

### Membership, origins and one home

An episode is one piece of work, not one conversation. Membership is per message: every admitted
input keeps the exact transport, conversation, thread, native root or reply kind, and source
identity it arrived with, so evidence from several conversations can meet in one episode while each
message remains answerable where it was written. The episode keeps one progress home — the
destination it started with — and adding evidence never moves it, so new origins cannot subscribe
every contributing channel to repeated status and final replies.

Cancelled work stays history-only. Work pinned to a different repository is offered as history and
never as the same work, because merging evidence must not broaden a pinned session's authority.
Completed work may be continued only inside the continuation window or by the exact source item's
owner, which is the one candidate rank can never displace.

## Coop and validation

The optional admission worker talks to Coop only through the enrolled worker fleet, under a
configured read-only policy. One input gets one isolated admission session. Session and turn creation use stable operation
keys, so a lost HTTP response reconciles the existing operation instead of starting another model
turn.

Creating that session was the longest wait before the model started: 5.6 s of the 28.6 s a plain
"hi" took on the live install on 2026-09-26. So Ryker keeps a few routing sessions started ahead of
time (Settings › Advanced, "Routing sessions kept ready": 0 to 5, one by default, 0 turns it off).
They are opened with the same installation-wide routing policy and digest, shared by every channel
and conversation, and never prompted until a message claims one, so they spend no model tokens while
they wait. An input generation claims one exactly once, under a row lock, before it would create its
own; with none ready it creates one exactly as before. A claimed session belongs to that generation
for good and carries at most one turn: routing closes it after the decision, a later run of the same
generation that finds it unused closes it and routes on another session, and cleanup closes it if the
generation ends any other way. It never becomes ready again. `Ryker.Admission.ReadyPool` keeps the
count: it starts replacements and retires sessions started under an older routing policy, older than
half an hour, or beyond the setting, and retention cleanup closes and removes what it retires.

A session that exists still left most of the wait: on 2026-09-27 a "hi" routed on one took 22–29 s,
and Coop spent most of each 12–18 s turn starting the box and the agent. So the pool also has Coop
prepare a ready session (`POST /v1/sessions/<id>/prepare`), which starts its agent ahead of any
message, and a message takes a prepared session before any other. Only the routing job keeps a
prepared agent running (`warm_idle_timeout_ms`, 35 minutes); every other job still stops its agent
after each turn. Coop answers a prepare only once the agent runs, after waiting for a free runtime
slot, and a worker runs one command at a time, so a prepare is sent only while the worker holding the
session is idle: every slot free, no session being created, no command waiting. A running agent holds
one of the worker's slots, so a worker keeps at most one prepared routing session, and the others
stay ready unprepared, still sparing a message the create. A session Coop refuses to prepare is not
asked again. Nothing in Coop or the fleet expires an open session that was never prompted (the
worker's polls keep its placement lease renewed), so the half hour is derived from the agent's
lifetime: five minutes less than 35, so a message that claims a prepared session reaches its turn
while the agent still runs, and well inside the worker's 24-hour certificate.

Coop validates the JSON Schema. It then holds the exact bytes unpublished for host semantic review.
Ryker checks the action against the frozen candidate set and source capabilities. If that check
fails, the complete useful error goes back to the same Coop turn and the model repairs its answer.
Ryker accepts only a completed turn whose message digest matches Coop's durable semantic-validation
receipt. Candidate identity includes Coop's positive attempt as well as the digest: every reject or
accept key names that attempt, so two byte-identical repair attempts cannot replay one another's
validation result.

One admission execution also has a host-owned elapsed budget, 30 seconds by default. Session-operation
and turn polling share that deadline as well as the existing poll-count bound. Crossing it releases the
dispatcher back to durable Inbox retry/backoff rather than occupying the admission worker indefinitely;
the frozen input, context, execution generation, and Coop operation keys remain available for exact
reconciliation on the next attempt. Because Coop was still creating the session or running the turn,
that release is a wait, not a failure: it does not count against the input's eight attempts. Coop's
turn timeout ends a turn that never finishes, and readiness names an input left pending.

After a decision, Coop has already parked and cleaned the provider runtime. Ryker saves the decision
first and then asks Coop to close the isolated admission session, so the person waits for neither the
close nor its bookkeeping. A close that fails changes nothing: retention cleanup closes the session of
every decided input and removes it. Episode Work sessions are separately owned by the retention
runtime: it closes the exact recorded Coop session, observes a grace period, reviews Coop's exact
discard plan, refuses dirty or unpublished work, and discards only a clean or already-published
workspace. No cleanup path infers ownership from a repository or branch name.

## Atomic admission

Admission locks the inbox row and applies the input command, optional wait resumption, and inbox
decision in one database transaction. Any failure rolls everything back. Every path that admits an
input takes the same short conversation lock before its episode lock, including input written outside
the model-admission worker.

The local backdrop is captured before that transaction opens, behind a cutoff at this input's own
occurrence, so a message that arrives while the decision is being made — including one already queued
for Ryker — can never enter an earlier context, and no authorized provider read runs while a
database snapshot is held. A live Slack mention, direct message, or human follow-up admitted
because Ryker is already engaged can fill gaps from its exact Slack thread, including messages
sent before Ryker joined.

The host snapshots candidates, the conversation's episode count, and the complete active episode ID set
under one short conversation lock. Only the bounded candidates enter the model prompt. Before a decision
creates work, the host checks the count and active IDs again under the same lock. If another input created
or reopened an episode while the model was deciding, the pending input is classified again with that
candidate visible. Continuing existing work relies on the selected episode's locked reducer state, so a
newer input queues and a newly started wait can be resumed without widening the destination. If a newer
revision of the exact source item is already in that episode, the older input is durably marked
superseded after the first classification instead of spending more model turns.

## Proof

Fast deterministic tests cover:

- arbitrary and scalar webhook payloads;
- signed GitHub issue comments, PR reviews, inline review threads, and native comment reactions;
- trusted routing despite hostile payload fields;
- bearer and metadata-bound HMAC authentication, including stable item identity, freshness, replay,
  and size limits;
- exact retry and changed-retry conflict;
- distinct webhook occurrences updating one stable source item by revision;
- an unknown webhook through HTTP, durable queue, one Coop turn, and one episode;
- one fleet admission session per input generation, converging under simultaneous preparation;
- routing sessions kept ready: taken without creating one, never shared by two messages (also when
  claimed at the same moment), refilled to the setting, closed at 0, past their age or under an older
  routing policy, and never reused when a run stops between its claim and its turn; prepared before a
  message claims one, only on an idle worker and only once, taken prepared-first, and the prepared
  one kept when the setting is lowered;
- lost asynchronous operation responses;
- schema-valid but semantically invalid output repaired in the same turn;
- recorded routing results with a sentiment, without one and with every malformed one committing the
  same decision, a readable one kept as feedback on the request that answered, and no sentiment
  asked of an app, an edit, a first message or an answer narrowed out of the prompt;
- missing semantic-validation receipts being refused;
- lease fencing, expiry recovery, simultaneous workers, and retry timing;
- terminal operation generations, uncertain-result custody, and dynamic candidate-capacity recovery;
- exact-thread admission under channel load and one-turn supersession of stale source revisions;
- cross-conversation candidate recall against more than a hundred nearer distractors, lane
  saturation, mandatory source ownership, and the privacy negatives above;
- the frozen local backdrop: thread roots, top-level selection, cutoffs, provider pagination and
  provider failure, and summary freshness including after-cutoff revisions;
- admission/episode transaction rollback, shared conversation-lock ordering, and concurrent episode
  creation; and
- the harvested Slack lifecycle corpus summarised in [history.md](history.md).

These tests use recorded decisions or a deterministic fake Coop API; they never call an LLM. Model
choice quality remains a separate recorded-context evaluation suite. The downstream Work, state,
scheduling, approval, publication, retention, and platform-delivery modules now consume this
admission boundary. Privileged GitHub review decisions and cross-host Coop session placement remain
outside this module's contract. Generic Slack/GitHub reply and reaction delivery is described in
[platform adapters and delivery](elixir-platform-adapters.md).
