# Testing Ryker

Ryker has separate deterministic, model-evaluation, release, and live-acceptance boundaries.
No one command proves all four.

## Runtime and tool requirements

| Environment | What Ryker uses there |
| --- | --- |
| Controller image | Elixir/OTP runs the application. Bandit and Phoenix (LiveView and HTML) serve the console. Ecto SQL and Postgrex use PostgreSQL. Finch and Mint WebSocket handle outbound requests and sockets. Jason encodes JSON, YAML Elixir reads project and skill files, and Tz supplies IANA time zones. |
| Controller executables | Git fetches managed sources over HTTPS, including submodules declared with SSH URLs. The image omits the OpenSSH client. FFmpeg prepares voice for the Compose detector and transcriber. The controller's bundled whisper.cpp CLI provides the fallback. The pinned native `vl-convert` executable renders charts offline with bundled fonts. The controller runs on Debian 13 (Trixie). |
| Install and recovery host | Shell runs the Docker Compose lifecycle. Python's standard library handles storage, worker pools and probe timeouts, including when the controller is down. The watchdog and doctor share the timeout code. |
| Model builds | The controller image supplies standalone Elixir for image reuse and build decisions. The host runs Docker Compose and the Python storage preflight. |
| Browser and public site | The console and public pages use HTML, CSS and JavaScript. Phoenix supplies its browser client through the Hex dependencies. Node builds the public site and runs the JavaScript tests using its standard library. The optional visual checks use Playwright. |
| Development and CI | JSV checks JSON schemas and LazyHTML inspects rendered pages. Credo and Sobelow run static checks. Hex itself audits the lock. The evaluation trend reader uses Elixir and Jason. The agent hook uses host Python. Release CI and the status script use the GitHub CLI’s built-in JSON filter. |

## Focused development tests

Run the owning ExUnit file while editing:

```bash
scripts/elixir-test.sh test/ryker/work/executor_test.exs
```

It runs in the shared, already migrated `ryker_test`. A test that commits for real
(`Ryker.ConcurrencyCase`, `Sandbox.unboxed_run`, `@tag sandbox: false`) leaves its rows there when
its run is killed, and every later claim test then claims them, so a run that names such a file,
or names no file at all, gets a database of its own that it drops at exit
(`scripts/elixir-test_test.sh`). `Ryker.ConcurrencyCase` refuses any other database.

The local PostgreSQL 19 test service uses the Compose project `ryker-kernel-pg19`.
An older checkout can still use the PostgreSQL 18 project, including any evaluation
databases it retained for inspection.

The same commands work inside a Coop box. A box has no Docker, so Coop starts `compose.test.yml`
as the box's sidecar and `.agent/project.yaml` names it in `PGHOST`. The box compiles into
`_build/box`, because the checkout's `_build` belongs to the macOS host and compiled NIFs are per
platform. The chart gate also caches its executable per OS and architecture. On amd64 Bookworm
it runs that executable with a private, checksum-pinned glibc loader under `_build/charts`.
`coop fork merge` runs `make dev-check` in the box before it lands a fork. Coop hides any
path named like a secret (`credentials`, `secrets`, `*.pem`, …) from a box, so no source path may
use such a name; `test/ryker/coop_box_visibility_test.exs` fails on one.

A writable Ryker Work job freezes the project's toolchain, test services and literal environment
from `.agent/project.yaml` at its base commit. Coop builds the selected Dockerfile on the worker
from sanitized source inputs and starts the selected Compose services beside the box. Each job has
its own network and named volumes; data in named volumes survives ordinary turns and goes with
final cleanup. Data in tmpfs or anonymous volumes is disposable.
The box reaches PostgreSQL by the `PGHOST` above and needs no Docker access.

The draft-PR review gets the same project toolchain and runs the frozen `gate:`, `make dev-check`
here. A candidate's `review.compose` and `review.env` can select a separate disposable review stack.
Project `box.env` values are defaults; a candidate's `review.env` overrides them, and explicit
controller and check environment values take precedence over both.
Jobs created before project-runtime support keep their original setup: the fleet's trusted base
(`deploy/compose/coop/Box.Dockerfile`) carries PostgreSQL binaries so `scripts/elixir-test.sh` can
start a private server for those jobs and remove it at exit.

