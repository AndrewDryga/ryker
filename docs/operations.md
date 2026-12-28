# Docker Compose operations

For agent-assisted diagnosis, a Flywheel review or approved recovery, see the [operator API](operator-api.md).

Docker Compose is the supported Ryker deployment. The canonical project contains PostgreSQL and
the immutable Ryker image, stores their data in named volumes, and keeps installation roots in the
owner-only `.ryker/compose.env` file. Do not copy Slack, GitHub, Emisar, or webhook credentials
into that file; configure those integrations in the local setup UI, where Ryker encrypts them in
PostgreSQL. In Settings → Models, list each `provider@account`, open its account access,
and choose API key or Import from Coop. For a new account, copy the receive code.
On the signed-in Coop run `coop credentials codex work export` (substitute the source provider and account).
Paste the code there and paste the encrypted reply in Ryker. Renewing subscription access moves after you confirm
`MOVE`. API keys are copied. A missed paste can be retried on the same installations using the same code.
A used receive code still belongs to the same installation. If two sources export to it, select a different unused account of the same provider under Save account as for the second bundle. Ryker remembers each completed import.
Ryker accepts Codex subscription logins and provider API keys. Claude subscription logins can move between
Coop installations. For Claude in Ryker, use an Anthropic API key. Ryker encrypts provider keys,
refresh tokens and OAuth access tokens in PostgreSQL. Workers receive short-lived,
job-bound proxy capabilities; model requests pass through Ryker. Replacing or removing
account access invalidates running grants. The controller renews OAuth access and retains
issued responses durably before projecting new access. An ambiguous renewal requires
reconciliation or a replacement sign-in instead of replaying a possibly consumed refresh token.

New jobs require a Linux worker with local Docker advertising `model-proxy:1`. Ryker itself
may run on macOS. Each worker and its Docker guard must share a Linux filesystem for their
private Unix socket; macOS-hosted Docker workers refuse this new credential mode. Update workers
before enabling new controller-owned jobs. Previously frozen jobs retain their original credential mode; moving
an existing installation also requires removing its old worker-local sign-ins after the new
controller-owned accounts have been verified. The account setup page does not delete files
from existing worker volumes. Backups must retain both the encrypted database and the
installation's credential-encryption key.

One lifecycle command runs at a time. The `compose.sh` commands that start, stop or replace part
of the project (install, restore, start, stop, restart, upgrade, backup, uninstall,
destroy) hold `.ryker/lifecycle.lock` while they run and refuse while another command holds it. A
lock left by a process that is gone is taken over.

PostgreSQL is the durable authority for ingress, episodes, Work, delivery, waits, schedules,
approvals, publication, worker placement and retention. Restarting containers recovers that
custody; it does not create a second deployment state.

Slack replies that arm monitoring keep their footer current even when a follow-up
needs no new reply. The host counts accepted follow-ups in that reply's wait chain,
shows its last check and next scheduled check, and links to the request history
when `RYKER_CONTROL_PUBLIC_URL` is HTTPS. This is a receipt of checks, not proof that
the monitored resource is healthy. Failed, stopped and cancelled monitoring are
labelled explicitly. Reconciliation recovers after restart; Slack update failures
use the same durable retry and Failures queue as control repaints. When a newer
measurement supersedes earlier evidence, the original answer stays visible
with an out-of-date notice and a read-only footer. Ryker still checks access
to every source and excludes the old evidence from new work. The saved answer
and its audit history stay unchanged.

For Slack’s native Stop button, add the `agent_session_stopped` bot event to an
existing app or install from the current manifest. Ryker accepts the click from
a configured operator and binds it to the work Slack showed in that thread.
The native working indicator clears when the stop settles, and Ryker posts a confirmation.
[Slack agent session guide](https://docs.slack.dev/ai/agent-sessions/#stopping-a-session)

The bundled Coop worker uses the same outbound job API as a worker on another VM. Ryker supplies
each job's code identity and settings; Coop fetches code directly on its trusted host. There are no
worker policy files, generated worker JSON, or Ryker-side repository checkouts. The shared
`ryker-coop-config` volume carries only enrollment state and the controller CA; model workspaces
remain in the worker's private state volume.

Model credentials are saved in Settings → Models on the controller. Workers receive short-lived,
worker/job/account-bound proxy access; provider API keys and OAuth access/refresh tokens remain
in Ryker. Grant renewal does not export those credentials. Removing or replacing saved access
invalidates old runs, including streams already open.

Each account's access page also sets concurrent inference requests across the fleet (default 1;
0 pauses new requests). Warm sessions and idle model sockets use no inference capacity. Aliases
of the same API key or native provider identity share one limit and persistent provider cooldown.
Different opaque API keys belonging to one upstream organization cannot be grouped automatically;
configure their limits to fit that organization's allowance. Remaining provider allowance is shown
as unknown unless authoritative evidence is available; adding VMs does not add provider quota.

A real provider 429 imposes shared cooldown using Retry-After (30 seconds if valid advice is
absent). A WebSocket inference can wait up to 30 seconds for another request to release its slot. HTTP callers receive a retry interval immediately. If the account stays busy or is paused, the proxy returns a local capacity error (503). Only a provider throttle establishes a shared cooldown.
HTTP requests hold capacity until their upstream request stops; WebSocket requests hold it per
response.create until the matching terminal response or confirmed socket teardown. Provider
background inference is refused because it could continue after the local request ends.

After an abrupt controller loss, unresolved inference holds remain reserved. On a restored
controller, inspect `Ryker.Release.held_model_requests(log: false)`. Confirm that the controller
generation named by `owner_boot` has stopped before calling
`Ryker.Release.confirm_model_controller_stopped(id, owner_boot, "operator:your-name", log: false)`.
This acknowledges a specific hold; it is not a timer-based assumption that remote inference ended.
`Ryker.Release.model_capacity("codex@default", log: false)` reports held capacity and cooldown;
`Ryker.Release.set_model_concurrency("codex@default", 4, "operator:your-name", log: false)` sets the
same limit as the account page. Lowering a limit lets already admitted requests finish. Released
permit history ages out with operational data retention; active and uncertain holds never age out.

Optional models reuse an image whose build-input label matches its pinned recipe and
model arguments. Compose builds missing or changed images and starts them after the controller is
ready. A build failure reports the affected service. Docker manages build storage on its selected engine.

## Install

The installer uses a POSIX shell, Bash, Docker with Compose v2, OpenSSL, curl and tar.
From a checkout, run the installer.

```bash
./install.sh
```

The installer creates `.ryker/` with mode `0700` and `compose.env` with mode `0600`. On the first
run it generates the database password, checkpoint key, credential-encryption key and state-tools
token. Later runs reuse them. It starts the project, waits for `/healthz` and `/readyz`, verifies
the `x-ryker-version` header, and prints a link that signs you in and opens setup. The link works
once, within the hour; `scripts/compose.sh sign-in` prints another.

Beside Ryker the project runs the models it uses for voice messages and for routing's search by
meaning, on the CPU, each in its own image with the model inside: about 4 GB of images and 3.5 GB
of memory. The first install builds them, which downloads 2.8 GB. Ryker works without them, with
less: see Voice messages and Search by meaning below.

The control UI, GitHub listener and universal webhook listener bind to `127.0.0.1` by default.
Change a bind address only when the surrounding network boundary is understood. External GitHub
and webhook senders need an HTTPS reverse proxy to the exact signed ingress paths. Then set the
addresses they use in `.ryker/compose.env` and run `scripts/compose.sh start`, so the setup
pages show the URLs to give GitHub and each alert source:

```bash
RYKER_GITHUB_PUBLIC_URL=https://ryker.example.com/v1/github
# Optional with the supplied proxy. Set explicitly if generic hooks use another origin.
RYKER_WEBHOOK_PUBLIC_URL=https://ryker.example.com
```

The console signs people in itself (Signing in, below), so a tunnel such as Cloudflare Tunnel
or Tailscale Serve can carry it to browsers elsewhere. Health and readiness answer anyone who
reaches them; metrics answer only at a loopback address, as the watchdog reads them.

Inside Compose the console admits only its own loopback and `RYKER_CONTROL_PEER`, the address
published traffic arrives from: normally the network's gateway, `172.30.42.1`.
A Docker runtime that forwards published ports from another address answers every page with
"Loopback access only"; set `RYKER_CONTROL_PEER` in `.ryker/compose.env` to that
address and run `scripts/compose.sh start`. Every published request arrives from that one
address, a tunnel's included, so where a request came from says nothing about who sent it, and
every page asks its person to sign in. The console still listens only on loopback: Ryker refuses
to start unless `RYKER_CONTROL_BIND` is loopback, and a tunnel reaches it there.

Links Ryker posts into Slack, such as the weekly report's, open the control UI at
`RYKER_CONTROL_PUBLIC_URL`, which is `http://127.0.0.1:` and `RYKER_CONTROL_PORT` unless
`.ryker/compose.env` sets it. Set it to the address you open the UI at when that differs, such as
an SSH tunnel's local port. It must be HTTPS or a loopback HTTP address.

## Setup and connection states

### Asking for a GitHub review

On a connected repository, type the installed App's slug in a pull request
comment, followed by the request. **Integrations › GitHub** provides copyable
review and change requests using that installation's actual handle. The sender
needs Write access or higher. Confirming a Ryker offer with `/ryker confirm ...`
requires Maintain or Admin access. Ryker checks the person writing each comment,
inline reply or review, including on PRs opened by an admin or Ryker itself.
An explicit unauthorized request can receive a fixed reply. Ryker sends at most
one denial per issue or PR and ten per repository in a rolling hour. Confirmation
outcomes appear in the same discussion.

Ryker checks related paths together on the first pass and groups examples of the
same bug into one inline finding. On a new commit, it checks the open blockers and
looks for regressions in the changes. It resolves verified fixes on its own threads
and gives one short verdict. A simple “Fixed” reply covered by that review needs
no separate response. Questions and disagreements stay in the discussion.

A review with inline findings includes **Fix all** and **Choose fixes (👍)**.
Both open a small Ryker page. Sign in with GitHub, then check the findings to fix.
The selected view starts with your own thumbs-ups. The final button names the PR
and selection count; opening or previewing the link starts no work. Your GitHub
sign-in grants repository actions only, with no operator-console access.

To enable these controls, open **Integrations › GitHub**, enter the connected
App's Client ID and a client secret, and add the displayed Redirect URI under
**Identifying and authorizing users** in that GitHub App's settings. The address
must use this install's public URL. Ryker verifies that the Client ID belongs to
the connected App.

