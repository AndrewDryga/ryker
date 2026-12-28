# Elixir platform adapters and delivery

Slack is not a special Ryker input. It is one authenticated adapter over the same bounded ingress,
episode, Work, and Delivery contracts used by GitHub and the universal webhook.

```text
platform request
    -> authenticated adapter
    -> generic Ingress.Input
    -> generic admission and episode routing
    -> generic Work final result
    -> durable Delivery intent
    -> trusted platform publisher
```

This split is deliberate. Platform code translates identities, capabilities, threads, API calls, and
receipts. The model interprets arbitrary content. The host alone chooses destinations, credentials,
job settings, and available operations.

## Inbound adapters

Every adapter returns `Ryker.Ingress.Input` with the same source identity, actor, event identity,
stable item identity and revision, arbitrary bounded JSON content, source capabilities, and host-owned
destination.

| Adapter | Accepted input | Host-derived destination | Model-visible native action |
| --- | --- | --- | --- |
| Slack | message, edit, delete | workspace, channel, exact thread | reply; reaction on a live message |
| GitHub | issue comment, PR review, inline review comment, issue/PR lifecycle | configured repository and exact discussion | reply; GitHub reaction on a live comment; bounded context/search |
| Universal webhook | any JSON scalar or document with explicit occurrence identity | configured route | reply only by default |
| Grafana webhook | 1–500 firing or resolved alerts per authenticated delivery | configured route | reply only by default |
| Mapped JSON webhook | configured bounded fields from one JSON object | configured route | reply only by default |

The universal endpoint intentionally has no platform guesser. A sender can post any authenticated JSON
payload and the model can classify it, but the payload cannot grant reactions or invent a delivery
target. Grafana and mapped-JSON transforms sit immediately above that source-neutral boundary: they
derive provider identity, lifecycle revision, correlation, and bounded content before producing the
same `Ingress.Input`. They cannot choose destination, authority, Work profile, or implementation
module. A future integration adds another small trusted transform only when it needs native identity,
revision, threading, or capabilities.

GitHub App webhook signatures cover the raw body at one App webhook URL. Only after signature
verification does the host select a binding from the signed installation ID plus repository ID, then
checks the configured repository name and Ryker's own bot identity. Anyone who asks Ryker for
something needs `write` or `admin` permission on the repository, whatever carried the ask: a comment
or review is checked on arrival, an issue or a pull request once Ryker would take it. Only text the
event wrote can ask (an item opened or edited, a comment or review written); a label or a reopen
carries old text and is not a request. Self-authored events and senders without write access are
acknowledged without entering the queue. An edit of the exact item Ryker already took, and an event
an operator's standing rule chose, need no second check. Slack authentication remains at the owning Slack gateway; its adapter
receives only the already-authenticated event.

GitHub revisions combine the provider timestamp with a host-owned action rank: create, then edit, then
delete. This keeps a delayed edit from resurrecting a comment whose delete webhook with the same
timestamp was already admitted. A database allocator supplies collision slots without trusting arrival
order as source chronology. Issue and pull-request lifecycle events retain one stable provider item
identity across opened, edited, synchronized, closed, and other supported revisions. Published pull
requests continue through publication-owned lifecycle handling; unmatched lifecycle events use the
ordinary generic adapter path.

Feedback on a pull request published by Ryker is a host-owned continuation, not a fresh generic
conversation. After authentication and normalization, the adapter matches the exact configured
repository plus recorded pull-request number in `episode_publications`. Issue comments on that PR,
submitted reviews, and inline review comments enter the publication lifecycle ledger and resume the
original writable engineering episode and Coop session. The signed feedback cannot select another
episode, repository, or policy; unmatched GitHub discussion continues through ordinary generic
admission. The resumed Work turn keeps the authenticated GitHub actor, item identity, revision, and
payload, but remains bound to the engineering task's original delivery thread and pinned repository
authority. Generic GitHub conversations still expose the eight native emoji reactions; publication
feedback is routed for task work rather than converted into a crossed-platform reaction target.