Parallel PostgreSQL tests must use suite-owned conversation and workspace identities. Sandbox
rollback does not release transaction-scoped advisory locks until the test ends, so unrelated tests
must not reuse shared fixture identities. Do not increase production lock timeouts to hide fixture
collisions. `Ryker.Fixtures.Episodes.conversation_ref/0` and `channel_ref/0` give each test its
own conversation, and `Ryker.Fixtures.Learning.inputs!(isolate: true)` its own copy of the
harvested inputs, whose fixed ids and conversation otherwise deadlock two async tests.

A test that needs different configuration calls `Ryker.Config.put_override/2`. The override holds
for the test's process and for the tasks, LiveViews and supervised children it starts, which find
it through `$callers` and `$ancestors`, and it goes when the test ends, so there is nothing to
restore. Code reads configuration through `Ryker.Config`, never `Application`, or the override
never reaches it. Credo refuses `Application.put_env` in lib, evals and test: the application
environment is one table for the whole VM, and a write races every async test reading it. Only
the runtime's own `Ryker.Config.publish/2` writes it, when settings are applied.

`make quick` (`scripts/quick-check.sh`) checks the files changed since HEAD, untracked ones
included, in about ten seconds: one compile with warnings as errors, then side by side format and
Credo on the changed Elixir files, the compile-time cycle check, ShellCheck and the self-test
(`scripts/<name>_test.sh`) of each changed script, the browser tests when a script they cover
changed, and one ExUnit run of the three source audits (public functions, the rename, Slack
identifiers) plus each changed file's owning test: `test/<path>_test.exs`, else the nearest
enclosing module's. The pre-commit hook in `.githooks/` runs `scripts/quick-check.sh --staged` on
what the commit takes; `git commit --no-verify` skips it.

## Deterministic repository gates

Use focused checks for local commits and deploys. For documentation and guidance, check the diff
and affected references. For UI work, check the affected page and run the tests that own any
changed rendering or behavior. CI runs the full suite on pull requests and pushes to `main`.

Use the local repository gate when the change reaches multiple areas and focused checks leave a
specific gap in the evidence needed before deployment:

```bash
scripts/gate.sh
```

It runs `make dev-check` on a snapshot of the checkout: HEAD plus every change in the working tree,
new files included, written through a temporary index and checked out in a worktree under
`~/.cache/ryker-gate` with a build directory of its own, kept between runs so a gate compiles only
what changed. Editing on, other sessions' tests and their compiles cannot change the tree under it.
One gate runs on the host at a time and none beside a model-world eval; a second one waits. The
static checks run first, so a format slip fails in about half a minute. A test file that fails is run
again alone; passing then means the host's load failed it, and the gate says so and passes. Before
that the gate adds up what each partition reported: if ExUnit's totals differ from the failures it
read, if `setup_all` kept tests from running, or if a partition went red with nothing to run again, the
gate fails and says which. A tree that passed once passes again without rerunning. The whole output is
in `~/.cache/ryker-gate/last.log`.

`make dev-check` checks formatting, compilation warnings, that no compile-time dependency cycle exists, Credo,
Sobelow's security checks, migrations, and the ExUnit suite except slow capacity tests, plus the
control-plane JavaScript tests and ShellCheck. Sobelow fails on any finding; a reviewed false
positive carries `# sobelow_skip ["Check"]` with its reason above the function (`.sobelow-conf`). Nothing in it calls a model. Plugs initialize at runtime in development and
tests, as in Emisar, so the endpoint and router do not compile their plugs in; production keeps
compile-time initialization. `make check` also runs the slow capacity tests.

Most of the suite's time is `async: false` modules, which one VM runs one at a time. So the gate
runs every async file together in one VM and deals the serial files across more VMs beside it,
one per two cores; `RYKER_TEST_PARTITIONS` overrides that count. Mix's own `--partitions`
put async files in every VM and overloaded a busy host. The serial files are dealt by the time
`test/serial-times.txt` measured for each, longest first, each to the partition with the least so
far, so the partitions end together (304 s each instead of 285 to 376 s in path order, 2026-10-14);
a new file counts as the median. `make serial-times` measures them again: run it, and commit the
file, when the serial partitions finish far apart. Each VM gets a freshly created database of
its own, dropped at the end. The output shows each partition in turn and ends with the ones that
went red. A test that compiles with a warning fails the gate.