The page's setup steps follow GitHub's App form from top to bottom: the Redirect
URI, then the webhook URL and the webhook secret, then the permissions and events.
The page shows the webhook secret before the App exists, so it goes into GitHub's
form when the App is created, and keeps showing the same one until the App is
connected. Replacing a connected App's key keeps its webhook secret.
Each repository also needs a ready work profile and a Coop worker advertising
`existing-pr-publication:1`.

Ryker records the selected comments and current PR commit, checks your write access
again before pushing, and automatically updates that same PR when its checks pass. This
works for a collaborator's PR within the connected repository; fork PRs are not
eligible. New commits or edited findings require a fresh selection. Repeated clicks
reuse the saved request. Ryker resolves only selected findings it reports fixed and
checked; unfinished findings stay open. It never merges or approves the PR.
An uncertain push stops for reconciliation instead of blindly trying again.

When the repository has no local check configured, Ryker pushes an authorized
PR update after its normal publication review. It follows GitHub CI for that
commit and can make up to two repair attempts if CI fails. The PR label
`ryker:no-ci-fix` stops automatic repairs.

If a configured local check fails or cannot start, Ryker can ask on
the PR whether to push it for GitHub CI. The comment describes the change, the
check result and any repair attempts Ryker recorded. A repository maintainer or
admin can reply in their own words or react 👍 to that comment. They can also
ask Ryker to keep working. Approval applies once, to the commit described in
the question and the PR head it was prepared against. Ryker posts the commit
link when it verifies the push. This flow requires a worker advertising
`existing-pr-check-override:1`.

### Services for contributor work

Commit `dev/ryker-compose.yml` to give unattended contributor jobs a service
stack that starts from a clean checkout. Ryker resolves the file at the job's
source commit and uses the project's box Compose configuration when the file
is absent. Keep developer-only bind mounts such as locally generated TLS files
in the interactive stack.

### From an issue to a pull request

Ask Ryker for issue controls, or enable **Issue actions** on the repository page
to add them automatically to new and reopened issues. **Make a plan** and
**Build this** open a GitHub sign-in page; viewing a link never starts work.
Repository writers can start either action. These controls use the same App
OAuth setup described above.

**Make a plan** inspects the issue and repository without authorizing code
changes. Ryker saves the plan and the commit it inspected. For example, an issue
about empty CSV files might produce steps to handle the empty input and add a
regression test. **Edit plan** opens its saved text. Saving an edit creates a new
version; **Implement plan · version 2** starts exactly that version. Unsaved edits
must be saved first. The page retains older versions, and a newer edit cannot
change work already approved. A changed issue requires a fresh plan or explicit
edit before implementation.

**Build this** starts directly from the issue text reviewed on the page. One
comment tracks the saved plan, work status and resulting PR link. Repeated clicks,
including clicks by different collaborators, reuse the accepted request. Starting
another action while work is running is refused. Ordinary engineering offers also
provide **Review and start task**, which displays their exact brief before approval.
Neither flow merges a pull request.

Saved plan versions, approved request snapshots and triage evidence remain as issue history
after ordinary Work logs expire. CI repair attempts also remain, so cleanup cannot reset a
spent repair budget. The issue search index keeps its current document and triage fingerprint
per issue; fresh reads replace that document or remove an unavailable issue.

### Automatic repository imports

Automatic repository imports are off by default. To use them, enter the trusted GitHub installation IDs in **GitHub → Repository imports**. The repository picker shows each ID. Installing the App on another account grants no automatic onboarding. An operator can still add a specific repository from the picker. If automatic imports were enabled before upgrading, review the repositories already connected and remove any the installation should not serve.

### Issue triage

Enable **Triage issues from repository writers** to automatically review reports from writers. The issue author and the person opening, reopening or editing it both need current Write access. This setting starts off. A writer can choose **Triage this issue** to review the current version of any report, including one from an outside contributor.

For example, “CSV export crashes when no rows match” can get an explanation, inspected
related reports and a plan to handle empty results. “Export is broken” should get one
focused question about the missing details. A saved plan uses the same **Edit plan** and
**Implement plan** controls; triage itself never starts a build or closes an issue.
Repeated deliveries or clicks for the same title/body revision reuse the request.

**Automatically apply labels** is separate. Without it, labels are suggestions. With it,
Ryker adds only labels that already exist in that repository and keeps human labels.
A failed write is reported with the result, so a missing App permission does not discard
the finding. GitHub sign-in enables the clickable controls; triage comments can still be
posted without it.

The local issue index quietly backfills at most five pages of twenty GitHub issue/PR
entries, excludes PRs, and reads up to twenty comments per issue (2,000 bytes per comment).
Authorized comments and edits refresh the cache. Historical backfill provides keyword coverage. Search uses the existing embedding service when
available and keyword matching otherwise; GitHub keyword search complements it. Coverage
is bounded, so an empty search never proves there are no duplicates. Before citing a related
report, the triage request must inspect it; the saved result points to frozen read evidence.
A later edit cannot rewrite that evidence or a saved plan. Turning triage off prevents new
automatic requests and prevents a running automatic request from saving a new result or
applying labels. Manual triage remains available.

Plan edits are kept in the same browser tab for up to a day, including across GitHub sign-in
expiry and **Refresh status**. If someone saves a newer plan, the current version stays visible;
choose whether to recover or discard the older draft before editing. A direct **Build this**
request that is too long offers **Make a plan** instead, preserving the full issue for planning.

### Browser results and screenshots

Ask for the behavior to check, for example: “Fix the mobile menu, check opening and closing it
on desktop and mobile, and show before/after screenshots.” Ryker uses the repository's setup
and browser tests in its Coop task environment. The supported worker bundles Playwright and
Chromium's system libraries; Chromium downloads on first use within that task's existing network
grants. A missing browser, failed app startup or unreachable page is reported as blocked.
Browser testing does not use the operator's browser, saved login cookies or production credentials.

A browser report separates passed, failed, blocked and untested checks. It records steps,
expected and observed behavior, viewport, observation time, and the commit/tree reported by
the task. The page also shows Ryker's pinned starting commit. These are task-reported checks;
verified screenshot bytes alone do not attest that the behavior passed. Each screenshot's digest
is frozen with its observation, so a file changed later cannot replace that observation's image.

Slack and Chat show the images inline. GitHub replies link to the task’s charts, images or browser
checks using the App OAuth setup above. Charts open at reading width and link to the original PNG.
Viewing the results or an image requires current Read access to that repository.
**Task timeline** opens the attempt that produced the results and requires Ryker console access.
The worker can stop before a reviewer opens the link. Up to five PNG/JPEG/WebP/GIF images,
8 MiB combined, are retained per turn. Images expire when the turn's operational data is
pruned under Settings → Retention; the page states when an image is unavailable. No public
image upload or ephemeral worker path is used.
The text report stays with its Work turn until the audit horizon removes that turn.
When a task waits for publication before replying, its final reply keeps the original browser
report and selected screenshots. Their URLs still name the producing turn. A GitHub report
link can show accepted results while publication is pending; it remains available while that
source is retained and the viewer still has repository access. Chat only exposes a hidden
source's selected images through a retained publication reply in that conversation.

### Automatic CI repair

Set **Auto-fix CI** on each repository to **Off**, **Ryker PRs only**, or **All same-repository PRs**.
New repositories default to Off. Existing repositories retain automatic repair of Ryker's own PRs.
For example, with all PRs enabled, a failing test on a teammate's PR starts a focused repair on
that PR's exact commit. Ryker reads the failure, compares against the base branch, tests the fix,
and pushes to the same PR. Fork PRs are excluded. Base-branch failures, infrastructure errors,
missing credentials and failures it cannot reproduce require a report instead of a speculative fix.

If a push succeeds but the PR changes or cannot be verified afterward, the result keeps that
warning and no further automatic round starts for that failure episode. Review the publication
report before requesting more work.

Add the GitHub label `ryker:no-ci-fix` to stop automatic repair on one PR. Create that label in
GitHub first if it does not exist. Removing it checks the current CI again. Explicit requests still
work. Turning the repository setting Off revokes repairs granted by the standing repository
policy. For a repair granted by an individual task's push, use the PR label to stop it.
The label and current PR commit are checked again immediately before every push; stopped work
is retained. A human push makes the earlier repair stop before another can start.

One status comment tracks a repair once its first round starts. Duplicate webhooks and restarts
reuse its saved request.
Two repair rounds are allowed per consecutive failure episode, including checks failing after
Ryker's own fix. Passing CI resets that budget. Publishing a fix does not mean CI has passed,
and no repair merges the PR. Missing GitHub access or an incomplete label read starts no repair.

If GitHub cannot supply source before the first submission, Ryker waits without spending
execution attempts. After ten minutes it checks every five minutes, then every fifteen
minutes after an hour. After a day from turn creation, the ordinary failure limit applies.

An ambient Slack update routed to the same work can join the opening alert before a
worker claims it or while the source is unavailable. Both notices must have the same
sender, channel and access scope. Ryker keeps them in order. A human thread update
received after preparation can refresh an unsent briefing once. After submission starts,
Ryker keeps the original briefing and checks for updates before writes and delivery.

For an authorized automatic repair blocked solely by that source failure, a fresh cycle
from pending to failing checks on the same commit permits one retry within the original
round. A repeat observation of failing checks does nothing. A new commit retires an
unopened repair of the old commit. Operator stops and work a worker has taken are preserved.

Ryker creates two standard labels in connected repositories where the App can review:

- `ryker:review` requests a review of an open PR's current commit. Ryker consumes
  the label and uses `ryker:working` while it reviews. A push that triggers an
  automatic re-review and a label on the same commit share one review. If the
  review is running or a verdict already covers that commit, Ryker removes the
  request label quietly. Reapply the label to retry a review that stopped.
  The sender needs Write access to request a review.
- `ryker:working`: Ryker manages this label while a PR request is queued or being
  handled. It also covers automatic CI corrections and review follow-ups on PRs
  Ryker publishes. It clears when the work finishes, fails, or waits for input.
  Adding or removing this status label does not start or cancel work.

Label updates preserve unrelated labels. A restart or uncertain write rereads
GitHub's labels, and a periodic reconciliation repairs manual changes.