Authorized Coop readiness reviews run whenever a delivery adapter is configured, even without
GitHub publication credentials. Turning on **Let Ryker open pull requests** (Integrations › GitHub,
off by default) with a connected GitHub App adds the exact GitHub-bound repository allowlist;
without it, the existing publication worker can review and deliver results but cannot publish a PR. An attempted publication retains its reviewed candidate
and reports `publication_repository_not_configured` until the binding is configured. This does
not grant task, publication, merge, or deployment authority.

GitHub Work turns expose `read_github_conversation` for one bounded page of the host-bound issue or
pull request and `search_github` for repository-scoped issue/PR search. Sections cover the subject,
issue discussion, review summaries, review comments, one exact inline review thread, and changed
files. The host derives repository, subject number, and review root from the episode destination;
the model supplies none of those authority fields. Pages contain at most 20 items, cursors stop after
page 10, text is bounded per item, search rejects repository/org/user qualifiers, and every search
result is checked against the configured repository.
`find_github_ci` lists the GitHub Actions runs of one commit, at most 30, each with the run id
and latest attempt `read_github_ci` reads, so a turn that knows only a pull request's head can still
check its CI. An empty list is GitHub's answer that nothing ran for that commit.
Discussion and review sections also include the bound subject body. Review context reuses parents
already returned and fetches at most four missing parents, checking their exact PR identity; deleted
or omitted parents remain explicitly unavailable/partial. Search attaches up to five discussion items
only to the current subject's hit. Other subjects do not acquire access through the current-subject
reader. Subject-only and changed-file reads remain focused.

`close_github_pull_request` closes a PR Ryker opened when requested or superseded by authorized
replacement work. It uses the session's writable repository and, for GitHub conversations, the
bound subject. The host reads GitHub's live author and requires the configured Ryker bot's numeric
identity and Bot type; neither the model nor a branch name can establish ownership. A dedicated
repository-scoped token requests only pull-request write permission. Human PRs, other bots, merged
PRs, companion repositories and shadow work are refused. Already-closed own PRs return their
confirmed state without another write, so a lost response can be retried. Closure preserves branches,
commits and publication history; the existing webhook/poll lifecycle records the closed state.

## Evidence across deployment checks

Each turn needs its own source access. For fifteen minutes, Ryker can reuse a complete page of
finished GitHub Actions jobs across reviews. It checks the current grant and reads the run or
commit listing from GitHub first. The binding, repository, head SHA, run, attempt, status and
conclusion must match. A matching run in `find_github_ci` may include `completed_jobs` with
names, statuses, conclusions and links. Use `read_github_ci` for steps and failed-job logs.
Ryker fetches logs on each read and skips reuse of partial or running jobs.

A successful run includes its GitHub run URL as `source_ref` and a `source_excerpt` tying the
status to the repository, commit, run and attempt. Pass both unchanged to `cite_source`.
Reading an old attempt can explain history. Readiness requires a matching fingerprint from
the latest `find_github_ci` for that commit on this turn. A new attempt or a refused listing
invalidates the earlier proof. CI success alone cannot establish a running service's health.

A live `find_actions` may include an extra text block with `inspected_action` when its first
candidate names the exact action and immutable pack inspected recently under the same Emisar
connection and key. Ryker remembers the lookup for fifteen minutes. It asks Emisar for the
definition and current eligible runners again, records the call on this turn and stops automatic
lookups on refusal. The original search result and continuation stay intact.

A deployment verifier has read access to its usual Slack and GitHub sources. It can record
evidence, goals and guidance results or wait for an event. It cannot use platform tools to post,
react, review or change CI, or ask for input through a state tool. Live Emisar calls still use
the environment's normal policy, approval and operation tracking. A separate automated recheck
only sees Emisar tools marked read-only. No turn inherits another turn's approval or decision.

## Outbound delivery