`make coverage` runs the suite with coverage instrumentation and writes the report under `cover/`.
It is not part of any gate.

`make eval-replay` runs the deterministic side of the checked-in scenario bundles with fake
Coop and inert delivery. It does not call a model or an external platform. The same files run
inside `make dev-check`; the standalone target isolates them in their own database.

It also replays the repository-knowledge answers the lane accepted, in
`testdata/repository_knowledge/`. Each case holds one run's exact prompt, answer and written
RYKER.md from `repository_knowledge_runs`, the tree at its commit (`git ls-tree -r -t`) and the
files its commands cite, as the lane read them; the host must write the same RYKER.md byte for
byte. `Ryker.Evals.KnowledgeJudge` scores each answer: every path exists, every command is
written in the file it cites, nothing is pinned to a commit, and it says what the repository is
for, what is in it, where to start and how to build it. The knowledge prompt has no live eval:
one would stage a case's repository as the job's read-only checkout, as a world scenario that
captured a repository is staged (`Ryker.Evals.WorldSource`), and nothing stages the knowledge
cases. `commit-history.json` separately holds subjects harvested from this public repository;
host tests use them to check that a run freezes its history, rejects invented or merge-commit
citations, and labels observed naming habits. These structural tests do not measure whether a
model correctly infers a naming convention.

Use the affected end-to-end journeys when a change touches Slack, incidents, memory, or response
contracts. Run `make product-e2e` for the journey suite, or run it together with `dev-check` when
broader local coverage is warranted:

```bash
make customer-check
```

The full deterministic gate is:

```bash
make check
```

It adds the isolated host replay, the watchdog, deploy, live-acceptance and runtime-release script
self-tests, the accelerated thirty-day retention simulation, the evaluation-trend script's
self-test, and `make deps-audit`. The pinned Hex client checks the locked packages against its
registry and fails on known advisories or retired versions. Run the full gate locally when
you need its release, retention, or capacity checks before CI can supply that evidence.

CI runs the same parts as parallel jobs on pull requests and every push to `main`
(`.github/workflows/ci.yml`): the static checks with the script self-tests and package audits, the
suite in five jobs (`RYKER_TEST_PARTITION` 0 is the async files, 1 to 4 deal the serial files),
the slow capacity tests (`make slow-tests`; every partition leaves them out, so the measured times
that deal the files hold on CI too), the host replay, and the retention simulation, each restoring the compiled dependencies and build
the newest push to `main` saved. `test/ryker/ci_workflow_test.exs` fails when a part of `make check`
has no job.

## Docker cache pressure acceptance

The deterministic storage and acceptance-wrapper tests run in `make watchdog-check`.
To exercise repeated real builds, choose a locally installed Docker-in-Docker image:

```bash
python3 -B scripts/storage_pressure_acceptance.py --image docker:29.10.0-dind-alpine3.24
```

The command inherits Docker's selected context or `DOCKER_HOST`. It resolves the local image
before starting and never pulls one; a missing image fails before creating a container. It starts
one privileged disposable daemon with no network, host mounts or persistent volumes, using
768 MiB of temporary Docker storage and a 1 GiB memory limit. Sixteen builds exercise the cache
budget, then the command removes its daemon and prints the measurements. Failures also attempt
that cleanup. It needs no running Ryker installation and does not operate on its containers.
This proves cache convergence, not retained-session recovery or model behavior.

## Model evaluation

The evaluation runner is a Mix task. It, the `Ryker.Evals` modules and the local Unix-socket Coop
client they drive live in `evals/`, which compiles only in test; the release
check refuses an archive that carries any of them. The scenario corpus, with each scenario's exact
tool catalog, can be compiled without credentials:

```bash
MIX_ENV=test scripts/elixir-mix.sh ryker.eval world-pack
```

Use a dedicated evaluation worker enrolled with a separate, persistent evaluation controller,
never the production controller. `connect` starts the owner-private socket; the per-observation
gateway and disposable database are not the worker's enrollment controller:

```bash
coop sessions connect --controller https://eval-controller.example \
  --token-file /absolute/eval-worker-token --state /absolute/evaluation-coop
```

