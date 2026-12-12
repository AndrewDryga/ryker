# Ryker Development

## Ryker identity

The product is Ryker. Before branding, UI or naming work, read `.agent/kb/rules/ryker-brand.md`
and the repo-local sources it names. Use supplied artwork and Ryker mint, not the umbrella orange.
The rename shipped on 2026-09-13. The few identifiers that keep the old spelling are contracts
another party owns or identities stored data already carries, listed in docs/operations.md, and
`test/ryker/rename_audit_test.exs` fails on any other.

## Slack-card design and review

Before creating or redesigning Slack cards, read
`.agent/kb/rules/slack-card-design-workflow.md` and `.agent/kb/rules/slack-presentation.md`.
Reuse the native-payload catalog, validate the exact Builder envelope, and include fresh direct
Builder links for each card-design change. Keep preview, visual, integration and deployment proof distinct.

## Pre-v1 replacements are clean cuts

Historical timeline work also follows `.agent/kb/rules/historical-timeline-evidence.md`:
frozen inputs, causal placement and saved outcomes must never be rewritten from later state.

Remove superseded routes and implementations and update every caller, link, test,
and document in the same change. Do not add redirects, compatibility aliases,
legacy fallbacks, temporary dual paths, or staged compatibility migrations.
Preserve user data; removing an old interface does not authorize deleting history.


## Layered contexts

Before writing a context, query, schema, changeset or web module, read
`.agent/kb/rules/elixir-layered-contexts.md`. Ryker follows Emisar's layers
and names: alias the schema and call `Session.Query` and `Session.Changeset`,
in `session/query.ex` and `session/changeset.ex`. The Credo checks it lists
hold the rules.

## The gate

Match local validation to the change. CI runs the full deterministic suite in parallel on pull
requests and every push to `main`.

- For documentation and agent guidance, review the diff and check affected links and references.
- For UI changes, check the affected page in a browser and run the owning tests for changed
  rendering or behavior. For code changes, run the owning regression test and any callers whose
  behavior could change. For example, `scripts/elixir-test.sh test/ryker/work/executor_test.exs:120`
  runs one test, and `scripts/elixir-test.sh --stale` finds tests that reference changed files.
  A test file that commits for real gets a database of its own.
- Use `make quick` for changed-file checks and owning tests. The pre-commit hook runs it on
  staged changes. For a documentation-only commit, the diff and reference checks are sufficient
  and `git commit --no-verify` can skip the runtime hook.
- Run `scripts/gate.sh` locally when a change can reach several parts of Ryker and focused checks
  leave a concrete gap in what needs to be verified before deployment. It runs `make dev-check`
  on an isolated snapshot of the checkout. Run `make check` locally when you need its release,
  retention, or capacity checks before CI can supply that evidence. If a broad run hits host
  contention, rerun the affected files in isolation and use CI for the rest of the suite.
- Run live Slack, Coop, or Emisar acceptance when the changed integration boundary requires it.
  Use focused offline tests to verify the underlying behavior.

Commit runtime changes and run `scripts/deploy.sh` (see "Finish by deploying"). Documentation
and agent guidance changes finish with the checked commit. Avoid repeated credentialed model
evals during ordinary edit-test cycles.

Others commit in this checkout too. An agent that needs a tree of its own makes one with
`scripts/agent-worktree.sh NAME` (from local main, with its own build) and moves main to its
commit with `scripts/land.sh COMMIT`, which refuses rather than overwrite a file someone is
editing. A hook in `.claude/settings.json` (`scripts/agent-guard.sh`) refuses `git stash`,
`pkill` and `killall`, `coop login`, and `compose.sh replay` over SSH, each of which once lost
someone's work, sign-in or install. `scripts/memory-lint.sh` checks the agents' memory notes
against their index and the tree.

The same commands work inside a Coop box: Coop starts the test PostgreSQL as the box's sidecar
and the box builds into `_build/box` (`.agent/project.yaml`, "Focused development tests" in
`docs/testing.md`).

## Every fix carries the test that would have caught it

A fix without a test is a fix with a scheduled return date. On 2026-08-13 eight defects
were found in one day; seven were ordinary deterministic tests nobody had written, and several were
variants of bugs fixed the week before. The diagnosis was never the bottleneck.

So, for anything that reached production:

1. **Write the test first, and watch it fail on the previous commit.** Revert your fix, run
   the test, see it fail for the reason you expect, restore. A test that passes before the
   fix proves nothing, and this catches the common case where the test asserts something
   adjacent to the actual defect.
2. **Assert the behaviour, not the plumbing.** Check the decision before the error so the
   failure message names what went wrong rather than whatever the store said about a write
   that should never have happened.
3. **Name the test after the invariant**, not the function:
   `attempted run survives a newer contextual message`, not `admit triage run`.
4. **Record the cost in the comment.** "Thirty of these in two days, on episodes that then
   spent every attempt they had" is why the test exists; a future reader deleting it as
   redundant needs to know what it is holding shut.