A visible Work result becomes an immutable `delivery_pending` row. A reaction admission atomically
creates a separate immutable reaction outbox row. Message and reaction workers have independent
bounded pools and leases. A publisher runs outside model custody while the dispatcher renews its
delivery lease at a bounded cadence. Transient failures retry with exponential backoff up to the
configured attempt limit. Permanent failures and exhausted retries enter durable `blocked` custody;
an operator can fix credentials/configuration and rearm the exact frozen intent. Slack `Retry-After`
and GitHub `Retry-After`/rate-limit reset headers extend the host backoff; an ordinary GitHub 403 remains
a permanent authorization failure instead of being mislabeled as throttling. A recognized GitHub
throttle without usable timing waits at least 60 seconds. Error status and headers remain available
even when an upstream proxy returns a non-JSON error body.

Blocked custody is inspected and rearmed only by its opaque delivery reference. Failures in the
console lists it, says what stopped it and rearms it with its action (such as Post the reply
again). From a source checkout that reaches the database (the Compose image has no Mix):

```console
mix ryker.delivery list
mix ryker.delivery show DELIVERY_REF
mix ryker.delivery rearm DELIVERY_REF
```

`list` and `show` expose bounded routing identifiers, retry state, and error detail, never credentials
or the frozen model document. `rearm` preserves that exact document and destination, clears the old
lease/error, resets the attempt budget, and increments a durable retry generation for audit. It is safe
only after the operator has corrected the reported provider/configuration fault. These commands start
only the repository and its database dependencies; they do not start webhook listeners, admission,
Work, or Delivery workers in the operator shell.

`Ryker.Delivery.Adapters` is an explicit trusted registry keyed by durable transport name. It never
turns request content into a module name or credential lookup. A publisher receives only:

- the durable delivery reference;
- the already-bound transport, conversation, and thread;
- the exact message or emoji document; and
- for reactions, the exact source item reference.

A platform call does not settle local state. The publisher must return a typed receipt containing the
same delivery reference, transport, conversation, and thread. PostgreSQL records that receipt and the
episode transition atomically. Crossed receipts are rejected.

## Slack translation

Messages use `chat.postMessage` with the bound channel, optional `thread_ts`, and opaque
`ryker_delivery` metadata containing the durable delivery reference. Before every post, including
the first attempt, the client searches the exact channel or thread with
`include_all_metadata=true` for that metadata. A lost HTTP response therefore reconciles the
already-visible message rather than creating another one.

Unstructured model text up to 12,000 characters is posted in Slack's standard Markdown block, with
link/media unfurling disabled. Longer valid replies are preserved in bounded plain-text sections
instead of being truncated. The top-level `text` fallback always contains the same neutralized
message. Slack control forms such as `<!channel>` and `<@U…>` are escaped before either rendering
path, so ordinary model prose cannot notify a channel or impersonate a typed mention. A future typed
mention operation may reinsert only host-authorized identities.

Reactions use `reactions.add` against the exact source message timestamp. Slack's `already_reacted`
response is treated as the successful idempotent state.

Slack thread status follows durable Inbox and episode ownership. Queued inputs, admission
retries and turns waiting for a worker use a single `hourglass_flowing_sand` reaction on the
thread root. A worker lease or remote turn ID alone does not establish that work is running.
The projection checks the execution reported for the current session, submission and remote turn.

Active routing, execution and delivery use `agents.sessions.setStatus` with `processing`.
Slack supplies its working indicator and, with `agent_session_stopped` subscribed, the native
Stop control. Waiting, blocked and settled requests clear the indicator with `active`.
Receipts retain the visible state and its exact owner. Changing the internal tool description
leaves the processing indicator, retry budget and 90-second refresh clock alone.

A PostgreSQL row per workspace, channel and thread tracks retries, leases and generations.
The worker records that a queue marker may exist before adding it and clears that obligation
after removing it. A repeated remove accepts Slack’s `no_reaction`. Only the native working
indicator needs periodic refresh.