Provision the controller and enroll the worker separately before running evals. The harness does
not start that controller. The worker needs its own provider login and enough capacity for the
concurrent shards. Select model targets explicitly; the harness computes immutable job digests:

```bash
export RYKER_EVAL_SOCKET=/absolute/evaluation-coop/control.sock
export RYKER_EVAL_JUDGE_TARGET='<provider:model/effort@account>'
export RYKER_EVAL_WORLD_TARGET='<provider:model/effort@account>'
export RYKER_EVAL_BASELINE_TARGET='<provider:model/effort@account>'
```

The world eval also serves the worker gateway the evaluation worker connects to, so it reads that
gateway's settings and nothing else of an installation's: `RYKER_WORKER_PUBLIC_URL`, the four TLS
files (`RYKER_WORKER_CA_FILE`, `RYKER_WORKER_CA_KEY_FILE`, `RYKER_WORKER_CERT_FILE`,
`RYKER_WORKER_KEY_FILE`), `RYKER_STATE_TOOLS_TOKEN`, `RYKER_CHECKPOINT_KEY`, and optionally
`RYKER_WORKER_IP`, `RYKER_WORKER_PORT` and `RYKER_STATE_DIR`. Its databases are on Ryker's test
server (`scripts/test-database.sh`).

The world evaluation exercises the real episode kernel, Work executor, lease-scoped state tools,
semantic repair, and inert evaluation delivery against checked-in deterministic worlds:

```bash
make eval-world-smoke
make eval-world
```

`eval-world-smoke` runs the representative smoke scenarios once. `eval-world` runs the complete
candidate and baseline matrix three times against the same deterministic worlds and enforces the
configured aggregate, per-case, paired-regression, hard-invariant, execution, and cleanup limits.

Scheduled `wait_wakeup` events are bounded checkpoints, not permission to invent a timer.
After settled completion, or when the settled turn retains an active source watch with neither
a poll time nor a deadline, remaining checkpoints are recorded as skipped without another model
turn. An untimed watch stays open; skipping never satisfies a required continuation or other
hard expectation. Timer wakeups still require the exact active subscription and its due window.

Both run through `scripts/elixir-world-eval.sh`, which splits the plan into shards that run at
once. The full matrix runs every scenario three times in the candidate and baseline lanes, 198
observations for the 33 scenarios of 2026-10-07, at about 93 seconds each; when it was 186, one VM
ran them one after another and took 4.8 hours. Each shard is its own
`mix ryker.eval world --shard I/N` VM on its own campaign database and its own worker-gateway
port, which also serves the turn's tools (the configured `RYKER_WORKER_PORT` advanced by one per shard, with the port of
`RYKER_WORKER_PUBLIC_URL` rewritten to match), running the slice it is dealt from the
same ordered plan: scenario/repeat pairs go round-robin, so a candidate and its baseline always
share a shard. `RYKER_WORLD_EVAL_SHARDS` (default 4, also a `make` variable) is the most
shards that run; `mix ryker.eval world-shards` previews how many the plan fills, so
`--repeat 1 --case X` starts one VM, not four. A shard writes its results with no verdict, and
`mix ryker.eval world-merge` joins the partial results into the one report — same shape,
same summary code, same thresholds and exit status as a single run — that the trend tooling reads.
Per-shard logs and partial results sit beside the report in `<report>.shards/`; a shard that
fails fails the run without a merge and leaves them there. Each shard holds a pool of ten
PostgreSQL connections, so the server the campaign databases live on must allow ten per shard
on top of whatever else is connected to it.

The evaluation environment must name `RYKER_EVAL_SOCKET`, `RYKER_EVAL_JUDGE_TARGET` and
`RYKER_EVAL_WORLD_TARGET`; the paired gate also requires `RYKER_EVAL_BASELINE_TARGET`.
Every job has an empty read-only repository, no companions and no project environment or MCP,
except that a scenario which captured a repository reads it as its read-only checkout: the harness
commits the captured files once, with a fixed identity and date, into the eval Coop's own
`job-sources/` beside `RYKER_EVAL_SOCKET` (`Ryker.Evals.WorldSource`), and Work sees that
repository as configured. Nothing is fetched and no GitHub credential exists; a job may name only
a staged `ryker-eval/` source. Only subject turns receive the scenario controller tools; judges
receive none. This does not disable provider-native tools or internet access. The captured files
also reach the model as checked immutable input artifacts, labelled with their provenance.
No production settings are inherited. The evaluation database must be empty. Each observation runs
against its own database, copied from the migrated campaign database its shard creates and always
drops, so no observation sees another's custody and a failed one never stops the rest of the plan.
An observation that passed drops its database; one that failed or faulted preserves it, and both
the shard and the merged run name it at the end for custody inspection.