Ordinary GitHub Apps cannot appear in native mention autocomplete or be selected
as requested PR reviewers. Typing the App's handle still works through the comment
webhook. A successful GraphQL review-request response with an empty requested-reviewer
list does not select the bot. GitHub Support confirmed these restrictions for the
existing App in November 2026. The separate
[Agent Apps](https://docs.github.com/en/copilot/concepts/agent-capabilities/about-agents/agent-apps)
partner program has limited developer access and runs through Copilot cloud agent;
it is not an enablement setting for this integration.

### Connecting an installation

Open the sign-in link the installer prints. It signs you in and opens setup (`/setup`), which
leads through six required steps, one at a time:

1. connect and verify Slack;
2. connect and verify the GitHub App: github.com's, or a GitHub Enterprise one given by its API
   URL (`https://<host>/api/v3` for Enterprise Server, `https://api.<name>.ghe.com` for
   Enterprise Cloud), and every link, git remote and pull request is then on that host;
3. import selected repositories, or add every repository available to the App;
4. invite Ryker to a Slack channel;
5. choose that channel’s environment; and
6. send one real Slack request and receive its delivered answer.

An **environment** is where Ryker works: a set of repositories, all of which every piece of work
in it can read, and at most one Emisar account. Each task changes one repository of the
environment, chosen for that task (Ryker picks it from what the request or alert is about; a
proposed task names it), and mounts the others read-only beside it; the order only names the
default choice, the first. Importing a repository adds it to the default environment and creates
one named "Default" when there is none, so there is no separate step for environments. A channel
Ryker joins starts in the default environment; one it joined before any existed has none, and
step 5 chooses one on the channel's page (or from Ryker's welcome message in Slack). A Chat
conversation starts in the default environment and can switch to another, or to none, while it is
open. Environments are managed under **Work › Environments**.

Learning batches keep the environment selected for each source message. Sharing a repository
or conversation does not combine different environments into one batch or writable learned
topic. Automatic excerpts, conversation summaries, rollups, outcomes and cases stay within the
current environment; explicit memory
search can return other visible history and identifies its source environment. Retained cases keep
that identity after raw history expires. Missing historical evidence stays unknown rather than
being assigned to the conversation's current environment. Unknown history remains read-only and
stays out of automatic recall; it is distinct from work explicitly run without an environment.
Summary publication and weekly compaction keep environment-specific identities, so a shared
conversation or repository cannot merge their histories. Mixed original-source provenance also
stays outside automatic summary and rollup recall.

Read-only and governed scheduled checks retain their chosen environment's repository set as
read-only context, alongside its Emisar account. Removing that environment blocks dispatch; the
schedule never switches to the default environment.

Ryker notices steps 4 and 6 itself, and step 5 as soon as a joined channel has an environment.
Connecting Emisar is the one recommended extra: it is optional and never blocks setup, but without
it Ryker cannot act on anything that is running. A connected account is watched for approval
decisions at once, and serves no environment until it is chosen on that environment's page; the
Emisar page counts the environments without an account. Every integration is managed afterwards
under **Integrations**, and models, retention, prices and advanced placement under **Settings**.

The UI treats four facts separately: a setting can be saved, the runtime revision can be applied,
an integration can be connected, and a real request can be live-tested. One does not imply the
next. Learning is on by default. Proactive participation, publication, scheduled reports and
destructive authority remain off until explicitly enabled.

An Emisar approval is watched as soon as the task registers its exact run, including while its
worker is running or saving a completed result. Slack reviews have their own durable message,
separate from the task card and final reply. All approvals from the asking turn share that message;
observations refresh it, and Slack delivery retries independently of run observation. A terminal
run queues one exact input while Work owns the task, then resumes verification when that work
safely finishes. It never repeats the governed action. A merged task pull request similarly
resumes the source task's remaining read-only verification; a merge alone is not deployment
proof, and queued wakeups remain tracked through the turn that actually consumes them.
An open pull request with a changed head keeps its status checks. When GitHub closes or merges it,
Ryker records the final state, including the observed head, merge commit and merge time. Work
resumes verification only within the follow-up window and for the reviewed commit.

General authenticated corrections are workspace guidance across conversations. Explicitly local
instructions and private or shared source conversations stay conversation-scoped. The returned
scope is the saved scope; widening a named rule supersedes its exact prior revision while
preserving its source audit. Guidance never grants action authority.

An explicit repository correction is bound to the repository of the current request. It cannot
be saved without that binding or widened from a private or shared source. Repository guidance
lasts until revoked unless the person gives an exact deadline. Proposed guidance shows those
terms before confirmation; an older dated offer keeps the duration it originally displayed.
Saving a deployment workflow does not deploy anything or approve an infrastructure action.

Console Pause, Resume and Delete confirmations apply to the displayed revision of a saved
instruction or schedule. An edit before confirmation, including one committed while the action
waits for its database lock, leaves the newer definition untouched and asks the operator to open
its current details. Usage counters and lease renewals do not invalidate unchanged definitions.
A same-status request at the current revision is a no-op.

Run now in the console and Slack Home also applies to the displayed schedule revision. If its
definition changes before dispatch obtains the schedule lock, no work starts. Refresh the
schedule and confirm its current definition. Retrying the same successful action returns its
existing receipt and never starts another occurrence.

Deleting a retained working copy confirms its current cleanup plan. A changed plan requires a
new confirmation before cleanup can accept its uncommitted changes or unmerged commits.
An unchanged read-only copy is cleaned up automatically after its owner is eligible: a fresh
worker plan must show a clean, stopped checkout at the exact commit pinned when it started.
The PR's original commits do not count as new work in that copy. New unpublished commits and edited
files remain protected, including when a cleanup plan expires and must be requested again. Previously
retained copies with the same proof are reconsidered automatically; task history stays intact.

A clean, stopped working copy at the exact commit Ryker published can be reclaimed after
the cleanup grace period, even if the pull request is still open or its branch was deleted.
A waiting task that needs a checkpoint must have a verified, readable one before its copy
can go. The checkpoint includes task state that a Git fetch alone cannot restore.
Once the task ends and the session is discarded, checkpoint commands expire under operational
retention. Subsequent passes clear their unreferenced encrypted files. An open published PR
still holds task history. Closing it without merging releases that hold under the usual
history schedule, independent of whether the branch still exists.

The controller retires one idle Git mirror over 30 days old per retention pass and fetches
it again on demand. Updated Coop workers keep their initial default-branch download and
expire unused staged sources, including the newest default copy after 30 days of inactivity.
Live sessions and existing forks keep their sources. A discarded task can still need its
frozen source for up to 30 days. These policies govern Ryker and Coop storage only.

If saving a completed result is blocked, retain its workspace and retry completion after repairing
the cause. An explicit completion retry captures a fresh snapshot under a new operation key;
automatic transport retries retain their existing key. The saved answer and completed model turn
are preserved, so recovery never repeats the worker's infrastructure actions.

## Routine lifecycle

Use the shipped helper so every operation uses the same project and owner-only environment:

```bash
scripts/compose.sh status
scripts/compose.sh logs
scripts/compose.sh stop
scripts/compose.sh start
scripts/compose.sh restart
scripts/compose.sh sign-in   # a link that signs you in to the console, for an hour
```

`stop` and `uninstall` retain PostgreSQL data, Ryker state and encryption roots. `uninstall`
removes the stopped containers and network while leaving the named volumes and `.ryker/compose.env`
in place. `start` builds a model's image the first time it is turned on, and a model that does not
start is reported without stopping Ryker.

## Upgrade the bundled PostgreSQL 18 database to 19

Fresh installations initialize PostgreSQL 19. Existing Compose installations must upgrade
their cluster before running `start` or `upgrade` from this checkout. Replacing the database
image alone cannot convert the data. Reserve space for both clusters and a backup. Schedule
downtime and suspend other lifecycle operations for the cutover.