## GitHub translation

Issue conversation replies use the issue-comments API. A pull-request-root result creates a native
pull-request review summary. Inline review-thread replies use the pull-request review-comment reply
API and retain the exact root comment. GitHub comment and review creation have no request idempotency
key, so Ryker includes an opaque marker derived from the delivery reference and searches every
bounded page before creating. If it cannot prove absence within the safety bound, it retries later
instead of risking a duplicate.

Unstructured `@user` and `@org/team` forms are neutralized before posting so model prose cannot trigger
notifications. Privileged typed mention support, if added, must resolve and authorize identities in
the host first.

GitHub reactions use the distinct issue-comment and pull-request review-comment reaction endpoints.
The supported model choices are exactly `+1`, `-1`, `laugh`, `confused`, `heart`, `hooray`, `rocket`,
and `eyes`. A reaction answers one of the turn's current inputs, so `set_github_reaction` is offered
whenever a current input is a GitHub comment that takes one, not only to work that started on
GitHub: a comment on the pull request of a task started in Slack or Chat can take a reaction too.

Separately, the host adds its App's `eyes` reaction while a live user comment is queued,
being admitted, being processed, or awaiting reply delivery. This covers issue/PR conversation
comments and inline review comments, including inputs to work whose progress lives elsewhere.
Only current revisions and active or queued episode inputs count. Ignored/deleted inputs,
blocked turns, waits, completion and cancellation clear the indicator. Review summaries and bot
comments do not receive it. The GitHub runtime reconciles this from PostgreSQL after restart;
it requires no model tool call or new GitHub permission.

`github_processing_reactions` retains the exact binding, repository, App actor, comment kind,
comment ID, desired presence, returned reaction ID, lease and retry state. Either write is
marked uncertain before HTTP. A lost receipt is recovered by repeating the idempotent add when
presence is uncertain, then deleting that App-owned reaction ID if work has ended. An in-flight receipt never replaces a
newer desired state. Rate limits honor GitHub's delay without spending attempts. Transient
failures retry with capped backoff; authorization and validation refusals wait fifteen minutes.
Cleanup keeps retrying because GitHub reactions do not expire. A missing comment blocks an add
until desired presence changes; cleanup of a missing comment is already complete.
Settled absent rows are deleted immediately, while unresolved cleanup survives history retention.
The App's own eyes on a processing comment is temporary, including an existing eyes returned by
GitHub; other actors' reactions are never enumerated or removed.

An engineering `request_task` proposal requires a non-null configured Ryker repository
reference; an incident proposal may use null. The task interface accepts 1–256 letters, digits,
underscores, dots, colons, or hyphens. A GitHub `owner/repo` name or local checkout path does not
automatically provide that reference or authorize a writable task. Missing and incompatible
references return actionable `repository_required` and `invalid_repository_reference` errors.
If no usable binding is supplied, explain the requested work and ask for repository configuration;
do not guess a mapping. Proposals remain inert until their existing confirmation and placement
checks succeed.

Open engineering-task, schedule, automation, memory, preference, guidance, and standing-assignment
offers include an exact command such as `/ryker confirm record:task_offer:...`. Only someone with
current Maintain or Admin access to the repository may submit it, without a saved actor entry.
The host consumes it before generic model admission. Confirmation
reloads the referenced record, its settled delivery receipt, and its source episode; the current
repository discussion must match that original conversation and thread. The webhook body identity is
the confirmation receipt, so replay is idempotent. Incident-task and publication offers deliberately
do not gain this command.

Approving a PR, requesting changes, submitting a review, merging, or changing repository contents is
not a generic emoji or reply. Each is a separate privileged typed operation with its own authority and
validation boundary. The App's pull request permission lets Ryker review, comment and request
changes. Approving is each repository's own choice, off until someone allows it on the repository's
page, because where branch protection counts the App's review an approval can stand in for a
person's. No tool merges.