A scenario may also capture the repository document supplied to its original Work turn in
`world.repository_knowledge`. Its repository and source commit must match the single captured
repository, its content is bounded to 32 KiB, and its SHA-256 must match. The runner seeds that
frozen document into the observation database before Work starts; later human corrections belong
in separate cases. A declared `repository_operator` combines operator guidance access with task
start access to the captured repository only. That combined grant never extends to another actor
or an uncaptured repository.

Detailed reports are written mode `0600` under `$(EVAL_HISTORY)`, which defaults to
`~/.local/state/ryker/eval-history`. Inspect the series with:

```bash
make eval-trend
```

Passing deterministic and model gates does not deploy the runtime.

### Conversational reactions

`MIX_ENV=test scripts/elixir-mix.sh ryker.eval reactions --results /absolute/reactions.json`
replays the user-supplied three-message exchange in
`testdata/admission/reactions/screenshot-exchange.json` through the current Admission prompt and
schema on `RYKER_EVAL_ROUTING_TARGET`, then judges the whole exchange on
`RYKER_EVAL_JUDGE_TARGET`. It needs the same `RYKER_EVAL_SOCKET` as routing replay. Earlier accepted
choices become an inert simulated transcript for the next input; no Slack message or reaction is
sent. The rubric assesses natural participation, repetition, fitting reactions and unsupported
claims, without requiring a fixed emoji for each message. A failed choice, cleanup or judgment
fails the command and preserves its private report. This is model-choice evidence, not live Slack
delivery proof.

### Routing replay

Most Work world scenarios route with a deterministic stand-in. The two routing-tagged scenarios
use the current Admission prompt and host validation on the selected isolated eval lane; they do
not qualify the installation's separate routing model. A change to routing's instructions
or answer contract still needs a routing replay. It asks the routing decisions Ryker kept for training
again, each with the instructions today's routing gives its recorded context and under the
contract its source was offered, rebuilt with today's shapes, on the eval worker. Download the
examples with **Download routing examples** on Settings › Data retention, then:

```bash
export RYKER_EVAL_ROUTING_TARGET='<provider:model/effort@account>'
make eval-routing-replay EXAMPLES=/absolute/routing-examples.jsonl
```

The export is also on the Data retention page. An answer routing could not act on is sent back
for repair, as routing's own is. The report under `$(EVAL_HISTORY)` counts the decisions that stay
the same (the same action, earlier work and relation to it; the words of a quick reply and the
reason are not compared) and lists each that changed or was not answered, by its example. It
compares with what routing decided, not with a right answer: it shows what a prompt change moves,
and whether each move is better is for a person to read on the request's page. The export holds
what people said: keep it outside the repository; the report holds only identities and decisions.

### Thread quick-reply quality

The pseudonymized group-DM case under `testdata/admission/quick-replies/` replays the same
standalone ping with the context the router originally received and with the missing Slack turns
restored. It also checks a fresh greeting, an unresolved reference, and a message the humans sent
to each other. It records route changes and per-case elapsed worker time, and a judge scores the
actual reply text. An unexpected work start or unsolicited verbal reply fails before judging.

Run the fixture on the routing model used by the installation, with a separate judge target and
the dedicated evaluation worker configured above.

```bash
MIX_ENV=test scripts/elixir-mix.sh ryker.eval quick-replies --results /absolute/quick-replies.json
```

### Self-analysis replay

A change to the self-analysis instructions or contract (`Ryker.Improvement.Prompt`) needs a
self-analysis replay. It asks each recorded analysis again, the same evidence under today's
instructions and contract, on the eval worker. The runs are exported from the database, one
`{"run_id", "prompt", "result"}` object per line:

```bash
docker exec ryker-database-1 psql -XAt -U ryker -d ryker -c \
  "select json_build_object('run_id', id, 'prompt', prompt, 'result', result)::text
   from improvement_analysis_runs where result is not null order by inserted_at" \
  > /absolute/analysis-runs.jsonl
export RYKER_EVAL_IMPROVEMENT_TARGET='<provider:model/effort@account>'
make eval-improvement-replay RUNS=/absolute/analysis-runs.jsonl
```

Use the model live analysis runs on (the learning policy's). An answer the host could not keep is
sent back for repair. The report counts the diagnoses that put the fault in the same place (the
same category and step; the words and confidence are reported, not compared) and lists each that
moved. The first recorded run, the task behind PR #2 on 2026-09-30, stayed the same on
`codex:gpt-5.6-luna/high`. The prompts hold what people said: keep the export outside the
repository.

### Eval cases from feedback

Feedback › What to fix lists the requests people were unhappy with, each with Ryker's own
diagnosis of what went wrong (`Ryker.Improvement`), and says what the last seven days brought: the
requests found, by diagnosis, and how many were accepted or dismissed. Accepting one keeps it as an
eval case. GitHub requests are analyzed too but cannot be accepted yet: a world scenario replays
Slack and Chat messages, and the export does not write GitHub events.
**Download eval cases** there writes each
accepted case as a world scenario directory: `scenario.json`, `tool-catalog.json` (the standard
catalog, by reference), `routing.json` (each routing decision's exact prompt and answer) and
`PROVENANCE.md` (what happened, the diagnosis, and what is still to fill in).

The scenario holds the person's messages up to their first negative feedback as its events, with
Slack people, the workspace and channels renamed, and the diagnosis's expectation as its quality
rubric. Move a directory into `testdata/scenarios/`, fill in what its `PROVENANCE.md` lists (the
world's repositories and tool answers, hard and trajectory checks, the actors' authority, and a
recorded good answer with the `host-replay` tag if it should also run in `make eval-replay`), and
run it alone:

```bash
scripts/elixir-world-eval.sh ~/.local/state/ryker/eval-history/feedback.json \
  --case feedback-20260927-3f2a9c1b --repeat 1
```

## Release qualification

```bash
make release-check
```

This runs the deterministic gate, then builds the immutable Elixir release archive and checks it
structurally: the bytes match their trusted digest before anything is listed or extracted, every
path is safe, the executable, every migration in the tree and the license `release-assets.txt`
names are present, no development dependency ships, and the archive starts and
loads its migration module, `Ryker.Release`. Signing remains CI-only because keyless Sigstore uses GitHub's OIDC identity. Neither
qualifies nor deploys the running installation; `scripts/deploy.sh` does that (see the project
instructions, "Finish by deploying").

## Live acceptance

Offline checks cannot prove that the current Slack workspace, Coop worker, provider account,
policies, and deployed release agree. The opt-in acceptance lane runs inside the deployed `ryker`
container, against the installation's own durable settings and database, and posts only to an
existing joined, non-Connect channel named `#test` or ending in `-test`:

```bash
make live-acceptance LIVE_CHANNEL=C0123TEST
```

`scripts/elixir-live-acceptance.sh` runs
`docker compose exec ryker /opt/ryker/bin/ryker eval 'Ryker.Acceptance.Live.run_from_env!()'`
with the channel and `RYKER_LIVE_TIMEOUT_SECONDS` (default 600) as the container's environment.
Nothing is copied out of `.ryker/compose.env`, no second Ryker runs, and the lane requires the
running release to report the version it was built as. Name the test channel in `compose.env` as
`RYKER_LIVE_CHANNEL` and `scripts/deploy.sh` runs the lane after every release it makes ready; a
release that fails it keeps running, and the deploy says so and fails.

The lane injects uniquely identified synthetic configured-operator inputs because a bot token
cannot impersonate a human. It asks for work in the environment the test channel runs in, as
the product resolves it, and refuses a channel that runs in no environment. It does not start a second Slack socket or product runtime. The proof
requires two settled turns in one episode, one Coop session, the exact root thread, nonempty rendered
replies, and typed external receipts.

This automatic lane does not confirm offers or exercise mutating authority. Use the manual
qualification journeys below for broader product qualification, and keep deployment and live proof
distinct in the handoff.

## Manual qualification

These are the user-boundary journeys that no automatic lane covers. Run them after the
deterministic gates, with disposable channels, repositories and records. A journey is complete only
when both the visible platform effect and its durable Episode/Work/Delivery record agree; the
control plane's request timeline is the record to check after every visible effect. Skip the
journeys whose integration is not configured in this installation.

- **Direct conversation** (`/conversations`): ask for a concise answer, then a follow-up that depends on it and
  confirm one conversation with continued episode lineage. Answer a material question and confirm
  the same task session resumes. Upload a bounded text file and an image, then ask for one generated
  image. Ask Ryker to react to your message and post once more, and confirm both stay in the
  conversation with no Slack traffic; a reaction you add to a reply is recorded as feedback and
  starts no turn. Confirm a harmless
  task, inspect its diff/timeline/evidence/handoff, and exercise readiness, explicit draft
  publication and the delivery check. Confirm a local incident and read its postmortem without a
  Slack room. Restart Ryker while work is pending and confirm custody resumes from PostgreSQL
  without a duplicate reply.
- **Slack threads, cards and emoji**: mention Ryker in an approved test channel and confirm the
  reply stays in the exact thread. Request a task and verify the host-owned offer card, its status
  and progress repaints, Stop, and idempotent button retries. React with configured Unicode and
  custom emoji and confirm one normalized reaction input with no bot-loop echo. Upload a bounded
  attachment and create an incident room; verify authenticated fetch, audience, topic and
  cleanup. Card design is reviewed offline through the Slack-card workflow in
  `.agent/kb/rules/slack-card-design-workflow.md`, not through a runtime preview page.
- **GitHub comments, reviews and reactions**: comment on a disposable issue and verify the reply
  binds to that issue, installation and repository. Request a PR review and verify summaries and
  inline review-thread replies use their exact targets. Add all eight native reactions and confirm
  normalized semantics with idempotent delivery. Edit and delete source comments and verify stable
  item revisions cannot move work to another episode.
- **Universal signed webhook**: send an authenticated JSON object with a unique occurrence ID and a
  stable item ID, using the signing recipe in `docs/elixir-ingress-admission.md`. Confirm the model
  reports observed fields without inventing vendor meaning. Replay the exact request, then a changed
  body under the same ID, and expect duplicate then conflict. Send revision 2 for the stable item and
  verify ownership remains with its original episode.
- **State tools and long-running work**: create evidence, progress, a required goal and a task offer,
  and confirm each typed record is visible exactly once. Offer a memory and a schedule, confirm them
  through their host pages, and verify recurrence and expiration. Exercise input and event waits;
  confirm no worker lease is held while waiting and only the exact trigger resumes. Force one
  semantic correction and one lost response; confirm same-turn repair and exactly-once delivery.
- **Recovery and retention**: restart after a frozen submit, an accepted result and a delivery send,
  and reconcile each exact operation without duplication. Stop running work and verify the exact
  remote turn is fenced before local cancellation settles. Complete work with clean, dirty and
  unmerged workspaces and verify close/discard/retain decisions and rearm controls. Restore a
  database dump into a disposable database and boot the same release against it.
- **Operator workbench**: verify an incident room links its source and investigation episodes,
  lifecycle observations, evidence and sanitized publication state; that a schedule's recurrence,
  authority, destination, next occurrence and dispatched/missed history agree with PostgreSQL; that
  channels and repositories show configuration, membership, continuity and serving worker revisions
  without fetching Git live; and that Configuration and Usage render only allowlisted values, grant
  names, effective models, corrections, tokens, cost and timing.

### Weekly operational review qualification

Use a harvested, pseudonymized evidence manifest with the production `evidence` array. The
focused runner uses the production prompt, schema and parser, a source-free job with provider-only
filtered egress, and one model answer without repair. It reports contract validity; inspect the
returned recommendations to assess usefulness and grounding. It does not send a Slack message.

```sh
RYKER_EVAL_WEEKLY_REVIEW_TARGET='<provider:model/effort@account>' MIX_ENV=test \
  scripts/elixir-mix.sh ryker.eval weekly-review \
  --manifest /absolute/weekly-manifest.json --results /absolute/weekly-review.json
```