For the stock installation (one application database and owner, both called `ryker`), rehearse
by restoring a controller backup's `database.dump` into an isolated PostgreSQL 19 database
using `pg_restore --exit-on-error`. Compare the migrations, table counts and application data.
For extra databases, roles, custom grants, extensions or tablespaces, use the PostgreSQL
cluster upgrade procedure that covers them. The controller backup covers the application
database and omits custom ownership and privileges. [PostgreSQL upgrade procedures](https://www.postgresql.org/docs/19/upgrading.html)

For the stock cutover, stop the controller before taking a **fresh** controller backup. It
stays stopped if it was already stopped when the backup began. Run these commands from the
PG19 checkout using the installation's environment file. Run the shell block with Bash.

```bash
set -euo pipefail
umask 077
dc() { docker compose --env-file .ryker/compose.env --file compose.yml "$@"; }
scratch=$(mktemp -d)
stage=$(date -u +ryker-pg19-%Y%m%d%H%M%S)
stage_dir="/var/lib/postgresql/.$stage"

test "$(dc exec -T database psql -XAt -U ryker -d ryker -c 'SHOW server_version_num' | cut -c1-2)" = 18
dc stop ryker
scripts/compose.sh backup --controller-only
tar -xOzf .ryker/backups/ryker-latest.tar.gz database.dump > "$scratch/database.dump"
dc exec -T database test ! -e /var/lib/postgresql/19/docker
dc exec -T database test ! -e "$stage_dir"
dc run -d --no-deps --name "$stage" -e PGDATA="$stage_dir" database
for ((i=0; i<60; i++)); do
  docker exec "$stage" pg_isready -h 127.0.0.1 -U ryker -d ryker >/dev/null 2>&1 && break
  sleep 1
done
docker exec "$stage" pg_isready -h 127.0.0.1 -U ryker -d ryker
docker exec -i "$stage" pg_restore -U ryker -d ryker --exit-on-error < "$scratch/database.dump"
```

Before switching, compare row counts and the latest schema migration in the stopped
controller's database and the restored copy. If a check fails, stop the staging container
and restart the original controller with `dc start ryker`. On success, in the same shell:

```bash
docker stop "$stage"
docker rm "$stage"
dc stop database
dc run --rm --no-deps -T --entrypoint sh database -ec '
  test "$(cat "$1/PG_VERSION")" = 19
  test ! -e /var/lib/postgresql/19/docker
  mkdir -p /var/lib/postgresql/19
  mv -T "$1" /var/lib/postgresql/19/docker
' sh "$stage_dir"
dc up --detach --no-deps --wait database
dc exec -T database psql -X -U ryker -d ryker -c 'SHOW server_version'
dc start ryker
```

Check `/healthz`, `/readyz`, and the controller version. Keep the private backup and the
original `18/docker` directory. Before accepting new writes, the old checkout and its
original database can be restarted as a rollback. After new writes, rolling back requires
transferring those writes or explicitly accepting their loss. Remove the temporary dump once
the cutover is verified.

## Upgrade

The local upgrade builds from this checkout. Tagged releases also publish the controller
and worker images and a verified archive ([releasing.md](releasing.md)). Check out the
intended release with `git checkout vX.Y.Z` or update main, then run the following commands.

```bash
scripts/compose.sh backup
scripts/compose.sh upgrade
```

After verifying readiness and the exact served version, upgrade pins the release in
`.ryker/compose.env`. It uses an annotated `vX.Y.Z` tag's version or `0.1.0-source.g`
and twelve digits of the commit, with the image `ryker:` and that version.
Upgrade, like install, builds the checkout as it is, so it refuses a checkout with uncommitted
changes, and when the checkout has an `origin` it refuses a HEAD that origin's `main` does not hold.
`start`, `restart` and `restore` never build: they run the pinned image, and fail if it is missing.

Upgrade pulls the pinned third-party images (such as PostgreSQL and the worker's Docker daemon) that
the install lacks, rebuilds the Ryker image from the checkout on the base images it has, stops Ryker and runs the migrations with the new image as a step of
their own, as a deploy does, then starts the replacements and verifies health, readiness and the exact
version header. A migration that fails leaves Ryker stopped; restore the backup taken before. It keeps
the bundled worker that runs, and pins its image in `RYKER_COOP_IMAGE`; only a first upgrade with no
worker running builds one from the Dockerfile's Coop pin. A worker moves with `worker-upgrade`.
Enrolled remote workers are not restarted or modified.

```bash
scripts/compose.sh worker-upgrade
```

moves the bundled worker to the Coop `deploy/compose/coop/Dockerfile` pins, the one place that pin
lives: it builds `ryker-coop:`, the revision's first eight digits and eight of a digest of what the
image is built from (that Dockerfile, the worker's entrypoint and `Box.Dockerfile`, so a change to
any of them reaches every install even with the same Coop), preserves the canonical model sign-in
and prepares the new worker's box on the
live worker's volumes and Docker daemon while that worker keeps working
(`deploy/compose/coop/prewarm.sh`), then acquires an audited fleet drain. New submissions and cleanup
mutations wait while existing commands, model turns and validation finish. The candidate image reads
the live session store through a read-only volume with no network or Docker socket; an unavailable
inspection fails the upgrade instead of claiming the worker is idle. It waits up to ten minutes
(`RYKER_WORKER_IDLE_TIMEOUT`), replaces only the worker, verifies readiness, and then pins the new
image. Graceful shutdown still joins runtime cleanup. On success or failure it resumes only the exact
drain this invocation acquired; a pre-existing or newer operator drain is never cleared. It keeps the
image it replaced as the way back and removes older worker images. Run it on the host of each install,
after `git pull`.

An ordinary resume refuses an upgrade-owned drain so that it cannot start a turn between the
idle inspection and replacement. If the upgrader was killed without running its cleanup, first
confirm that process has stopped. Then release the abandoned drain with
`Ryker.Release.resume_worker_upgrade/3` inside the controller, using that worker's recorded ID,
`drain_requested_by` and exact `drain_requested_at` timestamp. A mismatched identity is refused.

To move new work to another worker while existing workflows finish, use
`scripts/compose.sh worker-stop-admission WORKER_ID OPERATOR_REF`. It excludes that worker from
new placements while preserving existing leases, later turns, checkpoints and cleanup commands.
`worker-start-admission` reopens placement; it does not clear an independent drain. Stopping records
the operator and time; reopening clears that current stop receipt. An upgrade's resume cannot clear
the admission decision. This is separate
from `worker-drain`, which holds undelivered mutations and is appropriate immediately before a
quiescent worker is restarted. Stopping admission does not move or delete retained sessions.

### Placing jobs on remote VMs

Give each worker its own enrollment identity, state directory and Docker engine. Use the same
workspace reference on workers that can run the same jobs. A worker connects outbound to
Ryker and polls for commands. The environment selects the workspace and approved job setup.
Ryker selects an eligible worker in that workspace for each new session. An existing session
keeps its assigned worker.

Machine-aware workers send the Docker engine identity, CPU and memory budgets, and the amounts
still available for Coop jobs. The budgets reserve a quarter for the host. Free capacity reflects
active and warm Coop runtime allocations. During initial negotiation the worker can poll and
receive control responses while new placements wait for its first machine report. Ryker checks
both CPU and memory, including the agent and approved Compose services. Two connectors reporting
the same engine identity cannot register it as two machines.

To accept workers from other machines, set `RYKER_FLEET_ADDRESS` in the installed
controller's `.ryker/compose.env` to its own reachable private IPv4 address (for
example, `RYKER_FLEET_ADDRESS=10.23.0.5` on a VPN). Run `scripts/compose.sh start` to recreate the
controller with the setting. The gateway publishes TCP 4322 on that interface, and
its server certificate includes the address. The bundled worker keeps using the
internal Docker network. Allow the worker VMs to reach that address through your
private network. Without this setting the published gateway remains on loopback.

For a fresh installation using a Coop build ahead of the bundled pin, build the matching
worker image locally and set `RYKER_COOP_IMAGE` on the install command. The installer
records the supplied image in `.ryker/compose.env` and uses it for the bundled worker.

In Settings → Advanced, use the worker connection instructions to issue a separate
invitation for each VM, choosing the same workspace for all members of the pool. Copy
the CA and each worker's invitation to that VM. Start the matching Coop binary with
Docker access on the VM, using persistent local storage:

```sh
coop sessions connect --controller https://10.23.0.5:4322 --ca-file controller-ca.pem \
  --token-file invitation --state /var/lib/coop/sessions
```

From the installed controller directory, submit a prompt to a reviewed environment and
repository. The caller supplies a UUID so a retry after a lost response can return the original
job. Reusing the UUID for another request returns an error. The command reads up to 12,000 bytes
of UTF-8 prompt text from stdin. The controller's contributor policy determines the source,
model targets, permitted access and runtime setup.

```sh
job=$(uuidgen)
scripts/compose.sh fleet-submit "$job" my-environment my-repository "$(git -C /path/to/target-repo rev-parse HEAD)" < prompt.txt
scripts/compose.sh fleet-show "$job"
scripts/compose.sh fleet-list
scripts/compose.sh fleet-cancel "$job"
```

For a verification run against a reviewed commit or a submitted working copy, set `RYKER_JOB_PURPOSE=verification` on
the submission. The worker can run checks and save task artifacts while Ryker verifies that
the repository still matches its input. For local submissions this includes the unpublished
HEAD, tracked contents and selected untracked files. The default purpose is `implementation`,
which requires a committed source change to finish.

To include unpublished commits and tracked working changes, use the managed repository's
exact approved base commit. Name each additional untracked file explicitly. For example:

```sh
scripts/compose.sh fleet-submit-local "$job" my-environment my-repository /path/to/target-repo "$base_commit" fixtures/sample.bin < prompt.txt
```

Coop leaves the local index and worktree intact. Ryker checks the archive against the
job, repository, commit and controller credential scanner before admitting work.
The assigned worker downloads the encrypted-at-rest input over its authenticated
connection. Project setup changes require approval at the managed source commit.

If `fleet-submit-local` returns `insufficient_storage`, check the controller volume that
holds `/var/lib/ryker`. Both local uploads and worker responses must leave 5 GiB free.
Make room on that volume and retry the same job. A storage refusal happens before
Ryker reads the archive or admits the job.

Use `fleet-list [PAGE]` for submissions, `fleet-workers [PAGE]` for reported slots, CPU,
memory and disk, and `fleet-events JOB_UUID [PAGE]` for the job's retained worker events.
Pages include the filtered total and page count. Each event names its worker, session and
placement generation. A worker's last heartbeat dates its measurements. A job waiting to retry
reports its last error and next attempt in `fleet-show`.

For private service images, pin the approved Compose image by digest and provision it
on each eligible worker before submission, or configure that worker's Docker credential
helper for read-only pulls from the registry. The controller's model account settings
apply to model traffic. They do not provision registry credentials. A replacement worker
needs access to the same image digest. Store database seeds with the project or supply
a separately managed database when the job needs data after worker replacement.

Use `fleet-services JOB_UUID` to inspect the active job's frozen Compose services and their
declared TCP ports. Each service reports whether its container exists on the assigned worker.

Read retained stdout and stderr with `fleet-service-logs JOB_UUID SERVICE CONTAINER [CURSOR]`.
Copy the service name and container ID from `fleet-services`. Pass the returned cursor to
read the next page or check for new output after `at_end`. A replaced container or a
rotated continuation requires a fresh read of the retained history.

For a private HTTP or WebSocket preview, run
`scripts/compose.sh fleet-forward JOB_UUID SERVICE PORT` and open the printed URL.
The job must declare the TCP port in its frozen Compose `expose` list. The worker needs
the network image for its current Coop version (`coop net setup`). The preview listens
on a random loopback port and hostname for ten minutes. Ctrl-C closes it. The controller
also closes the connection when the job ends or its placement or worker identity changes.
The preview gives service-issued cookies a private name and host scope. Credentials saved
for the Ryker console stay on the console origin.

Use `fleet-show` to see the last saved checkpoint's time, commit and placement generation.
A null checkpoint means the controller has no saved working copy for this source. Changes
the worker made after the saved point may be lost when its VM disappears.

If the worker disappears before saving a checkpoint, a pushed PR can supply a recovery
point. First cancel the old job and fence the disconnected worker with `worker-revoke`.
Reconcile any pending publication in the configured repository. Open the surviving PR,
note its full head SHA and confirm its changes are the work you intend to resume. From
a checkout of that repository, verify the configured origin and current PR ref before
submitting. The following example stops if PR 42 moved or disappeared.

```sh
(
  set -eu
  pr=42
  expected=FULL_REVIEWED_HEAD_SHA
  repo=/path/to/target-repo
  git -C "$repo" remote get-url origin
  current=$(git -C "$repo" ls-remote --exit-code origin "refs/pull/$pr/head")
  test "${current%%[[:space:]]*}" = "$expected"
  scripts/compose.sh fleet-submit "$(uuidgen)" my-environment my-repository "$expected" < recovery-prompt.txt
)
```

Include the old job ID, original instruction, PR number, verified head and remaining checks
in the recovery prompt. The new job has its own episode and reviews the recovered code against
current policy. Native conversation state, unsaved edits and service volumes stay on the
old VM. Updating the original PR requires its normal publication authorization.

After a writable job saves its checkpoint, run
`scripts/compose.sh fleet-checkout "$job" /path/to/target-repo /path/to/results`.
Install the matching Coop CLI locally. The command prints the path of a new private
checkout inside the existing results directory. It verifies the checkpoint, reconstructs
the Git history, and restores tracked and untracked changes there. Your target repository
supplies the base Git objects, any upstream commit the worker rebased onto, and the objects
for each initialized submodule. It keeps its current edits and index. The result remains
available after worker loss while the controller retains its encrypted checkpoint.

For build outputs, have the job write the named reports or binaries inside its own
Coop task's `artifacts/` directory. These files travel with its saved checkpoint
even when the task directory is gitignored. List them with
`scripts/compose.sh fleet-artifacts "$job" /path/to/results`. Pass relative file names
after that directory to retrieve them, for example `junit.xml` and `dist/program.zip`.
The JSON receipt includes the checkpoint, content digests, sizes and media types.
Retrieval creates a private directory and requires only the controller's retained
checkpoint. The worker and a local clone can both be offline.

To use a smaller worker, set both `RYKER_JOB_CPU_MILLIS` and `RYKER_JOB_MEMORY_MIB`
on the submit command. For example, 500 and 512 reserve half a CPU and 512 MiB per
container. The agent and each approved sidecar count separately. The defaults
are 1.5 CPUs and 2.75 GiB per container for repository jobs. A warm routing session
uses 2 GiB and can run alongside a repository job without sidecars on a stock
4-vCPU, 8-GiB worker. Submission accepts 10–4000 millicores and 6–8192 MiB
and caps those requests at the worker job defaults.
The controller freezes the request on submission. Reusing its ID with different
resources fails.

The optional commit argument must be a full Git SHA available in the managed repository. Omitting it selects the reviewed repository default.

Each submission owns a Work episode. Status includes the current turn and the latest retained
accepted response. A running job may still be settling after a cancellation request. An idle
worker in the selected workspace picks up a suitable assignment when resources are available.

A job selects a provider, model and account from its frozen targets. Configure that account on
the controller in **Settings → Models**. Workers receive a short-lived grant for a specific
job and use Ryker's proxy. The account's concurrency setting limits simultaneous provider
requests across workers, and a provider rate-limit response can put the account into cooldown.

### A worker pool on Docker

`scripts/worker-pool.sh install` runs the pool as Compose project `ryker-worker`
on the installation's existing Docker engine, beside the controller and retained worker.
It uses the operator's `DOCKER_CONTEXT`, `DOCKER_HOST`, or current Docker context, then records
that endpoint and daemon identity so later desktop or shell changes cannot redirect the pool.
The host's `flock` or `lockf` serializes changes to the private pool state. The controller image's
Elixir runtime handles enrollment and upgrade decisions. The pool uses named volumes and shares
the engine's image cache. The operator controls the engine's disk, CPU and RAM limits.
The existing job-runtime sidecar runs as a container in the pool's Compose project.

The pool owns `ryker-worker_state`, `ryker-worker_config`, `ryker-worker_docker` and
`ryker-worker_socket`. A private ownership label prevents another installation's volumes
from being adopted. The pool joins the existing `ryker_default` network, so the stored worker
URL and public CA remain unchanged. Native session state stays separate from the retained worker.
Provider credentials stay in Ryker.
Moving an existing pool requires a quiescent custody transfer.

Installation enrolls a new `ryker-pool` identity with admission held before its first heartbeat.
It copies only the public CA, prepares the box and qualifies filtered networking while the old
worker continues. Configure each account listed by status in **Settings → Models**, inspect
`scripts/worker-pool.sh status`, then run `scripts/worker-pool.sh activate`.
Activation releases only its exact bootstrap hold, then stops new admission on `ryker-compose`.
Existing sessions remain on the retained worker; retirement requires an empty custody inventory.

The optional watchdog checks pool enrollment and capacity. Invalid identities are preserved and reported.
Docker's restart policies bring the pool back when the selected engine starts. An explicit start is
`scripts/worker-pool.sh start`.

`scripts/worker-pool.sh upgrade` prepares the pinned worker image, waits for controller
and native quiescence under its own exact drain, then replaces only the pool worker. The pool
keeps its current and previous images. The retained worker’s image cleanup also protects the pool’s
current, previous and pending image pins. Commands explicitly select the saved Docker endpoint,
regardless of later shell settings.

Controller-only backups remain supported. Full backup, full restore, uninstall and destroy are
refused while a separate pool exists because those archives do not contain its custody. Preserve
both workers' volumes, the controller environment and the private worker-pool state. There is no
automatic bulk session migration or full pool restore, and no command here deletes retained work.

An operator can schedule `scripts/auto-upgrade.sh` on any deployment host. Set
`RYKER_UPGRADE_REF` in its `compose.env` to the branch of `origin` the installation follows.

It moves only forward: a branch that does not build on the commit that runs is refused. It deploys the committed controller image, then upgrades workers when the commit pins another Coop. Automatic upgrades
take no database snapshot or sign-in copy and never restore data automatically. If deployment
fails before replacing a healthy release, the previous checkout and pin stay and the commit is
tried again after half an hour (`RYKER_UPGRADE_RETRY_SECONDS`). If the release stopped, deploy a
fixed release or explicitly restore a manual backup; automation waits for the next push.
If the new release is ready but its later live acceptance fails, it keeps running with its
matching source and pin; the failed check is reported and worker upgrades remain retryable.
A worker that did not move leaves Ryker on the new release and is retried independently.
A busy lifecycle lock leaves the attempt for the next round. Attempts are recorded in
`~/.local/state/ryker-upgrade/upgrades.log`; readiness reports the version actually running.

Once the new release is ready, deployment prunes older commit images (`ryker:0.1.0-g<commit>`).
It keeps the current and previous image plus two additional recent builds by default
(`RYKER_KEEP_IMAGES`), and preserves tagged releases and other manually named tags.

A worker image built another way, for example from a Coop checkout ahead of the pin, is named in
`RYKER_COOP_IMAGE` by hand, and its Coop may keep the worker's state in a schema an older pinned
Coop refuses. Inside the worker's own Docker, the entrypoint removes the box bases of older Coop
builds and the images nothing is tagged as.

Repository knowledge checks contributor guidance, commitlint/commitizen configuration,
commit-message hooks and CI/release checks for commit naming rules. It also reads up to 30 recent
commit subjects at the same pinned default-branch commit. Written rules cite their source file;
habits inferred from history are labeled as observations, with two or three actual examples,
never as enforced requirements. Merge commits cannot support those observations. The sample is
saved with the run, so later commits do not change the evidence for an existing document. Changes
to naming configuration or commit-message hooks trigger the usual knowledge refresh.

Repository knowledge runs with filtered networking: the model reaches its provider and nothing
else. Coop takes a filtered job only on a Docker daemon that `coop net setup` qualified, so the
worker's entrypoint runs it before the worker connects, and the worker's image carries the Docker
CLI and Buildx from its daemon's own image, which setup builds with. A failed setup is logged
(`docker logs ryker-ryker-coop-1`) and leaves only filtered jobs refused; the next worker start
tries again.

If Coop reports that a native account was removed while checking the network rules, check
which account the worker validated. A restricted job using controller credentials needs a
worker that honors those credentials during network checks. Repeating network setup cannot
restore a revoked account. Keep the restricted policy in place. Ryker keeps the last model
document or builds a file outline, then waits for the next daily check. After fixing the
worker, use **Refresh knowledge** to retry immediately. Weekly reviews use the same policy.

For read-only Work observations with controller credentials and no allowed destinations,
Ryker requires the worker to advertise `controller-tools-relay` at version `2`. Version 1
could exceed the Unix socket path limit during filtered startup. The Coop connector
checks its local session daemon for that capability. Upgrade the daemon and
connector together. The build number alone cannot establish support. If a later poll
withdraws the capability or reports a different version, Ryker revokes the placement.

When the first observation of an automated Slack alert stopped on the exact removed-account
refusal, Ryker can start setup once more after a compatible worker becomes available.
It verifies the original transfer and the recorded absence of a remote session or prompt.
The alert must still be current and unacknowledged, with no new input or unsettled effects.
The replacement keeps the same read-only limits. A second refusal remains visible.

The same restriction applies if the worker refused the controller tools URL before
starting the box or Ryker could not fit the active inputs into the briefing before
submission. Ryker permits one fresh observation after either failure. It checks the
exact failure, terminal or absent turn receipt, prior transfers and worker support.
A recorded tool call, model usage, candidate, delivery or unresolved operation keeps
the failure blocked. Only the removed-account setup refusal may precede that failed
attempt.

If that replacement then failed to open the relay socket, Ryker checks both launch
failures in order and verifies every transfer back to the original stop. Only the
recorded socket error after the URL refusal or briefing overflow qualifies. The
new observation cannot post a Slack message. A repeated socket error stays blocked.

For a silent observation to settle, every cited record must support the outcome
and match output inspected on this turn. If a candidate mixes those observations
with reports, Ryker identifies the reported references and asks for a correction
within the existing validation budget. A Slack message alone cannot prove a
recovery. Ryker never discards a citation to accept a result. Missing evidence,
contradictions and unverified outcomes stay open.

An older controller closed a first candidate that mixed a Slack report with
independent evidence. After the verified socket failure above, Ryker can open a
fresh, restricted observation once. It verifies the archived candidate, the
closed session, every citation and the absence of other records or external
actions. The old result stays unaccepted. The replacement must gather its own
evidence and pass normal validation.

The observation uses the current plan even when an old goal has fallen outside
recent history or a correction has invalidated a citation. Its state alone
cannot prove the result. A request to measure health can be answered by a
verified failure. A request to restore service still needs proof of recovery.

If the first observation after the verified socket failure omitted a completed
required check, Ryker can replace that observation once. Every goal must be
a read-only check or schedule completed before the observation began. The
closed attempt must have returned no citations, written no records and taken
no external action. Ryker checks its frozen briefing and candidate before
starting a fresh restricted read. An observation already given the current
plan cannot use this path.

A new observation can see when the earlier reply in its briefing was delivered.
Ryker checks the Slack receipt against the saved reply, destination and thread.
That timestamp proves only the earlier delivery. Elapsed timers can still appear
open until the original measurements are verified and the turn settles. The model
must distinguish limitations already disclosed from outstanding promises. It
must still cite measurements from a fresh read, even if the earlier reply was
delivered. One empty first answer on such a completed schedule can get a scope
correction. A second empty answer stays open.

A closed observation made without this delivery proof can follow the verified
missing-goal stop above once. Ryker checks both empty answers, the exact prior
delivery, completed read-only goals, retained independent reads, elapsed timers
and absence of active subscriptions. The replacement cannot send a message or
start another replacement.

For a worker-protocol change, first verify that the bundled-worker build pin or supplied image
actually speaks the new protocol, and plan the worker and controller cutover together. The normal
Ryker-only deploy does not upgrade Coop. Do not run a broad Compose upgrade against a controller
that cannot speak to the worker it would start; preserve waiting conversations through an explicit
transition or close them through the audited lifecycle before removing their old execution path.

## The schema baseline

Every Ryker schema starts from one migration, `20260926100000_baseline`: it creates the schema
that the 116 migrations before it built until 2026-09-26 (`priv/repo/schema/baseline.sql`), and
newer migrations follow it. There is nothing before it to roll back to; going back means
restoring a backup.

A database migrated through those earlier migrations already has that schema, so it records the
baseline as applied instead of running it, once, before its first upgrade past 2026-09-26:

```bash
scripts/compose.sh backup
docker exec ryker-database-1 sh -c 'psql -U "$POSTGRES_USER" -d "$POSTGRES_DB" -c \
  "INSERT INTO schema_migrations (version, inserted_at) VALUES (20260926100000, now())"'
```

A database re-baselined this way keeps its older rows in `schema_migrations`, so an earlier image
started against it still finds nothing to run.

A release refuses to start on a database that a newer release has migrated, and names the newer
migrations. Restore the backup taken before that release, or upgrade to that release again.

## Backup and restore

Create a backup while the project is running:

```bash
scripts/compose.sh backup
```

The helper pauses Ryker while it captures a consistent PostgreSQL dump, private state volume
(including encrypted checkpoint bodies), and the generated environment containing decryption
keys. A full backup also stops the bundled worker and its Docker daemon while it captures
`worker-state.tar.gz`: model sign-in, identity, session records, private generation anchors and
their working copies and pinned repository bases in one hardlink-preserving archive. Old state
copies and temporary files are omitted. Changing files fail this quiesced snapshot.
Previously running services restart on success or failure; services already stopped stay stopped.
Worker leases use their normal expiry rules during this maintenance window; allow time for large
bodies to copy. Use `backup --controller-only` for a controller deployment: it leaves the worker
and its daemon running, and captures only database, encrypted controller state and environment.
A deploy takes no backup. Before a migration that might need undoing, take a controller-only
backup immediately before deploying: a restore needs the archive's release image, and deploys
prune older images. Manual and explicitly scheduled backups share
`.ryker/backups/ryker-latest.tar.gz`. A successful snapshot replaces the previous archive and
removes older archives; a failed capture or replacement preserves them. Each archive is written
under a hidden name and renamed once it is whole. Store this owner-only archive as sensitive material.

A full restore moves current worker contents into `.restore-held.*` directories on their original
volumes before installing the archived state. Those directories preserve newer work for rescue;
they are outside active custody and excluded from subsequent backups. Do not delete them until
the restored work and any newer uncommitted changes have been reconciled. Controller-only restore
leaves worker volumes untouched.

Copy the current archive to another disk before replacing it if you need to keep it.

To schedule backups, run `scripts/scheduled-backup.sh` from your scheduler with the checkout's
Docker context and CLI on its PATH. It captures controller custody and replaces the rolling archive.
It retries a busy lifecycle lock five times, one minute apart. Other failures propagate to the scheduler.
`scripts/status.sh` reports the newest archive.

A controller snapshot includes saved encrypted checkpoints, not every current worker file.
A full `scripts/compose.sh backup` pauses all writers while capturing worker files and can exceed
100 GB; take it explicitly in a maintenance window.

Restore with:

```bash
scripts/compose.sh restore .ryker/backups/ryker-latest.tar.gz
```

Restore refuses an archive whose encryption keys (`RYKER_CHECKPOINT_KEY`, `RYKER_CREDENTIAL_KEY`)
differ from an existing installation's. `restore FILE --controller-only` leaves worker custody
untouched even if the archive contains it; automatic controller rollback uses this mode before
resetting the checkout. Old worker archives that omitted the generation hardlinks are refused
for full restore, before stopping anything, and remain available for explicit controller-only
recovery. The state-tools token may differ: a backup taken before
the token was rotated restores, and the current token stays. With no
existing installation state it restores the archived roots first, unless another checkout's
installation already owns this host's database volume. It pins the release the backup was taken
on, so restoring that controller backup rolls the deploy back; that release's image must be on this
host, or the restore stops before changing anything. It then checks the archive before
changing anything: it must hold the database dump, the environment and the encrypted files, and the
dump must read. Only then does it stop Ryker, restore the database beside the live one, and swap
the restored copy in once it is whole; the database Ryker ran on before stays as
`ryker_before_restore` until the next restore. A restore that fails leaves the previous database
as it was and Ryker stopped. It then restores the private state and, when the archive holds it,
the worker's state, starts the pinned image without
building anything, and verifies the exact running version. A missing, wrong or damaged root must
fail; never generate a replacement key for an existing database.

Before the database swap, restore invalidates the archived worker certificates, enrollment
invitations, active placement leases and model grants. It preserves checkpoints and unresolved
model charges. External Git tokens already issued keep their provider-set expiration. Every
restored worker starts with admission held. For a separate VM, stop the connector and set aside
its `identity.json` in private storage, issue a fresh `worker-token` for the same worker and
workspace, then restart it using the existing session state and the new invitation. Verify its
heartbeat and release the hold with `worker-start-admission WORKER_ID OPERATOR_REF`. A full
restore re-enrolls the bundled worker from the restored volumes. A controller-only restore leaves
worker disks with their operators for this recovery step.

### Rotating the state-tools token

`RYKER_STATE_TOOLS_TOKEN` signs the token each turn gets for Ryker's tools, and the cursors of a
memory search. Rotate it when it may have been seen: replace it in place and start Ryker again.

```bash
sed -i '' "s|^RYKER_STATE_TOOLS_TOKEN=.*|RYKER_STATE_TOOLS_TOKEN=$(openssl rand -base64 32 | tr '+/' '-_' | tr -d '=\n')|" .ryker/compose.env
scripts/compose.sh start
```

On Linux, `sed -i` takes no `''`. Nothing is printed, and `start` recreates only the Ryker
container. A running turn keeps its tools, since Ryker finds a turn's token by its stored digest;
a memory search's next-page cursor handed out before the rotation is refused as invalid. Backups
taken before the rotation still restore.

## Destruction

Stopping Ryker is recoverable. Deleting volumes and keys is not. The destructive path requires an
explicit phrase:

```bash
RYKER_DESTROY_CONFIRM=delete-ryker-data scripts/compose.sh destroy
```

This removes the Compose volumes and generated environment. It cannot recover encrypted
credentials, checkpoints or historical evidence without a backup. The helper says exactly what it
removed after the operation.

## Signing in

Everyone who opens the console signs in, on this host too: a tunnel's requests reach Ryker the
same way a browser here does. A link signs one person in once, and that browser stays signed in
until 30 days after it was last used. Ryker keeps links and sessions only as digests of their
tokens.

- Ryker's operators get a link in Slack: they send Ryker `/ryker sign-in`, or open Ryker's App Home
  and press **Open the console**. The link works for 15 minutes. The operators are the people
  chosen on Integrations › Slack, and the workspace's admins unless that page turns them off.
- Anyone signed in can invite someone outside Slack on Settings › Access. The invite link works
  once, within 7 days, under the name it was given.
- On this host, `scripts/compose.sh sign-in` prints a link that works for an hour. The installer
  prints one that opens setup.

Settings › Access lists the browsers signed in and signs any of them out. Ryker has no roles:
everyone signed in can see and change everything in this install.

The browser keeps its cookie for 30 days, and Ryker writes it again at most once an hour while the
console is in use, so quitting the browser doesn't sign anyone out. The cookie is signed with a key
derived from `RYKER_CREDENTIAL_KEY`, so signing in lasts through restarts, deploys and upgrades. A
new credential key signs every browser out.

For local browser access, use `http://127.0.0.1:4321` (or the configured control port).
HTTP page requests at `localhost` open the same path and query at `127.0.0.1` before
sign-in: those hostnames have separate cookies, which otherwise makes switching addresses
look like a lost session. Health checks, API requests and form posts are not redirected,
and published HTTPS addresses keep their own host and sign-in. An IPv6-only listener
uses `[::1]` instead of `127.0.0.1`.

Styles and browser scripts share a content-addressed asset directory. A deploy
that changes those files cannot reuse a CDN's older bundle. A tab still running
the previous bundle stays disconnected instead of receiving incompatible page
updates. Use **Reload page** when ready; Ryker does not automatically reload and
discard unsent attachments or interrupt a message being sent.

A service that publishes the console can name a person too, and then nobody needs a link: a token
Cloudflare Access signed, at the published address, or Tailscale Serve's `Tailscale-User-Login`,
at a `*.ts.net` address. Serve's headers aren't signed, so Ryker ignores them anywhere else: through
another tunnel, anyone could send them.

## The console through Cloudflare

A Cloudflare Tunnel carries the console to people outside your network, such as another company's
team, without opening a port on this host. In Cloudflare Zero Trust, Networks › Tunnels: create a
cloudflared tunnel and run the install command it shows on this host. Give the tunnel a public
hostname, such as `ryker.example.com`, whose service is `http://localhost:4321`. Then set the
address in `.ryker/compose.env` and run `scripts/compose.sh start`, which recreates the container
with it:

```bash
RYKER_CONTROL_PUBLIC_URL=https://ryker.example.com
```

The links Ryker posts now open that address, and people sign in there as anywhere else.

Cloudflare Access is optional. With it, Cloudflare signs people in with Google (or a one-time code
sent to their email) before they reach the console, and Ryker signs them in from its token:

1. Settings › Authentication: add Google as a login method. It needs an OAuth client from Google
   Cloud whose redirect URI is `https://<team>.cloudflareaccess.com/cdn-cgi/access/callback`.
   Access's built-in one-time PIN needs no setup.
2. Access › Applications: add a self-hosted application for the tunnel's hostname, with a policy
   that allows the people or email domains who may use the console. The application's overview
   shows its audience (AUD) tag.
3. Add to `.ryker/compose.env`, then run `scripts/compose.sh start`:

```bash
RYKER_CLOUDFLARE_ACCESS_TEAM_DOMAIN=<team>.cloudflareaccess.com
RYKER_CLOUDFLARE_ACCESS_AUD=<the application's audience tag>
```

Ryker checks each request's Access token and records what each person changes under their email.
A request without one signs in with a link, as anyone else does.

## Health and recovery

Provider rate limits keep incoming messages and running tasks queued. Ryker releases their leases
and retries until the provider accepts work. After a provider ends a turn on a limit, the waits
grow from 1, 2, 4 and 8 minutes to a 10-minute cap. HTTP 429 responses wait a minute by default.
These waits do not spend the host's failure attempts. A terminal provider turn gets fresh operation
keys on retry; an HTTP 429 while submitting or saving reconciles the same operation. A completed
answer stays saved while its checkpoint waits. Sign-in failures still require operator attention.

When Slack or GitHub rate-limits a reply, reaction, action or weekly report, Ryker keeps the
same delivery reference and waits at least as long as the provider requests. If no delay is
available, it waits at least 30 seconds. These waits preserve the remaining delivery attempts.

| Endpoint | Meaning |
| --- | --- |
| `/healthz` | the process can use PostgreSQL |
| `/readyz` | configured runtimes are alive and due custody is making progress |
| `/metrics` | queue, lease, delivery, placement and retention measurements |

A busy fleet can still accept requests into the durable queue. When every compatible worker
is busy, `ryker_coop_fleet_saturated` is 1 and `ryker_coop_fleet_eligible_workers` is 0.
Check the free and total slot metrics together. If a machine reports CPU and memory, the
worker also needs room for a default job. Placement checks the exact job and reservations.
Saturation alone leaves `/readyz` healthy. Missing or stale workers, required machine reports
that never arrive, storage refusal across the fleet and stalled queues still fail readiness.

The next free worker takes eligible Work in order of the episode's last update, with bounded
head starts for live requests. Incidents get 30 minutes and people get 15. Deep investigations
and reruns of deployment verifications get 10 minutes, active deployment checks get 5 and
other investigations get 2. Routine deployment-readiness checks keep their original time.
Older requests can therefore outrank newer ones. Running work keeps its lease and delivery
has its own queue. New learning, self-analysis, repository knowledge and weekly review runs
yield the last default-sized slot to waiting admission or Work for up to 15 minutes. They can
use idle capacity when nothing is waiting.

When readiness fails, inspect `scripts/compose.sh status`, then `scripts/compose.sh logs`. In the UI,
inspect the failed request and its exact custody phase before retrying a visible effect. Do not edit
leases, operation keys, receipts or episode rows by hand; the typed retry and reconcile controls
preserve the fences that make recovery safe.

Learning keeps its logical attempt and start budget while a native session create is refused for
storage. Only an exact failed-create receipt with no session or submission permits a fresh physical
create key. The original receipts remain, and the first model submission starts its own execution
clock. Cleanup reads creation evidence in bounded cursor batches; many proven refusals are not
conflicting evidence, and any unresolved or crossed ownership still protects the copy.

Run `scripts/watchdog.sh` from your monitoring system to check readiness, the pinned version,
the Compose services and blocked work. It records alarms in its log and writes them to stderr.
Set `RYKER_WATCH_REMOTE` in `compose.env` to check additional origins, separated by
spaces, such as `RYKER_WATCH_REMOTE=https://ryker.example.com`. Only `/readyz` is public at such an
address, so the watchdog asks that, keeps strikes and repeats for each install on its own, and
says when one is ready again. It also reads the version that answer names: once a day while an
install runs a commit that this checkout's `main` has left behind, and the oldest commit it lacks
is older than a day (`WATCHDOG_REMOTE_LAG_HOURS`), it says how many commits behind it is.

`scripts/doctor.sh` checks this checkout and host for the faults that each once cost an afternoon:
Docker not answering, the test PostgreSQL not as `compose.test.yml` says, test databases and gate
locks that stopped runs left, a stopped run's work in the shared test database, `deps` or `.elixir`
turned into links, worktrees that no longer exist, and
a worker behind the Coop the Dockerfile pins. `--fix` repairs what is safe without a person; it never
restarts Docker, the install or a worker, nor touches the live database.

`scripts/status.sh` answers what runs where in one screen, read-only: `main` and whether it is
pushed, CI's run on it, this checkout's install (the version it serves against `main`, the version
`compose.env` pins, the bundled worker and newest backup), and the readiness and version of
each origin in `RYKER_WATCH_REMOTE`.

Docker's restart policies bring Ryker back when the host's Docker engine starts. The operator owns
engine startup, disk placement, monitoring and scheduling. On hosts upgraded from older macOS
installs, transfer any schedules you use to your scheduler and verify a backup and engine restart
before unloading their old Ryker LaunchAgents. An old external-disk login job invokes a retired
script. Configure the engine's startup against the correct disk before retiring that job.

### Slack is connected but incoming messages have stopped

The connection indicator checks the Socket Mode connection. Slack can keep that connection
open while event subscriptions are off. Compare the last Slack input in Ryker with a later
message in a joined channel. Check its author, thread and the channel's participation setting
to establish whether Ryker should have received it.

Match the Slack app ID to the affected installation. In the app's **Event Subscriptions**,
check **Enable Events** as well as the subscribed bot events. If delivery should be active
and the switch is off, re-enable it and reload the page to verify the saved setting. Opening
Ryker's private App Home triggers an event and Ryker publishes a fresh view. Verify ordinary
message ingestion separately by matching the next eligible message to its inbox receipt.

## Using a Coop preset for Models

A preset is a Coop recipe: a lead model and the roles it can call. Build one under **Settings →
Models → Presets** with **Add preset**. Name it, choose the lead's models the way each kind of
work's models are chosen, a model, a reasoning effort and an account per row with fallbacks
in order, then add each role: its name, what it does, its models, when the lead should call it
and, if you like, its instructions. A role gives a second opinion (Coop's `consult`), does the
work it's given and may change files (`delegate`), or works inside the lead's own session
(`native`, one model on the account every lead model uses). The lead and its roles share one
sign-in per provider, so every model of one provider in a preset uses the same account. Ryker
saves the recipe `coop presets NAME --export-job` would print for the same choices.

Each model's account must be listed under **Settings → Models → Model accounts**, with its
access saved in Ryker. Workers use temporary job-bound proxy access. A preset whose account was removed from that list says **Not
offered** and isn't offered until the account is listed again.

Under **Settings → Models → Other work**, **Initial PR reviews** sets the model and fallback
order for a fresh review requested by assignment, label or a comment addressed to the App.
Automatic rechecks use **Standard work**. New installations start with GPT-6.3 Astra at
high effort for the first pass. Upgrades copy the current **Deep work** models and accounts
once. If a review preset is selected, upgrades copy **Standard work** instead to keep pending
reviews on their original settings. Choose Astra on workers with
Codex 0.177.0 or later and an account that has access to the model.

**Reasoning effort** follows the model in each row, including preset leads and roles.
The current Claude models and GPT-5.6 and newer Codex models offer **Max**. Codex also
offers **Ultra** on those models except Luna. **Persistent** is available only on
GPT-6.3 Astra. GPT-5.5 and unrecognized custom models go up to **Extra high**.
If a different model cannot use the previous effort, choose a new one before saving.
Changing model settings affects new jobs only.

Model choices come from **Settings → Model prices**. A saved price does not grant
provider access. Keep the worker clients and controller proxy routes in sync when
upgrading. The bundled worker has its own `scripts/compose.sh worker-upgrade` step.
Check each remote worker separately.

When a preset is available, **Code reviews** and **Code changes** offer it as an option.
A review preset covers every round and can have only read-only roles. Choose **Use separate
models** to return to the initial review and Standard work settings. **Contributor work
models** keeps code changes on Contributor work's models and fallback order. Confirmed
changes use the code-change choice and the existing publication approval.

A preset's page edits it in place; its name can't change. New jobs read the saved recipe and
pin it with their sources; jobs already admitted keep their role instructions. A preset that
code reviews or code changes use can't be removed until another is chosen there. Jobs that use a
recipe require a worker advertising `job-preset:1`.

## Local routing model

Ryker can try a small model you run yourself on routing, beside the provider model, to see
whether it could route as well (Settings › Models › Local routing model). This is phase 1, shadow
mode, and it only measures: routing always decides with the provider model and never waits for the
local one.

**What shadow mode measures.** With the mode at Compare in the background, each routing decision
Ryker accepts from the provider queues one comparison. One lane later sends the local model the
exact prompt the provider answered, with routing's response contract as structured output
(`response_format` `json_schema`), one question at a time. Each call is cut off after 120 s; an
unreachable model is asked again after 30 s, 2 min and 8 min, then given up. The answer goes through
routing's own checks, and it agrees when it would make Ryker do the same next: the same action,
earlier work, relation to that work, kind of work, repository, branch or commit, and emoji. The
words of a quick reply and the reason are not compared. Its page, See how it compares on the Local
routing model card in Settings › Models (`/settings/models/local-routing`), shows how many
comparisons ran, how many answers were valid and how many agreed, the median local time beside the
provider's, what the provider spent on those messages and the part of it on messages the local model
agreed on, the latest disagreements, and the latest answers routing's checks refused with why, such
as earlier work that was never offered; each opens its request. Comparisons are operational data and
leave with their message's bodies.

**Turn on comparisons.** Run an OpenAI-compatible chat server that supports structured output
and provides at least 16k tokens of context. In Settings › Models › Local routing model,
choose Compare in the background and enter the endpoint and the model name the server lists.
For a server on the Docker host, use an address such as `http://host.docker.internal:11434/v1`.
The server receives the routing prompt, including the message and its conversation. Use HTTPS
outside a private network.

An upgrade stops the former bundled model and disables comparisons addressed to its private
Compose hostname. Remove the obsolete `routing-model` value from `COMPOSE_PROFILES` in
`.ryker/compose.env`. Choose your own endpoint to resume comparisons. The Models page keeps
historical results.

**Phase 2, the cascade, is not built.** The local model would answer first, and routing would fall
back to the provider model when the local answer is invalid or unsure, or for work that needs the
larger model. The agreement phase 1 measures, and what the provider spent on the messages the local
model agreed on, say whether that is worth building and what it would save.

## Voice messages

Ryker reads Slack voice messages, and audio or video sent to Chat, as the words spoken in them.
Compose runs whisper beside Ryker on the CPU: `whisper` writes the words with large-v3-turbo, and
`whisper-detect` hears the language with whisper's small model. Ryker cuts a recording at its
pauses, hears the language of the whole, and writes it half a minute at a time, since whisper reads
30 seconds at a time however short the audio. In Docker on an M3 Pro each of those passes takes
about 15 s: a 7-second message took 21 s and a 33-second one 40 s. Given the language of the whole,
large-v3-turbo still wrote an English sentence in a Ukrainian message in English, and garbled two
words of Spanish.

A recording gets 90 seconds whichever model reads it, and the servers three quarters of that, about
two minutes of speech on the CPU. Routing waits three minutes for a message's words, two
recordings' worth. When whisper cannot be reached, fails, answers something Ryker cannot read, or
runs out of its time, Ryker's own model inside its container reads the recording in the time left,
so no voice message is lost to a stopped, upgraded or slow service; the log says
`whisper service ...` with the reason. That model is whisper's base, quick and good with English,
and weak with other languages: it wrote a message that went from Ukrainian to English to Spanish as
Russian and Portuguese.

**Several languages.** Name the languages people speak here in `.ryker/compose.env` and run
`scripts/compose.sh start`:

```bash
RYKER_VOICE_LANGUAGES=uk,en,es   # two-letter codes
```

With several named, Ryker hears each part of a recording on its own and reads it in its own
language, chosen among them, preferring the language of the whole recording: whisper is sure of a
whole recording and unsure of a few seconds of it, and read short Ukrainian parts as Portuguese,
Croatian or Russian until the choice was narrowed. Neighbouring parts in one language are written
together. Each language detection takes about 3 s on an M3 Pro CPU. In one mixed-language
recording the small model identified a Spanish sentence as English.

On a Mac that previously ran Ryker's voice services through launchd, verify a Compose
transcript after upgrading. Then unload `ai.emisar.ryker.whisper` and
`ai.emisar.ryker.whisper-detect` from the user's launchd domain and remove their two
plist files from `~/Library/LaunchAgents` so they stay stopped at the next login.

## Search by meaning

When a message arrives, routing looks for the earlier work it may belong to. By words and
identifiers alone it misses a message that says the same thing in other words, or in Ukrainian or
Spanish about work discussed in English. Compose runs a multilingual embedding model (bge-m3) beside
Ryker as `embeddings`, and routing also searches by meaning.

Ryker computes a vector for each request as its text changes, in the background, four requests at
a time, and one for each message as it arrives: in Docker on an M3 Pro a short message took 0.3 to
0.7 s. While the model is down, or a message's vector takes over 3 s, routing searches by words and
identifiers, each request's "How" card says why the search by meaning did not run, and the
watchdog alerts. Any server that answers the OpenAI embeddings API works: set
`RYKER_EMBEDDINGS_URL` in `.ryker/compose.env`, and `RYKER_EMBEDDINGS_MODEL` when its model is not
bge-m3. Changing the configured model queues retained requests for reindexing in the same
four-request batches. Only vectors from the current model participate in search by meaning.
Routing can still find the other requests by words and identifiers while reindexing runs.

## Weekly report

Settings › Weekly report shows the shared day, time and zone for this installation. Each Work
environment starts off. Invite Ryker to a Slack channel, then choose the channel, tick the box,
and save in that environment's row. An upgrade keeps the old schedule and sent records. Enable
the environments that should post. Pending reports that combined environments are held after the
upgrade.

Use **Preview** in an environment's row to see its last seven days. **Send test report** uses that
environment's saved Slack channel, even if scheduled reports are off. The test appears in Slack
as a preview and leaves the week's scheduled delivery available. A disconnected or unjoined
channel cannot receive a report.

The digest uses the environment saved on the input or the work that produced each result, even if
a Slack channel is later reassigned. It includes the week's pull requests, message and reply
activity, current waits, feedback, learning and estimated costs when available. It excludes
activity with no saved attribution and keeps the existing public-source rules.

Each enabled environment posts at most once per calendar week. A restart resumes each delivery
independently, and an outage catches up the latest missed week. Once queued, a report keeps its
original content and destination. A Slack delivery refusal appears on Failures.

## Names that still say responder

The product is Ryker. A few names remain `responder-*`: wire names Coop workers or webhook senders
own, which change only with the other party, and identities stored data already carries:

- the state-record identity `responder-state:v1`, which Ryker still hashes into every state write's
  operation id, so a write retried across a deploy finds the record it made instead of making two;
- webhook signature and event headers beginning `x-responder-`;
- the `responder.publication_lifecycle.v1` event type.

These compatibility contracts are not product branding and must not be renamed independently.


## Improvement flywheel

Invoke the repository's `/flywheel suggest` to review a period and offer improvements, or
`/flywheel auto` to select and deliver Ryker improvements within the invocation's authorized
scope and limits. Its primary subject is Ryker itself: the quality of its answers, decisions,
evidence retrieval, follow-through, interruptions and cost. It reviews real trajectories, including
apparently successful work, then proposes changes to Ryker's code, prompts, settings and tools.
Ryker's own reliability repairs are in scope, but do not substitute for that behavioral review.
Recommendations to change the infrastructure Ryker monitors belong to a separate operational
review. When weekly reporting is enabled, its advisory model review contributes
operational recommendations from saved evidence, as described below.
The [skill](../.agent/skills/flywheel/SKILL.md) documents the workflow; its
[operator protocol](../.agent/skills/flywheel/references/commands.md) documents each command.

`scripts/flywheel.sh REQUEST.json` sends one JSON request through stdin to the installed
release. `catalog` and `report` are read-only. Processing records live in PostgreSQL and are
included in the normal backup: source coverage, reviewed record versions, proposals, decisions,
Coop task links and outcome checks. It neither writes human feedback nor installs a scheduler.
The local Mix equivalent is `scripts/elixir-mix.sh ryker.flywheel REQUEST.json`.
On the contributor machine, `scripts/flywheel.sh collect` reads Sentry, Prometheus or a local JSONL export using Elixir and the contributor’s curl proxy and trust settings. `scripts/flywheel.sh tasks` reconciles the local Coop queue under the existing task lock. The collector reads the installed run’s window and cursor from the supplied file. Task reconciliation sends its updates to the installed ledger.

Each source retains its own gaps. Resuming rotates the lease so a stale writer cannot advance
the run. Source bodies remain in their owning stores; the ledger keeps identifiers and
pseudonymized technical proposals. It deliberately preserves coverage and decisions across
source retention so declined work does not return every week. Keep raw exports under ignored
`.ryker/flywheel/`, restrict permissions and remove them when the pass ends.

A selected task may belong to Ryker, the operator, or both. Operator prerequisites remain in
**For you** rather than entering the agent queue; completion releases dependent Ryker work.
Shipped work stays pending until later evidence supports improvement, regression or insufficient
traffic. A completed pass is an analysis receipt, not a claim that all its proposals shipped.

### Retiring a quarantined worker record

Cleanup automatically retires a quarantined routing pool record after verifying that it was
never assigned a request, has no workspace, and is idle. Ryker records that the worker kept
the copy and its history. Retry cleanup on an older failure to apply the same check.

A quarantined record is not a deleted working copy. The local host operator can
retire an episode-owned read-only record through `Ryker.Release.quarantine/2`,
or a retired, unused Work or routing pool record with no message or model-run owner.
The worker keeps its files and history; Ryker records that retained outcome and
leaves the episode's human question or event wait unchanged. Its next legitimate
work trigger can create a fresh session generation. Writable copies, background
model sessions, active work, pending publications and uncertain worker commands
are refused by this recovery path.

First inspect the exact remote session with a durable fleet `api_request` command
(`GET /v1/sessions/<id>`) on its current placement. Keep that command's ID and the
returned revision. Recovery requires its successful authenticated receipt to match
the local session's external reference and saved job authority; a manually copied
JSON response is not proof.

Call the installed release with `Ryker.Release.quarantine({:request, attributes})`.
The atom-keyed attributes are `session_id`, `placement_id`, `placement_generation`,
`remote_session_id`, `expected_revision`, `inspection_command_id`, `actor_ref` and
`action_ref`. Repeating the same action is idempotent; changing its request is
refused. The request records its intent and queues record-only retirement without
waiting for network I/O inside database locks.

Call `Ryker.Release.quarantine({:settle, action_ref})` to reconcile the durable
command. `{:ok, :waiting}` means no terminal receipt is available. A matching
retirement receipt records `quarantined_copy_retained`; ordinary retention does
not overwrite it or claim the files were removed. An explicit stale-revision or
non-quarantined-session refusal restores prior custody. An uncertain response
stays pending and cannot create a replacement until reconciled. Busy owner locks
return `:quarantine_custody_busy`; retry the same action after its owner settles.

### Weekly operational recommendations

Ryker prepares one advisory review per enabled Work environment and scheduled interval
using the configured learning models. It can include up to
three recommendations about the monitored systems, separate from the Flywheel
skill that improves Ryker itself. It does not run infrastructure commands or
apply the recommendations. The source-free worker can reach its model provider
only; no repository or controller tools are granted.

The review uses at most 80 already-delivered public answers (80 KB of evidence)
from joined, non-shared Slack channels, limited to answers produced by the report's
Work environment. Links point to those exact messages. Missing, forgotten, expired, private and shared sources
are excluded; omissions are disclosed. The destination must be a known joined
internal channel. A channel audience change revokes derived review content.
These are historical suggestions, not a new live health check.

One frozen review owns its single model turn and resumes that same operation
through restarts or uncertain responses. Disabling or reconfiguring reporting
prevents new submissions while the existing remote custody is reconciled.
The ordinary report waits at most five minutes and omits unavailable review
content. Later results never rewrite a queued report. Explicit forgetting
and retention redact copied review/report content while preserving delivery
and stop receipts. A preview never starts a model review.

If reviewed evidence is forgotten or expires, unsent review prompts are fenced immediately.
Transport copies already sent to a worker remain pending erasure until reconciliation proves
the remote turn stopped; the saved prompt and report are already redacted. After stop proof,
Ryker scrubs the copied transport text and removes body files, retaining only custody identities
and fingerprints. The ordinary file sweep retries interrupted cleanup. Weekly provider narration
is not retained as a separate text copy.


### Keep a reviewed learned topic in history

Learning activity shows messages ready for learning and messages still waiting for their request to finish. The queue clock starts when both routing and work finish. For example, a request that took two weeks to answer starts its learning wait when the answer settles.

Use `Ryker.Knowledge.keep_as_history(topic_id, reviewed_version)` for a routine receipt that a human has reviewed. It returns `:ok` for the reviewed revision and `{:error, :stale}` if the topic changed or was forgotten. A history-only topic keeps its revisions and sources, remains available to explicit searches, and is omitted from new automatic briefings. Later revisions stay history-only. Open a topic in Memory → Learned to choose **Keep as history** or **Use in briefings** after reviewing its current version. Automatic topics, original excerpts, and passively learned personal profiles containing email addresses or credentials are withheld from briefing recall. Other profile preferences remain usable in their original scope. Check the owning provider for current pull request, deployment and incident status. Existing Work submissions keep their original contents.