The model's answer is an **input**, not a dependency. Almost every defect here is the host
mishandling a well-formed result — suppression rebuilding a reply it had just cleared, a 409
read as "this work is finished", a whole result discarded because `confidence` was `3`
instead of `"high"`. Reproduce those with a recorded result and a deterministic test double. No
test in `dev-check` may call a model: `make eval-replay` runs its recorded cases in under a
second with no credentials, and that is the standard to hold.

Fixtures are harvested, never invented. `admission_attempts.response` holds hundreds of real
routing answers and `.submission` the prompts that produced them; a Work turn keeps its prompt in
`episode_work_turns.submission` and its accepted result in `.continuation` and
`.delivery_document`. The exact result that broke production is already on disk until retention
prunes it, about 30 days later.

Harvested behaviour is not harvested identity. This repository is public, so a fixture keeps the
exact decision, ordering and malformed bytes that broke production, and carries pseudonyms for
every tenant identifier, identifying resource name, person and third-party build. See
"The corpus is pseudonymized" in `docs/memory-evaluation.md` for the substitution, the three digest
families re-derived from it, and what deliberately survives;
`test/ryker/redaction_audit_test.exs` fails on any real Slack identifier reaching a tracked file.
Private names have no such check, so they are a rule: a client's organization, its repositories,
its people and its hosts never go into a tracked file or a commit message.

### Where each kind of test belongs

- **Host mishandled a valid result** → ExUnit test beside the owning module. Deterministic, no model.
- **Model produced an invalid or unusable result** → `make eval-world`. That is a prompt
  problem, and no amount of host testing fixes it. Run it when prompts, contracts, or
  operation schemas change.
- **The machine stopped working** → no test catches this. `scripts/watchdog.sh` does.

For a prompt wording change, `make eval-world-smoke` is the focused model gate. Run the full
`make eval-world` matrix for contract, schema, operation-list, and release changes. A live fix
uses the local checks that cover the behavior it changes.

The split is diagnostic. When a correction fires repeatedly on one episode, ask which side it
belongs to before writing anything: a correction the model *cannot* satisfy is a host bug, and
a correction it simply *did not* satisfy is a prompt bug. Ranking the recorded corrections by
repeats-per-episode finds both — the worst was 6.6, telling the model to pick from an empty
list of verdicts.

## Finish by deploying

A runtime change is complete when the committed code is running.

The only deployment is the Docker Compose project `ryker` in this checkout; `.ryker/compose.env`
holds its pins (`RYKER_VERSION`, `RYKER_IMAGE`) and its roots, and `scripts/compose.sh` is its
lifecycle. Commit the change, then run `scripts/deploy.sh`. It refuses a dirty tree and a HEAD
that is not `main`'s (pass `--allow-not-main` only on purpose), builds `ryker:0.1.0-g<commit>`
(or the tag's version when HEAD carries an annotated `v` tag) from a clean git worktree of HEAD,
then pauses Ryker, runs the migrations with the new image as a step of their own, and replaces
only the `ryker` container with `docker compose up --detach --no-build --wait --no-deps ryker`,
waits from the host's side for `/healthz`, `/readyz` and the exact `x-ryker-version` header, and
only then pins the new version in `.ryker/compose.env`. It takes no backup: before a migration
that might need undoing, run `scripts/compose.sh backup --controller-only` right before the
deploy (a restore needs the archive's release image, and deploys prune older images). On failure
it prints the container's log tail, stops the unverified replacement and leaves the previous
version pinned. Last it builds and starts the models beside Ryker (voice and search by meaning),
replacing only those whose image or settings changed; Ryker works without them, with less, so a
model that does not start is reported and the release stays.
It also says whether the failed release migrated the database; if it did, the previous image
refuses that schema, so deploy a fixed release or restore that backup with
`scripts/compose.sh restore FILE --controller-only`. PostgreSQL
custody resumes pending admission, Work, delivery, schedule, and remote-worker state after the
normal one-writer restart; there is no canary/promote deployment state. The worktree is removed
whatever happens, and the script ends by saying what is running and how long it took.

A deploy never rebuilds or restarts the bundled Coop worker (`ryker-coop`) or its Docker daemon,
and production Coop workers are enrolled and upgraded independently through the outbound fleet
protocol. Do not make the Ryker deployment restart or install Coop.

Say plainly what is running. "The gate is green" and "the fix is live" are different claims, and
reporting the first as if it were the second sends an operator to debug a Slack failure against
code that is not the code producing it — which is exactly what happened, and why this rule exists.
Never describe something you have not deployed as deployed. `scripts/status.sh` says what runs
where: main and CI on it, this install's served and pinned versions, and every remote install's.

## Files a person hands you

A person can hand you a file with a message: a screenshot, a log, a document. Coop's desktop app
copies it to `.agent/tmp/attachments/` in this checkout (a fork has its own) and names it in the
message by its path from the checkout's folder, so read it there. These files are not part of the
work: never commit one. Copy what a task must keep into that task's `artifacts/`.