A fresh review checks related paths together. Each inline finding is marked **Blocking** or
**Suggestion**, with one thread per root cause. When a repository writer pushes a new commit
to an open PR where Ryker still requests changes, Ryker checks the changed code and retests
the earlier blockers on that commit. It resolves its own unchanged finding threads after
verifying the fix. A duplicate request label or a simple fix report covered by a review of
the same commit gets no separate progress comment. Questions still reach the thread.

A maintainer or administrator can reply directly to a finding with `/ryker accept finding <reason>`.
Ryker verifies that reply and its author's repository access. The acceptance covers that finding
and reason. New evidence that changes the impact can lead to a new finding.

When every blocker is addressed, Ryker submits a native approval where permitted or withdraws its
own change request and links the verdict to the checked commit. Remaining blockers get a
changes-requested review. GitHub permissions still govern dismissals and thread resolution. Ryker
reports permission refusals on the PR so a maintainer can act.

## Trusted runtime configuration

`Ryker.Runtime.Assembly` builds this configuration from the saved settings and the encrypted
credentials; the block below shows its shape, not a file anyone edits.

Credentials remain behind zero-argument host callbacks and are fetched for every HTTP request.
Ryker signs a short-lived RS256 App JWT from its encrypted private-key credential, mints a token scoped to
the exact configured installation and repository, caches it only until the refresh window, and rotates
it before expiry. No installation token is stored in an ingress, delivery, publication, or Work row.

```elixir
alias Ryker.Delivery.JSONClient
alias Ryker.Credentials
alias Ryker.GitHub.Client, as: GitHubClient
alias Ryker.GitHub.Publisher, as: GitHubPublisher
alias Ryker.Slack.Client, as: SlackClient
alias Ryker.Slack.Publisher, as: SlackPublisher

{:ok, slack_http} =
  JSONClient.new(
    base_url: "https://slack.com/api",
    finch: Ryker.CoopFinch,
    receive_timeout: 30_000,
    token_provider: Credentials.provider(:slack_bot, "primary")
  )

{:ok, slack_client} = SlackClient.new(http: slack_http, requester: JSONClient)

github_http = configured_repository_scoped_github_app_client

{:ok, github_client} = GitHubClient.new(http: github_http, requester: JSONClient)

config :ryker, :delivery,
  worker_ref: "ryker-delivery:host-a",
  max_attempts: 45,
  retry_max_seconds: 300,
  message_concurrency: 4,
  routing_concurrency: 2,
  adapters: %{
    "slack" => %{
      binding: %{
        workspaces: %{
          "T0123456789" => %{api: SlackClient, client: slack_client}
        }
      },
      message_publisher: SlackPublisher,
      reaction_publisher: SlackPublisher
    },
    "github" => %{
      binding: %{
        bindings: %{
          "github-main" => %{
            api: GitHubClient,
            client: github_client,
            repository_full_name: "octo/example",
            repository_id: 99
          }
        }
      },
      message_publisher: GitHubPublisher,
      reaction_publisher: GitHubPublisher
    }
  }
```

The Slack tokens come from the encrypted credential store, entered under **Integrations › Slack**.
GitHub uses the supervised App installation-token
provider described above; a static installation token is not a supported production configuration.

Both the GitHub listener and Delivery runtime are optional and start only when configured.

## Deterministic proof

The fast suite covers signed and crossed GitHub webhook payloads, GitHub comment/review/lifecycle
normalization, same-timestamp create/edit/delete ordering, bounded repository context and search,
exact-thread idempotent confirmations, GitHub and Slack native emoji targets, lost message-response
reconciliation, bounded pagination, typed receipt fencing, provider-directed rate-limit delays,
operator inspection/rearm, independent message/reaction leasing, and full
signed-GitHub-to-delivered-work and signed-GitHub-to-delivered-reaction paths. Tests use scripted
provider clients; they call neither a model nor the public Slack or GitHub network.
