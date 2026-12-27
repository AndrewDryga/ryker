#!/usr/bin/env bash
# Proves scripts/deploy.sh refuses what it must refuse and, against a fake
# Docker and a fake control plane, does its steps in the right order: the
# previous release stopped before the migrations run, the version pinned
# only after the host saw the new release healthy, ready and named in the
# version header, the worktree gone either way, and a failed deploy stopping
# the unverified replacement while retaining the previous pin and log tail.
#
# The pin-after-verification rule is the one that matters most. A deploy
# that pins first and fails later leaves compose.env claiming a version that
# is not serving, which is exactly the "the fix is live" claim this
# repository's rules forbid making without proof.
set -uo pipefail

root=$(cd "$(dirname "$0")/.." && pwd)
work=$(mktemp -d "${TMPDIR:-/tmp}/ryker-deploy-test.XXXXXX")
server_pid=
server6_pid=
cleanup() {
  local pid
  for pid in $server_pid $server6_pid; do
    kill "$pid" 2>/dev/null
    wait "$pid" 2>/dev/null
  done
  rm -rf "$work"
}
trap cleanup EXIT

failures=0
check() {
  local what="$1" expected="$2" actual="$3"
  if [[ $actual == *"$expected"* ]]; then
    printf 'ok   %s\n' "$what"
  else
    printf 'FAIL %s\n     wanted: %s\n     got:    %s\n' "$what" "$expected" "$actual"
    failures=$((failures + 1))
  fi
}

refute() {
  local what="$1" unwanted="$2" actual="$3"
  if [[ $actual == *"$unwanted"* ]]; then
    printf 'FAIL %s\n     unwanted: %s\n     got:      %s\n' "$what" "$unwanted" "$actual"
    failures=$((failures + 1))
  else
    printf 'ok   %s\n' "$what"
  fi
}

# A repository of its own, so nothing here depends on the state of this
# checkout: the script under test is copied in beside the version script it
# calls, and a compose.yml stands in for the project.
repo="$work/repo"
mkdir -p "$repo/scripts"
git init -q --initial-branch=main "$repo"
git -C "$repo" config user.email deploy-test@example.invalid
git -C "$repo" config user.name "deploy test"
cp "$root/scripts/deploy.sh" "$root/scripts/compose.sh" "$root/scripts/compose-lifecycle.sh" \
  "$root/scripts/elixir-release-version.sh" "$root/scripts/elixir-live-acceptance.sh" "$root/scripts/model-services.sh" "$root/scripts/model-builds.exs" "$repo/scripts/"
mkdir -p "$repo/deploy/compose"
cp -R "$root/deploy/compose/models" "$repo/deploy/compose/"
printf 'name: ryker\n' >"$repo/compose.yml"
git -C "$repo" add -A
git -C "$repo" commit -q -m "first"
sha=$(git -C "$repo" rev-parse HEAD)
version="0.1.0-g$sha"
old_version="0.1.0-g$(printf 'a%.0s' $(seq 1 40))"

# A stand-in control plane: /healthz always answers, /readyz answers from
# files the cases rewrite, and every answer carries the version the fake
# Docker "started".
fake="$work/fake"
mkdir -p "$fake" "$work/bin"
node "$root/test/fixtures/compose-console.mjs" "$fake" &
server_pid=$!
# The one other address Ryker lets the console be published on is IPv6
# loopback; a host without one skips the checks that need it.
node "$root/test/fixtures/compose-console.mjs" "$fake" ::1 port6 2>/dev/null &
server6_pid=$!
for _ in $(seq 1 50); do [[ -s $fake/port && -s $fake/port6 ]] && break; sleep 0.1; done
# Never fall back to the real installation's default port if Node failed.
port=$(cat "$fake/port") || exit 1
[[ $port =~ ^[0-9]+$ ]] || exit 1
port6=$(cat "$fake/port6" 2>/dev/null)

# The fake Docker records every call and answers as the Compose project
# would; files under $fake make it fail where a case needs it to.
cat >"$work/bin/docker" <<'SH'
#!/usr/bin/env bash
fake=$DEPLOY_TEST_FAKE
printf '%s\n' "$*" >>"$fake/calls"
case " $* " in
  *" pull "*) [[ ! -f $fake/pull.fail ]] || exit 1 ;;
  *" compose version "*)
    if [[ -f $fake/advance-main ]]; then
      git -C "$DEPLOY_TEST_REPO" commit -q --allow-empty -m "concurrent landing" || exit 1
    fi
    echo "Docker Compose version v-fake"
    ;;
  *" exec -T database pg_isready "*) [[ -f $fake/database.down ]] && exit 1 ;;
  *" exec -T database pg_dump "*) printf 'PGDMP fake dump\n' ;;
  *" exec -T database pg_restore --list "*)
    cat >/dev/null
    [[ -f $fake/dump.unreadable ]] && exit 1
    ;;
  *" exec -T database pg_restore -U ryker -d ryker_restoring "*)
    cat >/dev/null
    [[ -f $fake/restore.fail ]] && { echo "fake: pg_restore failed" >&2; exit 1; }
    ;;
  *" run --rm --no-deps -T --entrypoint tar volume-init "*)
    [[ -f $fake/archive.fail ]] && exit 1
    tar -czf - -T /dev/null
    ;;
  *" run --rm --no-deps -T --entrypoint tar ryker-coop "*)
    # Run the real archive command on fixture volumes. Argument-only tests
    # missed that excluded job sources also held the live fork markers.
    while [[ $1 != ryker-coop ]]; do shift; done
    shift
    arguments=()
    for argument do
      [[ $argument == /var/lib ]] && argument="$fake/volumes"
      arguments+=("$argument")
    done
    tar "${arguments[@]}"
    [[ -f $fake/worker.changed ]] && { echo "tar: coop/agents: file changed as we read it" >&2; exit 1; }
    [[ -f $fake/worker.unreadable ]] && { echo "tar: coop: Cannot open: Permission denied" >&2; exit 2; }
    ;;
  *" run --rm --no-deps -T --entrypoint sh ryker-coop -ec "*)
    while [[ $1 != ryker-coop ]]; do shift; done
    shift
    arguments=()
    for argument do
      [[ $argument == /var/lib ]] && argument="$fake/volumes"
      arguments+=("$argument")
    done
    sh "${arguments[@]}"
    ;;
  *" run --rm --no-deps -T --entrypoint /opt/ryker/bin/ryker ryker eval Ryker.Release.migrate() "*)
    printf 'RYKER_IMAGE=%s\n' "${RYKER_IMAGE:-}" >>"$fake/migrate.env"
    [[ -f $fake/migrate.migrates ]] && printf '20261006000000\n' >"$fake/schema"
    [[ -f $fake/migrate.fail ]] && { echo "fake: a migration failed" >&2; exit 1; }
    ;;
  *" build ryker "*)
    if [[ -f $fake/advance-main ]]; then
      while [[ $# -gt 1 && $1 != --file ]]; do shift; done
      git -C "$(dirname "$2")" rev-parse HEAD >"$fake/built-commit" || exit 1
    fi
    printf 'RYKER_VERSION=%s RYKER_IMAGE=%s\n' "${RYKER_VERSION:-}" "${RYKER_IMAGE:-}" >>"$fake/build.env"
    [[ -f $fake/build.fail ]] && { echo "fake: the image did not build" >&2; exit 1; }
    ;;
  *" up --detach --no-build --wait "*)
    # What the environment says, and what the --env-file compose was given pins.
    env_file=$(sed -n 's/.*--env-file \([^ ]*\).*/\1/p' <<<"$*")
    pinned=$(sed -n 's/^RYKER_VERSION=//p' "$env_file" 2>/dev/null | tail -n 1)
    printf 'RYKER_VERSION=%s RYKER_IMAGE=%s PINNED=%s\n' "${RYKER_VERSION:-}" "${RYKER_IMAGE:-}" "$pinned" >>"$fake/up.env"
    touch "$fake/controller.running"
    # A release that runs its migrations as it boots, before it fails or not.
    [[ -f $fake/up.migrates ]] && printf '20261006000000\n' >"$fake/schema"
    [[ -f $fake/up.fail ]] && { echo "fake: the container did not become healthy" >&2; exit 1; }
    # deploy.sh names the version it starts; compose.sh starts the pinned one.
    [[ -f $fake/up.stale || -z ${RYKER_VERSION:-} ]] || printf '%s\n' "${RYKER_VERSION:-}" >"$fake/version"
    ;;
  # An upgrade can start a candidate before it becomes the durable pin.
  *" up --detach --wait "*)
    env_file=$(sed -n 's/.*--env-file \([^ ]*\).*/\1/p' <<<"$*")
    if [[ -n ${RYKER_VERSION:-} ]]; then
      printf '%s\n' "$RYKER_VERSION" >"$fake/version"
    else
      sed -n 's/^RYKER_VERSION=//p' "$env_file" | tail -n 1 >"$fake/version"
    fi
    ;;
  *" run --rm --no-deps -T --entrypoint sh ryker-coop -s "*)
    printf 'RYKER_COOP_IMAGE=%s\n' "${RYKER_COOP_IMAGE:-}" >>"$fake/prewarm.env"
    cat >/dev/null
    ;;
  *"Ryker.Acceptance.Live.run_from_env!()"*)
    printf '%s\n' "$*" >>"$fake/live.calls"
    [[ -f $fake/live.fail ]] && { echo "fake: no reply in the test channel" >&2; exit 1; }
    ;;
  *" config --format json "*) printf '{}\n' ;;
  *" config --images "*) printf 'model:test\n' ;;
  *" image inspect model:test "*) printf 'verified\n' ;;
  *"Ryker.ModelBuilds.print_plan!"*)
    cat >/dev/null
    for model in whisper whisper-detect embeddings; do
      printf 'reuse\t%s\t%064d\n' "$model" 0
    done
    ;;
  *" up --detach --no-build --no-deps --wait "*)
    [[ -f $fake/models.fail ]] && { echo "fake: whisper did not become healthy" >&2; exit 1; }
    ;;
  *" config --services "*)
    printf '%s\n' database volume-init ryker ryker-coop-docker ryker-coop whisper whisper-detect embeddings
    ;;
  *" up --detach --build --wait "*)
    [[ -f $fake/models.fail ]] && { echo "fake: whisper did not become healthy" >&2; exit 1; }
    ;;
  *" stop ryker "*)
    [[ -f $fake/stop.fail ]] && exit 1
    rm -f "$fake/controller.running"
    ;;
  # Compose 5.5 wrote a good backup and left Ryker down. Its start
  # command requires a completed volume-init container even after removal.
  *" start ryker "*) echo "ryker is missing dependency volume-init" >&2; exit 1 ;;
  " start controller-id "*) touch "$fake/controller.running" ;;
  *" ps --status running --quiet ryker "*) [[ -f $fake/controller.stopped ]] || echo controller-id ;;
  *" ps --status running --quiet ryker-coop "*) echo worker-id ;;
  *" ps --status running --quiet ryker-coop-docker "*) echo daemon-id ;;
  *" logs "*) echo "fake container log line" ;;
  *" ps --all --quiet ryker "*) [[ -f $fake/running.image ]] && echo fake-ryker-container ;;
  *" inspect --format {{.Config.Image}} fake-ryker-container "*) cat "$fake/running.image" ;;
  *"worker_lifecycle(:drain"*)
    [[ -f $fake/drain.fail ]] && exit 1
    printf drained >"$fake/worker.drained"
    echo "RYKER_UPGRADE_DRAIN=2026-10-28T23:59:00.000000Z"
    ;;
  *"resume_worker_upgrade("*)
    [[ -f $fake/resume.fail ]] && exit 1
    rm -f "$fake/worker.drained"
    ;;
  *" inspect --format "*".Mounts"*) echo ryker-coop-state ;;
  *" ps --quiet ryker-coop "*) [[ -f $fake/worker.image ]] && echo fake-worker-container ;;
  *" ps --all --quiet ryker-coop "*) [[ -f $fake/worker.image ]] && echo fake-worker-container ;;
  *" inspect --format {{.Config.Image}} fake-worker-container "*) cat "$fake/worker.image" ;;
  *" sessions quiescence "*)
    # Real candidate inspection failed before this isolation: config startup chmodded the
    # mounted agent directory, which is correctly read-only (2026-10-28 container check).
    [[ " $* " == *" -e HOME=/tmp -e COOP_CONFIG_DIR=/tmp/agents -e TMPDIR=/tmp "* &&
       " $* " == *" --tmpfs /tmp:rw,noexec,nosuid,size=8m "* ]] || {
      echo "make agent directory owner-only: read-only file system" >&2; exit 1;
    }
    [[ -f $fake/quiescence.fail ]] && exit 1
    if [[ -f $fake/quiescence ]]; then cat "$fake/quiescence"; exit 3; fi
    echo '{"active_turns":0,"active_operations":0,"active_sessions":0,"idle":true}'
    ;;
  *" exec -T database psql "*"coop_worker_commands"*)
    [[ -f $fake/inflight.fail ]] && exit 1
    cat "$fake/inflight" 2>/dev/null || echo 0
    ;;
  *" exec -T database psql "*"schema_migrations"*) cat "$fake/schema" 2>/dev/null || echo 20261005000000 ;;
  *" exec -T database psql "*) echo 1 ;;
  *" ps "*) echo "ryker fake running" ;;
  *" image ls "*) cat "$fake/images" 2>/dev/null ;;
  *" image inspect "*) [[ -f $fake/image.missing ]] && exit 1 ;;
  *" volume inspect "*) [[ -f $fake/volume.exists ]] || exit 1 ;;
esac
exit 0
SH
chmod 0755 "$work/bin/docker"
export PATH="$work/bin:$PATH" DEPLOY_TEST_FAKE="$fake"

state="$work/state"
mkdir -p "$state"
export RYKER_INSTALL_STATE="$state" RYKER_READY_TIMEOUT=3 RYKER_DEPLOY_POLL_SECONDS=1

seed() {
  # The installation as the previous deploy left it, and a fake project that
  # still serves the previous version until the fake Docker "starts" a new one.
  rm -f "$fake/calls" "$fake/build.env" "$fake/build.fail" "$fake/up.env" "$fake/up.fail" "$fake/up.stale" "$fake/database.down" \
    "$fake/schema" "$fake/up.migrates" "$fake/image.missing" "$fake/volume.exists" \
    "$fake/migrate.env" "$fake/migrate.migrates" "$fake/migrate.fail" "$fake/models.fail" \
    "$fake/worker.image" "$fake/inflight" "$fake/inflight.fail" "$fake/quiescence" "$fake/quiescence.fail" "$fake/drain.fail" "$fake/resume.fail" "$fake/worker.drained" "$fake/prewarm.env" "$fake/live.calls" "$fake/live.fail"
  touch "$fake/controller.running"
  mkdir -p "$fake/volumes/coop/sessions/job-sources/example/repository-forks/work" \
    "$fake/volumes/coop/sessions/job-sources/example/repository" \
    "$fake/volumes/coop/.local/state/coop/forks/example" "$fake/volumes/ryker-coop"
  marker="$fake/volumes/coop/sessions/job-sources/example/repository-forks/work/.coop-fork-generation"
  anchor="$fake/volumes/coop/.local/state/coop/forks/example/generation.anchor"
  rm -f "$marker" "$anchor"
  printf 'generation-authority\n' >"$marker"
  chmod 0600 "$marker"
  ln "$marker" "$anchor"
  printf 'uncommitted work\n' >"${marker%/*}/dirty.txt"
  printf 'pinned source\n' >"$fake/volumes/coop/sessions/job-sources/example/repository/source.txt"
  rm -rf "$state/backups" "$state/lifecycle.lock"
  printf '%s\n' "$old_version" >"$fake/version"
  printf '200' >"$fake/readyz.code"
  printf 'ready\n' >"$fake/readyz.body"
  cat >"$state/compose.env" <<ENV
# RYKER_GENERATED_ENV - test installation
RYKER_VERSION=$old_version
RYKER_IMAGE=ryker:$old_version
RYKER_DATABASE_PASSWORD=secret-test-password
RYKER_CONTROL_BIND=127.0.0.1
RYKER_CONTROL_PORT=$port
ENV
  chmod 0600 "$state/compose.env"
}

run() {
  local out
  out=$("$repo/scripts/deploy.sh" "$@" 2>&1)
  printf '%s\nexit=%s\n' "$out" "$?"
}

worktrees() { git -C "$repo" worktree list | wc -l | tr -d ' '; }
mode() {
  if stat -f '%Lp' "$1" >/dev/null 2>&1; then stat -f '%Lp' "$1"; else stat -c '%a' "$1"; fi
}
check_controller_stopped() {
  local what=$1
  if [[ -e $fake/controller.running ]]; then
    printf 'FAIL %s\n' "$what"
    failures=$((failures + 1))
  else
    printf 'ok   %s\n' "$what"
  fi
}

# ---------------------------------------------------------------------------
# Refusals come before anything is touched.
seed
out=$(run --bogus)
check "an unknown argument prints the usage" "usage: scripts/deploy.sh" "$out"
check "an unknown argument exits 2" "exit=2" "$out"

printf 'scratch\n' >"$repo/untracked"
out=$(run)
check "a dirty tree is refused" "refusing to deploy a dirty tree" "$out"
check "a dirty tree exits 1" "exit=1" "$out"
refute "a dirty tree reaches no Docker command" "compose" "$(cat "$fake/calls" 2>/dev/null)"
rm "$repo/untracked"

out=$(RYKER_INSTALL_STATE="$work/nowhere" run)
check "a checkout with no installation is refused" "not installed here" "$out"
check "no installation exits 1" "exit=1" "$out"

touch "$fake/database.down"
out=$(run)
check "a stopped database refuses before anything changes" "database container is not running" "$out"
refute "a stopped database leaves the running controller alone" "stop ryker" "$(cat "$fake/calls")"
refute "no container is replaced when the database is down" "up --detach" "$(cat "$fake/calls")"
check "the worktree is removed after a refused deploy" "1" "$(worktrees)"

# ---------------------------------------------------------------------------
# The ordinary deploy from main.
seed
for letter in b c d e; do
  printf 'ryker:0.1.0-g%s\n' "$(printf "$letter%.0s" $(seq 1 40))" >>"$fake/images"
done
{
  printf 'ryker:%s\n' "$version"
  printf 'ryker:%s\n' "$old_version"
  printf 'ryker:1.0.0\nryker:production-audit\n'
} >>"$fake/images"
out=$(run)
check "a deploy from main succeeds" "exit=0" "$out"
check "the deploy names the running version" "ryker $version is running" "$out"
check "the deploy says how long it took" "done in " "$out"
calls=$(cat "$fake/calls")
up_line=$(grep -n 'up --detach --no-build --wait' <<<"$calls" | head -n 1 | cut -d: -f1)
check "the container is replaced with --no-deps ryker only" "--no-deps ryker" "$calls"
# Two cold optional-model builds coincided with container-engine failure.
# A controller deploy must not implicitly rebuild models through `up`.
refute "controller deployment never starts an implicit model build" "up --detach --build --wait whisper" "$calls"
models_line=$(grep -n 'up --detach --no-build --no-deps --wait --wait-timeout 180 whisper$' <<<"$calls" | head -n 1 | cut -d: -f1)
if [[ -n $models_line && -n $up_line && $up_line -lt $models_line ]]; then
  printf 'ok   the qualified models start without implicit builds after the release is verified\n'
else
  printf 'FAIL the qualified models start without implicit builds after the release is verified\n     calls:\n%s\n' "$calls"
  failures=$((failures + 1))
fi
check "the build carries the commit version" \
  "RYKER_VERSION=$version RYKER_IMAGE=ryker:$version" "$(cat "$fake/build.env")"
check "the container runs the image just built" \
  "RYKER_VERSION=$version RYKER_IMAGE=ryker:$version" "$(cat "$fake/up.env")"
check "the deploy pins the new version" "RYKER_VERSION=$version" "$(cat "$state/compose.env")"
check "the deploy pins the new image" "RYKER_IMAGE=ryker:$version" "$(cat "$state/compose.env")"
check "pinning keeps the rest of compose.env" "RYKER_DATABASE_PASSWORD=secret-test-password" "$(cat "$state/compose.env")"
check "compose.env stays owner-only" "600" "$(mode "$state/compose.env")"
# 2026-11-03: every deploy wrote a 0.87 GB backup of the database and encrypted state, ten of
# them that day, and they held 12 GB on a host whose disk ran out that afternoon. A deploy
# takes none; scripts/compose.sh backup --controller-only, run right before it, is the way back.
check "a deploy writes nothing to the backup directory" "files=0" \
  "files=$(find "$state/backups" -type f 2>/dev/null | wc -l | tr -d ' ')"
refute "a deploy dumps no database" "pg_dump" "$calls"
refute "a deploy archives no encrypted state" "--entrypoint tar volume-init" "$calls"
check "the worktree is removed after a successful deploy" "1" "$(worktrees)"
worktree=$(sed -n 's/.*clean worktree at \(.*\)$/\1/p' <<<"$out" | head -n 1)
if [[ -n $worktree && ! -e $worktree ]]; then
  printf 'ok   the worktree directory is gone\n'
else
  printf 'FAIL the worktree directory is gone\n     path: %s\n' "$worktree"
  failures=$((failures + 1))
fi
check "images older than the kept ones are pruned" "image rm ryker:0.1.0-g$(printf 'd%.0s' $(seq 1 40))" "$calls"
check "the oldest image is pruned" "image rm ryker:0.1.0-g$(printf 'e%.0s' $(seq 1 40))" "$calls"
refute "the pinned image is never pruned" "image rm ryker:$version" "$calls"
refute "the previous image is kept for a rollback" "image rm ryker:$old_version" "$calls"
refute "recent commit images stay" "image rm ryker:0.1.0-g$(printf 'b%.0s' $(seq 1 40))" "$calls"
refute "a tagged release is never pruned" "image rm ryker:1.0.0" "$calls"
refute "a hand-made tag is never pruned" "image rm ryker:production-audit" "$calls"

# 2026-10-13: voice and search by meaning run in Compose beside Ryker, which works without
# them, with less. A model that does not start is said, and the verified release stays.
seed
touch "$fake/models.fail"
out=$(run)
check "a model that does not start leaves the deploy done" "exit=0" "$out"
check "a model that does not start is said" \
  "optional model updates or readiness were not fully verified; the controller release stays pinned" "$out"
check "the release stays pinned when a model does not start" "RYKER_VERSION=$version" "$(cat "$state/compose.env")"

# ---------------------------------------------------------------------------
# An image that does not build. On 2026-09-26 mix.exs read a file the
# Dockerfile copied too late, the build failed, and the script blamed the
# container's health and printed the old container's log.
seed
touch "$fake/build.fail"
out=$(run)
check "an image that does not build fails the deploy" "exit=1" "$out"
check "the failure says the image did not build" "did not build" "$out"
check "the failure says what is still running" "$old_version is still running" "$out"
refute "no container is replaced after a failed build" "up --detach" "$(cat "$fake/calls")"
check "the previous version stays pinned after a failed build" "RYKER_VERSION=$old_version" "$(cat "$state/compose.env")"
check "the worktree is removed after a failed build" "1" "$(worktrees)"

# ---------------------------------------------------------------------------
# A pause that fails. Stopping Ryker is the one step between the pause and the
# migrations that can fail, and a deploy that ends there starts the running
# release again. A failed state archive proved this until deploys stopped
# taking backups (2026-11-03).
seed
touch "$fake/stop.fail"
out=$(run)
check "a pause that fails stops the deploy" "exit=1" "$out"
check "a pause that fails starts the existing controller again" "start controller-id" "$(cat "$fake/calls")"
refute "a pause that fails never migrates" "Ryker.Release.migrate()" "$(cat "$fake/calls")"
refute "a pause that fails never replaces the container" "up --detach" "$(cat "$fake/calls")"
check "a pause that fails preserves the old pin" "RYKER_VERSION=$old_version" "$(cat "$state/compose.env")"
rm "$fake/stop.fail"

# ---------------------------------------------------------------------------
# A container that does not come up healthy.
seed
touch "$fake/up.fail"
out=$(run)
check "a container that stays unhealthy fails the deploy" "exit=1" "$out"
check "the failure is named" "FAILED" "$out"
check "the container's logs are printed" "fake container log line" "$out"
check "the previous version stays pinned" "RYKER_VERSION=$old_version" "$(cat "$state/compose.env")"
check "the failure says what is still pinned" "still pins $old_version" "$out"
check "an unmigrated failure says the previous version can start again" "was not migrated" "$out"
check "the worktree is removed after a failed deploy" "1" "$(worktrees)"
check_controller_stopped "an unhealthy replacement is stopped"

# 2026-10-04 review: migrations ran as the container booted, inside the healthcheck's three
# minutes, so a longer data migration failed every deploy and started over. They run as a step
# of their own, with the new image, while the previous release is stopped.
seed
out=$(run)
check "a deploy that migrates succeeds" "exit=0" "$out"
calls=$(cat "$fake/calls")
stop_line=$(grep -n ' stop ryker' <<<"$calls" | head -n 1 | cut -d: -f1)
migrate_line=$(grep -n 'eval Ryker.Release.migrate()' <<<"$calls" | head -n 1 | cut -d: -f1)
up_line=$(grep -n 'up --detach --no-build --wait' <<<"$calls" | head -n 1 | cut -d: -f1)
if [[ -n $stop_line && -n $migrate_line && -n $up_line && $stop_line -lt $migrate_line && $migrate_line -lt $up_line ]]; then
  printf 'ok   migrations run on their own after the previous release stops and before the new one starts\n'
else
  printf 'FAIL migrations run on their own after the previous release stops and before the new one starts\n     calls:\n%s\n' "$calls"
  failures=$((failures + 1))
fi
check "the migration runs the new image" "RYKER_IMAGE=ryker:$version" "$(cat "$fake/migrate.env" 2>/dev/null)"

seed
touch "$fake/migrate.fail"
out=$(run)
check "a migration that fails fails the deploy" "exit=1" "$out"
check "a failed migration says so" "did not migrate the database" "$out"
refute "a failed migration starts no new release" "up --detach --no-build --wait" "$(cat "$fake/calls")"
check "a failed migration keeps the previous pin" "RYKER_VERSION=$old_version" "$(cat "$state/compose.env")"

seed
touch "$fake/migrate.fail" "$fake/migrate.migrates"
out=$(run)
check "a migration that failed part way offers a fixed release" "deploy a fixed release" "$out"
check "a migration that failed part way says to restore before the previous release" \
  "scripts/compose.sh restore FILE --controller-only) before starting $old_version" "$out"
refute "a migration that failed part way names no backup the deploy never took" "pre-deploy-" "$out"

# A release that migrated the database before it failed: starting the
# previous version on that schema is refused, so the way back is a fixed
# release or a backup taken before the deploy.
seed
touch "$fake/up.fail" "$fake/up.migrates"
out=$(run)
check "a failed release that migrated names the migration" "migrated the database (from 20261005000000 to 20261006000000)" "$out"
check "a failed release that migrated offers a fixed release" "deploy a fixed release" "$out"
check "a failed release that migrated says to restore before the previous release" \
  "scripts/compose.sh restore FILE --controller-only) before starting $old_version" "$out"
refute "a failed release that migrated does not offer a plain start" "was not migrated" "$out"

# Migrations that cannot be read leave open whether the release migrated, so both ways
# back are offered, and neither names a backup the deploy never took.
seed
: >"$fake/schema"
touch "$fake/up.fail"
out=$(run)
check "unreadable migrations say so" "migrations could not be read" "$out"
check "unreadable migrations offer a fixed release" "deploy a fixed release" "$out"
check "unreadable migrations restore only the controller" "restore FILE --controller-only" "$out"
refute "unreadable migrations name no backup the deploy never took" "pre-deploy-" "$out"

# ---------------------------------------------------------------------------
# A container that is healthy but serves other code than the commit.
seed
touch "$fake/up.stale"
out=$(run)
check "a version header that is not the commit fails the deploy" "exit=1" "$out"
check "the mismatch names the version that is serving" "version $old_version" "$out"
check "a mismatched version is not pinned" "RYKER_VERSION=$old_version" "$(cat "$state/compose.env")"
check_controller_stopped "a mismatched replacement is stopped"

# ---------------------------------------------------------------------------
# A container that is healthy and the right version but not ready.
seed
printf '503' >"$fake/readyz.code"
printf 'not ready: no_eligible_workers\n' >"$fake/readyz.body"
out=$(run)
check "a release that never becomes ready fails the deploy" "exit=1" "$out"
check "the failure carries the host's own readiness reason" "no_eligible_workers" "$out"
check "an unready release is not pinned" "RYKER_VERSION=$old_version" "$(cat "$state/compose.env")"
check_controller_stopped "an unready replacement is stopped"

# ---------------------------------------------------------------------------
# A HEAD that is not main's.
seed
git -C "$repo" checkout -q -b feature
printf 'branch work\n' >"$repo/feature.txt"
git -C "$repo" add -A
git -C "$repo" commit -q -m "feature"
out=$(run)
check "a branch HEAD is refused" "is not main's HEAD" "$out"
check "a branch HEAD exits 1" "exit=1" "$out"
refute "a refused branch reaches no Docker command" "compose" "$(cat "$fake/calls" 2>/dev/null)"
out=$(run --allow-not-main)
check "--allow-not-main deploys the branch on purpose" "exit=0" "$out"
check "the branch deploy pins its own commit" "RYKER_VERSION=0.1.0-g$(git -C "$repo" rev-parse HEAD)" "$(cat "$state/compose.env")"
git -C "$repo" checkout -q main

# 2026-10-04 review: a backup was written under its final name, so an interrupted one was left
# looking like a good one. Every backup goes through write_backup; the pre-deploy archive held
# this until deploys stopped taking one (2026-11-03).
seed
real_tar=$(command -v tar)
mkdir -p "$work/failing-tar"
cat >"$work/failing-tar/tar" <<SH
#!/bin/sh
case "\$1 \$2" in
  "-czf "*.partial-ryker-*) printf 'half an archive' >"\$2"; exit 1 ;;
esac
exec "$real_tar" "\$@"
SH
chmod 0755 "$work/failing-tar/tar"
out=$(cd "$repo" && PATH="$work/failing-tar:$PATH" sh scripts/compose.sh backup --controller-only 2>&1; echo "exit=$?")
refute "a backup cut short does not succeed" "exit=0" "$out"
check "a backup cut short is never named like a good one" "files=0" \
  "files=$(find "$state/backups" -type f 2>/dev/null | wc -l | tr -d ' ')"

# Lifecycle backup uses the same file custody and restores a paused controller
# on both success and failure, without starting one the operator had stopped.
seed
out=$(cd "$repo" && sh scripts/compose.sh backup 2>&1; echo "exit=$?")
check "lifecycle backup succeeds" "exit=0" "$out"
check "lifecycle backup resumes its writer" "start controller-id" "$(cat "$fake/calls")"
# A full snapshot must quiesce all writers and preserve the real hardlinks.
# An earlier rollback split the private anchors from excluded public markers
# and quarantined 29 retained sessions. Deployment snapshots remain controller-only.
calls=$(cat "$fake/calls")
check "a full backup resumes each paused container in dependency order" \
  $'start daemon-id\nstart worker-id\nstart controller-id' "$(grep '^start ' <<<"$calls")"
start_line=$(grep -n '^start ' <<<"$calls" | head -n 1 | cut -d: -f1)
worker_line=$(grep -n 'entrypoint tar ryker-coop' <<<"$calls" | head -n 1 | cut -d: -f1)
if [[ -n $start_line && -n $worker_line && $start_line -gt $worker_line ]]; then
  printf 'ok   writers resume after the full snapshot\n'
else
  printf 'FAIL writers resume after the full snapshot\n     calls:\n%s\n' "$calls"
  failures=$((failures + 1))
fi
check "the full snapshot stops the worker" "stop ryker-coop" "$calls"
check "the full snapshot stops its workspace writers" "stop ryker-coop-docker" "$calls"
check "the worker archive leaves out earlier copies of its state" "--exclude=coop/sessions.*" "$calls"
check "the worker archive leaves out its temporary files" "--exclude=coop/tmp" "$calls"
backup=$(find "$state/backups" -name 'ryker-*.tar.gz' | head -n 1)
check "lifecycle backup includes encrypted state" "ryker-state.tar.gz" "$(tar -tzf "$backup")"
check "lifecycle backup is owner-only" "600" "$(mode "$backup")"
mkdir -p "$work/roundtrip"
tar -xzf "$backup" -C "$work/roundtrip" worker-state.tar.gz
tar -xzf "$work/roundtrip/worker-state.tar.gz" -C "$work/roundtrip"
node --input-type=module - "$work/roundtrip" <<'JS'
import assert from "node:assert/strict"
import {readFileSync, statSync} from "node:fs"
import {join} from "node:path"
const root = join(process.argv[2], "coop")
const fork = join(root, "sessions/job-sources/example/repository-forks/work")
const marker = statSync(join(fork, ".coop-fork-generation"), {bigint: true})
const anchor = statSync(join(root, ".local/state/coop/forks/example/generation.anchor"), {bigint: true})
assert.deepEqual([marker.dev, marker.ino, marker.nlink], [anchor.dev, anchor.ino, 2n])
assert.equal(readFileSync(join(fork, "dirty.txt"), "utf8"), "uncommitted work\n")
assert.equal(readFileSync(join(root, "sessions/job-sources/example/repository/source.txt"), "utf8"), "pinned source\n")
JS
check "a real archive round trip preserves generation identity and dirty work" 0 "$?"

# Kept outside the backups directory, which each seed clears.
cp "$backup" "$work/whole-backup.tar.gz"
backup="$work/whole-backup.tar.gz"

# Restoring older SQLite onto newer journals/workspaces must never mix generations.
seed
printf 'new receipt\n' >"$fake/volumes/ryker-coop/post-backup-receipt"
printf 'new dirty work\n' >"$fake/volumes/coop/sessions/post-backup-work"
out=$(cd "$repo" && sh scripts/compose.sh restore "$backup" 2>&1; echo "exit=$?")
check "full restore succeeds over newer worker state" "exit=0" "$out"
node --input-type=module - "$fake/volumes" <<'JS'
import assert from "node:assert/strict"
import {existsSync, readdirSync, readFileSync} from "node:fs"
import {join} from "node:path"
for (const [directory, relative, content] of [
  ["coop", "sessions/post-backup-work", "new dirty work\n"],
  ["ryker-coop", "post-backup-receipt", "new receipt\n"]
]) {
  const active = join(process.argv[2], directory)
  assert.equal(existsSync(join(active, relative)), false)
  const held = readdirSync(active).filter(name => name.startsWith(".restore-held."))
    .map(name => join(active, name, relative)).filter(path => existsSync(path))
  assert.equal(held.length, 1)
  assert.equal(readFileSync(held[0], "utf8"), content)
}
JS
check "restore keeps newer state separately from active restored custody" 0 "$?"

# Controller rollback must not rewind a worker that was never upgraded.
seed
mkdir -p "$state/worker-pool"
printf '{}\n' >"$state/worker-pool/state.json"
for action in backup uninstall destroy; do
  out=$(cd "$repo" && sh scripts/compose.sh "$action" 2>&1; echo "exit=$?")
  check "a separate pool prevents incomplete $action" "additional sessions" "$out"
  check "the refused $action has a failing exit" "exit=1" "$out"
done
out=$(cd "$repo" && sh scripts/compose.sh restore "$backup" 2>&1; echo "exit=$?")
check "full restore refuses unrepresented pool custody" "additional sessions" "$out"
refute "refused pool custody operations do not stop any container" "stop " "$(cat "$fake/calls")"
out=$(cd "$repo" && sh scripts/compose.sh backup --controller-only 2>&1; echo "exit=$?")
check "controller-only backup succeeds" "exit=0" "$out"
controller_backup=$(find "$state/backups" -name 'ryker-*.tar.gz' | head -n 1)
refute "controller-only archive has no worker custody" "worker-state.tar.gz" "$(tar -tzf "$controller_backup")"
check "backup restores the paused controller even without the init container" "running" \
  "$(if [[ -f $fake/controller.running ]]; then echo running; else echo stopped; fi)"
refute "controller-only backup does not stop the worker" "stop ryker-coop" "$(cat "$fake/calls")"
refute "controller-only backup does not restart the worker" "start worker-id" "$(cat "$fake/calls")"
refute "controller-only backup does not restart its daemon" "start daemon-id" "$(cat "$fake/calls")"
refute "controller-only backup does not archive worker files" "entrypoint tar ryker-coop" "$(cat "$fake/calls")"
: >"$fake/calls"
out=$(cd "$repo" && sh scripts/compose.sh restore "$backup" --controller-only 2>&1; echo "exit=$?")
check "controller-only restore accepts a full archive" "exit=0" "$out"
refute "controller-only restore does not stop the worker" "stop ryker-coop" "$(cat "$fake/calls")"
refute "controller-only restore does not extract worker custody" "entrypoint tar ryker-coop" "$(cat "$fake/calls")"
refute "controller-only restore does not re-enroll the worker" "prepare_bundled_coop" "$(cat "$fake/calls")"
rm "$state/worker-pool/state.json"
rmdir "$state/worker-pool"

# Old split archives remain usable for explicit controller recovery, but
# cannot silently replace private anchors while retaining the wrong forks.
mkdir -p "$work/split-archive"
tar -xzf "$backup" -C "$work/split-archive"
rm "$work/split-archive/worker-custody"
tar -czf "$work/split.tar.gz" -C "$work/split-archive" .
: >"$fake/calls"
out=$(cd "$repo" && sh scripts/compose.sh restore "$work/split.tar.gz" 2>&1; echo "exit=$?")
check "an old split worker archive is refused" "cannot safely restore worker custody" "$out"
refute "a split archive is refused before stopping anything" " stop " "$(cat "$fake/calls")"

legacy="$work/legacy-backup"
mkdir -p "$legacy"
tar -xzf "$backup" -C "$legacy" database.dump compose.env
tar -czf "$work/legacy.tar.gz" -C "$legacy" database.dump compose.env

# 2026-10-04 review: restore stopped Ryker and dropped the live database before it knew
# the archive could replace it, so a backup without its encrypted files, or a dump that
# did not read, left an empty or half-restored database and no copy of the old one. Both
# are refused before anything changes, and the restore goes beside the live database,
# which is swapped out only once the restore is whole.
seed
out=$(cd "$repo" && sh scripts/compose.sh restore "$work/legacy.tar.gz" 2>&1; echo "exit=$?")
check "a backup without its encrypted files is refused" "encrypted files" "$out"
check "a backup without its encrypted files fails" "exit=1" "$out"
refute "a refused backup stops nothing" "stop ryker" "$(cat "$fake/calls")"
refute "a refused backup drops nothing" "dropdb" "$(cat "$fake/calls")"

# A readable outer archive hid corrupt controller state until after the swap.
seed
printf 'truncated\n' >"$work/split-archive/ryker-state.tar.gz"
tar -czf "$work/corrupt.tar.gz" -C "$work/split-archive" .
out=$(cd "$repo" && sh scripts/compose.sh restore "$work/corrupt.tar.gz" --controller-only 2>&1; echo "exit=$?")
check "unreadable encrypted files fail preflight" "exit=1" "$out"
refute "corrupt state never stops the controller" "stop ryker" "$(cat "$fake/calls")"
refute "corrupt state never swaps databases" "ALTER DATABASE" "$(cat "$fake/calls")"

seed
touch "$fake/dump.unreadable"
out=$(cd "$repo" && sh scripts/compose.sh restore "$backup" 2>&1; echo "exit=$?")
rm "$fake/dump.unreadable"
check "a dump that does not read is refused" "cannot be read" "$out"
check "a dump that does not read fails" "exit=1" "$out"
refute "an unreadable dump stops nothing" "stop ryker" "$(cat "$fake/calls")"
refute "an unreadable dump drops nothing" "dropdb" "$(cat "$fake/calls")"

seed
touch "$fake/restore.fail"
out=$(cd "$repo" && sh scripts/compose.sh restore "$backup" 2>&1; echo "exit=$?")
rm "$fake/restore.fail"
check "a restore that fails keeps the previous database" "previous database is unchanged" "$out"
check "a restore that fails exits 1" "exit=1" "$out"
refute "a failed restore never renames the live database" "ALTER DATABASE ryker RENAME" "$(cat "$fake/calls")"

seed
out=$(cd "$repo" && sh scripts/compose.sh restore "$backup" 2>&1; echo "exit=$?")
check "a whole restore succeeds" "exit=0" "$out"
check "a whole restore keeps the replaced database" "ALTER DATABASE ryker RENAME TO ryker_before_restore" "$(cat "$fake/calls")"
check "a whole restore swaps the restored database in" "ALTER DATABASE ryker_restoring RENAME TO ryker" "$(cat "$fake/calls")"
check "a restore starts the pinned image without building" "up --detach --no-build --wait ryker" "$(cat "$fake/calls")"

# 2026-10-04 review: compose.sh changes into the checkout before it reads its arguments, so a
# backup named relative to where the operator stood was looked for in the checkout instead.
seed
out=$(cd "$work" && sh "$repo/scripts/compose.sh" restore whole-backup.tar.gz 2>&1; echo "exit=$?")
check "a restore finds a backup named relative to where it was run" "exit=0" "$out"

# 2026-10-06: the state-tools token signs only the tool tokens of turns running now, and it is
# rotated when it leaks, as a reviewer's helper printed it on 2026-10-04. Restore compared it
# with the keys that encrypt what a backup holds, so every backup taken before a rotation was
# refused. One from an installation with other encryption keys still is.
seed
printf 'RYKER_STATE_TOOLS_TOKEN=rotated-after-the-backup\n' >>"$state/compose.env"
out=$(cd "$repo" && sh scripts/compose.sh restore "$backup" 2>&1; echo "exit=$?")
check "a backup taken before the state-tools token was rotated restores" "exit=0" "$out"
check "the restore keeps the rotated token" "RYKER_STATE_TOOLS_TOKEN=rotated-after-the-backup" "$(cat "$state/compose.env")"

seed
printf 'RYKER_CREDENTIAL_KEY=another-installation\n' >>"$state/compose.env"
out=$(cd "$repo" && sh scripts/compose.sh restore "$backup" 2>&1; echo "exit=$?")
check "a backup from an installation with other encryption keys is refused" "different encryption keys" "$out"
check "a backup with other encryption keys fails" "exit=1" "$out"
refute "a backup with other encryption keys stops nothing" "stop ryker" "$(cat "$fake/calls")"

# 2026-10-04 review: restore kept the current pin, so restoring the backup taken before a
# deploy started the new release on the old rows, which it migrated forward again. A
# backup from another release pins that release, and one whose image this host lacks is
# refused before anything changes.
seed
pin_line() { sed -n "s/^RYKER_VERSION=//p" "$state/compose.env"; }
sed -i.bak "s/^RYKER_VERSION=.*/RYKER_VERSION=$version/; s/^RYKER_IMAGE=.*/RYKER_IMAGE=ryker:$version/" "$state/compose.env"
touch "$fake/image.missing"
out=$(cd "$repo" && sh scripts/compose.sh restore "$backup" 2>&1; echo "exit=$?")
check "a backup whose release this host lacks is refused" "is not on this host" "$out"
check "a refused restore names the pinned release" "pins $version" "$out"
refute "a restore refused for its release stops nothing" "stop ryker" "$(cat "$fake/calls")"
check "a refused restore keeps the pin" "$version" "$(pin_line)"
rm "$fake/image.missing"
out=$(cd "$repo" && sh scripts/compose.sh restore "$backup" 2>&1; echo "exit=$?")
check "a backup from another release restores" "exit=0" "$out"
check "the backup's release is pinned" "$old_version" "$(pin_line)"
check "the restore says which release it pinned" "Pinned Ryker $old_version" "$out"
check "the backup's release starts" "PINNED=$old_version" "$(tail -n 1 "$fake/up.env")"

# 2026-10-04 review: install wrote compose.env even when openssl produced nothing, since sh
# has no pipefail, and every later run then reused the empty database password and keys.
seed
rm "$state/compose.env"
mkdir -p "$work/broken-openssl"
printf '#!/bin/sh\nexit 1\n' >"$work/broken-openssl/openssl"
chmod 0755 "$work/broken-openssl/openssl"
out=$(cd "$repo" && PATH="$work/broken-openssl:$PATH" sh scripts/compose.sh install 2>&1; echo "exit=$?")
check "install refuses secrets openssl did not make" "did not generate" "$out"
check "install without secrets fails" "exit=1" "$out"
if [[ -e $state/compose.env ]]; then
  printf 'FAIL install without secrets writes no compose.env\n'
  failures=$((failures + 1))
else
  printf 'ok   install without secrets writes no compose.env\n'
fi
refute "install without secrets starts nothing" "up --detach" "$(cat "$fake/calls" 2>/dev/null)"

# 2026-10-04 review: the project's name is fixed, so an install or restore from a second
# checkout acted on the live project. With no compose.env here, an existing database volume
# refuses both before anything changes.
seed
rm "$state/compose.env"
touch "$fake/volume.exists"
out=$(cd "$repo" && sh scripts/compose.sh install 2>&1; echo "exit=$?")
check "an install beside another checkout's installation is refused" "installed on this host from another checkout" "$out"
check "a refused install fails" "exit=1" "$out"
refute "a refused install writes no keys" "RYKER_GENERATED_ENV" "$(cat "$state/compose.env" 2>/dev/null)"
refute "a refused install starts nothing" "up --detach" "$(cat "$fake/calls" 2>/dev/null)"
out=$(cd "$repo" && sh scripts/compose.sh restore "$backup" 2>&1; echo "exit=$?")
check "a restore beside another checkout's installation is refused" "installed on this host from another checkout" "$out"
refute "a refused restore drops nothing" "dropdb" "$(cat "$fake/calls" 2>/dev/null)"
refute "a refused restore writes no keys" "RYKER_GENERATED_ENV" "$(cat "$state/compose.env" 2>/dev/null)"

# 2026-10-04 review: start, restart and restore built whatever the checkout held when the
# pinned image was missing, and upgrade built a dirty checkout under the pinned version.
seed
out=$(cd "$repo" && sh scripts/compose.sh start 2>&1; echo "exit=$?")
check "start succeeds" "exit=0" "$out"
check "start never builds" "up --detach --no-build --wait" "$(cat "$fake/calls")"
refute "start lets go of the lifecycle lock" "lifecycle.lock" "$(find "$state" -maxdepth 1 -name lifecycle.lock)"
seed
out=$(cd "$repo" && sh scripts/compose.sh restart 2>&1; echo "exit=$?")
check "restart never builds" "up --detach --no-build --wait" "$(cat "$fake/calls")"

# 2026-10-04 review: the readiness probes asked 127.0.0.1 whatever address the console was
# published on, or wrote ::1 into a URL without its brackets, so a console published on IPv6
# loopback, which Ryker allows, never passed a start, a restart or a deploy.
if [[ -n $port6 ]]; then
  publish_on_ipv6() {
    sed -e 's/^RYKER_CONTROL_BIND=.*/RYKER_CONTROL_BIND=::1/' \
      -e "s/^RYKER_CONTROL_PORT=.*/RYKER_CONTROL_PORT=$port6/" "$state/compose.env" >"$state/compose.env.new"
    mv "$state/compose.env.new" "$state/compose.env"
    chmod 0600 "$state/compose.env"
  }
  seed
  publish_on_ipv6
  out=$(cd "$repo" && sh scripts/compose.sh start 2>&1; echo "exit=$?")
  check "start finds a console published on IPv6 loopback" "Ryker is ready: http://[::1]:$port6" "$out"
  check "start of a console on IPv6 loopback succeeds" "exit=0" "$out"
  seed
  publish_on_ipv6
  out=$(run)
  check "a deploy verifies a console published on IPv6 loopback" "is running at http://[::1]:$port6" "$out"
  check "a deploy to a console on IPv6 loopback succeeds" "exit=0" "$out"
else
  printf 'skip a console published on IPv6 loopback (this host has no ::1)\n'
fi

# 2026-10-04 review: deploy.sh and compose.sh read compose.env's values with the quotes Compose
# takes off, so a quoted RYKER_CONTROL_PORT made them probe a port that does not exist, and the
# deploy stopped the release it had just started.
quote_port() {
  sed "s/^RYKER_CONTROL_PORT=.*/RYKER_CONTROL_PORT=\"$port\"/" "$state/compose.env" >"$state/compose.env.new"
  mv "$state/compose.env.new" "$state/compose.env"
  chmod 0600 "$state/compose.env"
}
seed
quote_port
out=$(cd "$repo" && sh scripts/compose.sh start 2>&1; echo "exit=$?")
check "start reads a quoted port as Compose does" "Ryker is ready: http://127.0.0.1:$port" "$out"
seed
quote_port
out=$(run)
check "a deploy reads a quoted port as Compose does" "is running at http://127.0.0.1:$port" "$out"

# A console that never answered was reported as "/healthz 000000": curl prints 000 itself, and
# the fallback added another.
seed
sed "s/^RYKER_CONTROL_PORT=.*/RYKER_CONTROL_PORT=$((port + 1))/" "$state/compose.env" >"$state/compose.env.new"
mv "$state/compose.env.new" "$state/compose.env"
out=$(run)
check "a console that never answers fails the deploy" "exit=1" "$out"
check "an unanswered probe reads as 000" "(last: /healthz 000, /readyz 000, version none)" "$out"

seed
touch "$repo/uncommitted-change"
out=$(cd "$repo" && sh scripts/compose.sh install 2>&1; echo "exit=$?")
check "install over an installation refuses a dirty checkout" "Commit or discard them first" "$out"
refute "a refused reinstall builds nothing" " build" "$(cat "$fake/calls" 2>/dev/null)"
seed
out=$(cd "$repo" && sh scripts/compose.sh upgrade 2>&1; echo "exit=$?")
rm "$repo/uncommitted-change"
check "upgrade refuses a dirty checkout" "Commit or discard them first" "$out"
check "upgrade of a dirty checkout fails" "exit=1" "$out"
refute "a refused upgrade builds nothing" " build " "$(cat "$fake/calls")"

seed
touch "$fake/archive.fail"
out=$(cd "$repo" && sh scripts/compose.sh backup 2>&1; echo "exit=$?")
check "lifecycle archive failure is reported" "exit=1" "$out"
check "lifecycle archive failure resumes its writer" "start controller-id" "$(cat "$fake/calls")"
rm "$fake/archive.fail"

# All writers are stopped for a full snapshot. A changing file now means the
# quiescence contract failed; do not publish a possibly inconsistent archive.
seed
touch "$fake/worker.changed"
out=$(cd "$repo" && sh scripts/compose.sh backup 2>&1; echo "exit=$?")
rm "$fake/worker.changed"
check "a changing quiesced worker fails the backup" "exit=1" "$out"
seed
touch "$fake/worker.unreadable"
out=$(cd "$repo" && sh scripts/compose.sh backup 2>&1; echo "exit=$?")
rm "$fake/worker.unreadable"
check "a worker that cannot be archived fails the backup" "exit=2" "$out"
check "a failed worker archive still resumes Ryker" "start controller-id" "$(cat "$fake/calls")"

seed
touch "$fake/controller.stopped"
out=$(cd "$repo" && sh scripts/compose.sh backup 2>&1; echo "exit=$?")
check "an already stopped controller can be backed up" "exit=0" "$out"
refute "backup preserves the operator's stopped controller" "start controller-id"$'\n' "$(cat "$fake/calls")"$'\n'
rm "$fake/controller.stopped"

# A worker image named in compose.env is a supplied build: on 2026-09-28 the
# bundled worker ran Coop 126f5d07, built from a Coop checkout ahead of the
# Dockerfile's pin, and that Coop had already moved the worker's session
# store to a schema the pinned Coop refuses. Building ryker-coop there tags
# the pin's image with the supplied name, and the restart that follows takes
# the worker down with no way back but a restore.
# A failed pull left the next start and every new backup pinned to an unbuilt image.
seed
touch "$fake/pull.fail"
out=$(cd "$repo" && sh scripts/compose.sh upgrade 2>&1; echo "exit=$?")
rm "$fake/pull.fail"
check "an upgrade stops on a failed pull" "exit=1" "$out"
check "a failed pull keeps the verified pin" "RYKER_VERSION=$old_version" "$(cat "$state/compose.env")"

seed
printf 'RYKER_COOP_IMAGE=ryker-coop:supplied\n' >>"$state/compose.env"
out=$(cd "$repo" && sh scripts/compose.sh upgrade 2>&1; echo "exit=$?")
check "upgrade with a supplied worker image succeeds" "exit=0" "$out"
check "upgrade still builds Ryker" "build ryker" "$(cat "$fake/calls")"
refute "upgrade leaves a supplied worker image alone" "ryker-coop" "$(grep ' build ' "$fake/calls")"

seed
out=$(cd "$repo" && sh scripts/compose.sh upgrade 2>&1; echo "exit=$?")
check "upgrade without a supplied worker image succeeds" "exit=0" "$out"
check "upgrade builds the worker from the pin" "build ryker ryker-coop" "$(cat "$fake/calls")"
# The tenant install's upgrade broke off on 2026-10-17 when Docker Hub's TLS handshake timed out
# while it checked a database image the install already had. Each image names its digest
# (compose_distribution_test.exs), so one the install has is the one it would fetch.
check "an upgrade fetches only the images the install lacks" "pull --ignore-buildable --policy missing" "$(cat "$fake/calls")"
refute "and builds on the base images it has" "build --pull" "$(cat "$fake/calls")"
calls=$(cat "$fake/calls")
migrate_line=$(grep -n 'eval Ryker.Release.migrate()' <<<"$calls" | head -n 1 | cut -d: -f1)
up_line=$(grep -n 'up --detach --wait' <<<"$calls" | head -n 1 | cut -d: -f1)
if [[ -n $migrate_line && -n $up_line && $migrate_line -lt $up_line ]]; then
  printf 'ok   upgrade migrates on its own before it starts the new release\n'
else
  printf 'FAIL upgrade migrates on its own before it starts the new release\n     calls:\n%s\n' "$calls"
  failures=$((failures + 1))
fi
seed
touch "$fake/migrate.fail"
out=$(cd "$repo" && sh scripts/compose.sh upgrade 2>&1; echo "exit=$?")
check "an upgrade whose migration fails says to restore" "The database did not migrate" "$out"
check "an upgrade whose migration fails keeps its pin" "RYKER_VERSION=$old_version" "$(cat "$state/compose.env")"
refute "an upgrade whose migration fails starts nothing new" "up --detach --wait" "$(cat "$fake/calls")"

# compose.sh upgrade kept every image it built: an installation upgraded for two weeks held 50
# old Ryker and worker images, about 16 GB (2026-10-14). An upgrade that started its release keeps
# it and the release it replaced, which a restore of the backup taken before it needs, and removes
# the installation's older source builds. A tagged release or a hand-made tag is never touched.
build() { printf '0.1.0-source.g%s%s' "$(printf "$1%.0s" $(seq 1 12))" "${2:-}"; }
# The release an upgrade starts is HEAD's.
started="0.1.0-source.g$(git -C "$repo" rev-parse --short=12 HEAD)"
seed_images() {
  seed
  printf 'ryker:%s\n' "$started" "$(build b)" "$(build a)" "$(build d .dirty)" 1.0.0 production-audit >"$fake/images"
}
upgrade_with_images() {
  out=$(cd "$repo" && sh scripts/compose.sh upgrade 2>&1; echo "exit=$?")
  calls=$(cat "$fake/calls")
}
printf 'ryker:%s\n' "$(build b)" >"$fake/running.image"
seed_images
upgrade_with_images
check "an upgrade that removes older images succeeds" "exit=0" "$out"
check "an upgrade removes an older source build" "image rm ryker:$(build a)" "$calls"
check "an upgrade removes an older build of a dirty checkout" "image rm ryker:$(build d .dirty)" "$calls"
refute "an upgrade keeps the release it started" "image rm ryker:$started" "$calls"
refute "an upgrade keeps the release it replaced" "image rm ryker:$(build b)" "$calls"
refute "an upgrade never removes a tagged release" "image rm ryker:1.0.0" "$calls"
refute "an upgrade never removes a hand-made tag" "image rm ryker:production-audit" "$calls"
rm "$fake/running.image"
seed_images
upgrade_with_images
check "an upgrade that cannot tell which release it replaced succeeds" "exit=0" "$out"
refute "an upgrade that cannot tell which release it replaced removes nothing" "image rm" "$calls"
printf 'ryker:%s\n' "$(build b)" >"$fake/running.image"
seed_images
printf '503' >"$fake/readyz.code"
upgrade_with_images
check "an upgrade whose release never becomes ready fails" "exit=1" "$out"
refute "an upgrade whose release never becomes ready removes nothing" "image rm" "$calls"
rm -f "$fake/running.image" "$fake/images"

# The tenant install's upgrades pinned the release and the worker by hand, from a script that
# named the worker tag of the day: forgetting to update it rolled the worker back (2026-10-14).
seed
out=$(cd "$repo" && sh scripts/compose.sh upgrade 2>&1; echo "exit=$?")
check "an upgrade succeeds" "exit=0" "$out"
check "an upgrade pins HEAD's release" "RYKER_VERSION=$started" "$(cat "$state/compose.env")"
check "and its image" "RYKER_IMAGE=ryker:$started" "$(cat "$state/compose.env")"
seed
printf 'ryker-coop:running\n' >"$fake/worker.image"
out=$(cd "$repo" && sh scripts/compose.sh upgrade 2>&1; echo "exit=$?")
check "an upgrade beside a running worker succeeds" "exit=0" "$out"
check "an upgrade pins the worker that runs" "RYKER_COOP_IMAGE=ryker-coop:running" "$(cat "$state/compose.env")"
refute "and builds no other worker" "ryker-coop" "$(grep ' build ' "$fake/calls")"

# An upgrade runs only a commit origin's main holds.
git init -q --bare "$work/origin.git"
git -C "$repo" remote add origin "$work/origin.git"
git -C "$repo" push -q origin main
git -C "$repo" commit -q --allow-empty -m "only here"
seed
out=$(cd "$repo" && sh scripts/compose.sh upgrade 2>&1; echo "exit=$?")
check "an upgrade of a commit origin's main lacks is refused" "is not on origin's main" "$out"
refute "and builds nothing" " build " "$(cat "$fake/calls")"
git -C "$repo" push -q origin main
started="0.1.0-source.g$(git -C "$repo" rev-parse --short=12 HEAD)"
seed
out=$(cd "$repo" && sh scripts/compose.sh upgrade 2>&1; echo "exit=$?")
check "once pushed it upgrades" "exit=0" "$out"
git -C "$repo" remote remove origin

# One command moves the bundled worker to the Coop the worker Dockerfile pins: about a dozen
# steps by hand, on each install, five times on 2026-10-14.
mkdir -p "$repo/deploy/compose/coop"
printf 'ARG COOP_REVISION=1234abcd%s\n' "$(printf '0%.0s' $(seq 1 32))" >"$repo/deploy/compose/coop/Dockerfile"
cp "$root/deploy/compose/coop/prewarm.sh" "$repo/deploy/compose/coop/prewarm.sh"
git -C "$repo" add -A && git -C "$repo" commit -q -m "worker recipe"
worker_pinned=$(. "$root/scripts/compose-lifecycle.sh" && worker_image "$repo")
worker_upgrade() {
  out=$(cd "$repo" && RYKER_WORKER_IDLE_TIMEOUT=0 sh scripts/compose.sh worker-upgrade 2>&1; echo "exit=$?")
  calls=$(cat "$fake/calls")
}
seed
printf 'ryker-coop:old\n' >"$fake/worker.image"
printf 'ryker-coop:%s\n' 1234abcd old older >"$fake/images"
touch "$fake/image.missing"
worker_upgrade
# On October 29 the only worker was healthy but still drained: the controller correctly
# refused readiness, so the upgrade waited three minutes then failed instead of resuming it.
check "a worker upgrade resumes capacity before checking controller readiness" "exit=0" "$out"
check "it builds the pinned Coop's worker" "deploy/compose/coop/Dockerfile --tag $worker_pinned" "$calls"
check "named for the Coop it pins" "ryker-coop:1234abcd-" "$worker_pinned"
refute "worker upgrades make no automatic sign-in copy" "cp -a agents" "$calls"
check "it prepares the new worker's box with the new image" "RYKER_COOP_IMAGE=$worker_pinned" "$(cat "$fake/prewarm.env")"
check "it pins the new worker" "RYKER_COOP_IMAGE=$worker_pinned" "$(cat "$state/compose.env")"
check "it acquires an audited drain before replacing the worker" 'worker_lifecycle(:drain' "$calls"
check "it releases only its own drain" 'resume_worker_upgrade(' "$calls"
check "it inspects native work using a read-only state volume" 'type=volume,source=ryker-coop-state,target=/var/lib/coop,readonly' "$calls"
check "the native inspection has no network" 'run --rm --network none --read-only' "$calls"
check "it restarts only the worker" "up --detach --no-build --wait --no-deps ryker-coop" "$calls"
check "it removes a worker image older than the one it replaced" "image rm ryker-coop:older" "$calls"
refute "it keeps the worker it replaced" "image rm ryker-coop:old"$'\n' "$calls"$'\n'
prewarm_line=$(grep -n 'entrypoint sh ryker-coop -s' <<<"$calls" | head -n 1 | cut -d: -f1)
swap_line=$(grep -n 'up --detach --no-build --wait --no-deps ryker-coop' <<<"$calls" | head -n 1 | cut -d: -f1)
if [[ -n $prewarm_line && -n $swap_line && $prewarm_line -lt $swap_line ]]; then
  printf 'ok   the box is prepared before the swap\n'
else
  printf 'FAIL the box is prepared before the swap\n'
  failures=$((failures + 1))
fi
rm -f "$fake/image.missing" "$fake/images"
seed
printf 'ryker-coop:old\n' >"$fake/worker.image"
printf '2\n' >"$fake/inflight"
worker_upgrade
check "a worker carrying out commands is not swapped" "still carrying out 2 commands" "$out"
check "and the upgrade fails" "exit=1" "$out"
refute "and keeps the worker's pin" "RYKER_COOP_IMAGE=$worker_pinned" "$(cat "$state/compose.env")"
refute "and restarts nothing" "up --detach" "$(cat "$fake/calls")"
# The command returned 202 while its model turn still ran: a worker upgrade cancelled that
# turn on 2026-10-28. Neither an accepted HTTP request nor a failed read proves an idle worker.
seed
printf 'ryker-coop:old\n' >"$fake/worker.image"
printf '%s\n' '{"active_turns":1,"active_operations":0,"active_sessions":1,"idle":false}' >"$fake/quiescence"
worker_upgrade
check "an asynchronous turn prevents a worker restart" "exit=1" "$out"
refute "a running model keeps the previous worker" "up --detach" "$calls"
refute "a running model keeps the previous pin" "RYKER_COOP_IMAGE=$worker_pinned" "$(cat "$state/compose.env")"
for failure in inflight.fail quiescence.fail; do
  seed
  printf 'ryker-coop:old\n' >"$fake/worker.image"
  touch "$fake/$failure"
  worker_upgrade
  check "unavailable $failure refuses the upgrade" "exit=1" "$out"
  refute "unavailable $failure restarts nothing" "up --detach" "$calls"
done
seed
printf 'ryker-coop:old\n' >"$fake/worker.image"
: >"$fake/inflight"
worker_upgrade
check "an empty command count refuses the upgrade" "exit=1" "$out"
refute "an empty command count restarts nothing" "up --detach" "$calls"
seed
printf '%s\n' "$worker_pinned" >"$fake/worker.image"
worker_upgrade
check "a worker on the pin already is left alone" "The worker already runs $worker_pinned" "$out"
refute "and nothing is built or restarted" "up --detach" "$calls"
seed
printf '%s\n' "$worker_pinned" >"$fake/worker.image"
printf '503' >"$fake/readyz.code"
worker_upgrade
check "an already running worker still requires readiness" "exit=1" "$out"
refute "an unready existing worker is not pinned" "RYKER_COOP_IMAGE=$worker_pinned" "$(cat "$state/compose.env")"

seed
printf 'ryker-coop:old\n' >"$fake/worker.image"
touch "$fake/drain.fail"
worker_upgrade
check "an existing or unavailable drain refuses the upgrade" "exit=1" "$out"
refute "an unowned drain is never resumed" 'resume_worker_upgrade(' "$calls"
refute "without a drain the worker is not restarted" 'up --detach' "$calls"
seed
printf 'ryker-coop:old\n' >"$fake/worker.image"
touch "$fake/up.fail"
worker_upgrade
check "an unsuccessful replacement fails the upgrade" "exit=1" "$out"
refute "an unsuccessful replacement does not pin its image" "RYKER_COOP_IMAGE=$worker_pinned" "$(cat "$state/compose.env")"
check "an unsuccessful replacement releases its own drain" 'resume_worker_upgrade(' "$calls"

seed
printf 'ryker-coop:old\n' >"$fake/worker.image"
touch "$fake/resume.fail"
worker_upgrade
check "a failed drain release fails the upgrade" "Could not release this upgrade's drain" "$out"
refute "a failed drain release leaves the old pin" "RYKER_COOP_IMAGE=$worker_pinned" "$(cat "$state/compose.env")"
seed
printf 'ryker-coop:old\n' >"$fake/worker.image"
printf '503' >"$fake/readyz.code"
worker_upgrade
check "readiness failure names the worker actually running" "The replacement worker runs $worker_pinned" "$out"
refute "readiness failure retains the old pin" "RYKER_COOP_IMAGE=$worker_pinned" "$(cat "$state/compose.env")"

# The worker image is named for everything built into it, not only the Coop it pins. On 2026-10-17
# a change to the box Dockerfile with the same Coop reached no install that had built that Coop's
# image already: worker-upgrade found the name and built nothing.
printf '# a change to the box\n' >>"$repo/deploy/compose/coop/Box.Dockerfile"
git -C "$repo" add -A && git -C "$repo" commit -q -m "box recipe"
rebuilt=$(. "$root/scripts/compose-lifecycle.sh" && worker_image "$repo")
seed
printf '%s\n' "$worker_pinned" >"$fake/worker.image"
touch "$fake/image.missing"
worker_upgrade
check "a box recipe change with the same Coop builds a new worker" "--tag $rebuilt" "$calls"
check "and pins it" "RYKER_COOP_IMAGE=$rebuilt" "$(cat "$state/compose.env")"
check "named for the same Coop" "ryker-coop:1234abcd-" "$rebuilt"
refute "under another name than the worker it replaces" "$worker_pinned" "$rebuilt"
rm -f "$fake/image.missing"

# A ready release is not proof that a message goes through it. Where compose.env names the
# Slack test channel, the deploy runs the live lane there and fails when it does; elsewhere it
# posts nothing.
seed
out=$(run)
check "a deploy with no test channel succeeds" "exit=0" "$out"
check "and runs no live acceptance" "absent" "$([[ -e $fake/live.calls ]] && echo present || echo absent)"
seed
printf 'RYKER_LIVE_CHANNEL=C0TEST\n' >>"$state/compose.env"
out=$(run)
check "a deploy runs live acceptance in the test channel" "RYKER_LIVE_CHANNEL=C0TEST" "$(cat "$fake/live.calls" 2>/dev/null)"
check "and says it passed" "live acceptance passed" "$out"
check "and succeeds" "exit=0" "$out"
seed
printf 'RYKER_LIVE_CHANNEL=C0TEST\n' >>"$state/compose.env"
touch "$fake/live.fail"
out=$(run)
check "a release that fails live acceptance fails the deploy" "exit=1" "$out"
check "and the deploy says it still runs" "is running, but live acceptance failed" "$out"

# ---------------------------------------------------------------------------
# One lifecycle command at a time (2026-10-04 review): two deploys, or a backup
# beside a restore, each stopped and started the one project under the other.
seed
mkdir -p "$state/lifecycle.lock"
printf '%s backup\n' "$$" >"$state/lifecycle.lock/owner"
out=$(run)
check "a running lifecycle command refuses a deploy" "Another Ryker lifecycle command is running" "$out"
check "a busy deploy reports temporary contention" "exit=75" "$out"
refute "a refused deploy builds nothing" " build " "$(cat "$fake/calls" 2>/dev/null)"
out=$(cd "$repo" && sh scripts/compose.sh start 2>&1; echo "exit=$?")
check "a running lifecycle command refuses start" "Another Ryker lifecycle command is running" "$out"
check "a refused command leaves the holder's lock" "backup" "$(cat "$state/lifecycle.lock/owner")"

# A concurrent backup can be interrupted between mkdir and writing its owner.
: >"$state/lifecycle.lock/owner"
out=$(run)
check "a lock still being initialized stays busy" "exit=75" "$out"
mkdir -p "$state/lifecycle.lock"

# A lock whose process is gone is taken over, and a finished deploy lets go.
sleep 0 &
dead=$!
wait "$dead"
printf '%s deploy\n' "$dead" >"$state/lifecycle.lock/owner"
out=$(run)
check "a lock left by a process that is gone is taken over" "exit=0" "$out"
if [[ -e $state/lifecycle.lock ]]; then
  printf 'FAIL a finished deploy releases the lock\n'
  failures=$((failures + 1))
else
  printf 'ok   a finished deploy releases the lock\n'
fi

# Independent backup policies grew the disk again after cleanup. Every completed
# writer must leave one archive, and failed writes must preserve valid recovery data.
# shellcheck source=scripts/compose-lifecycle.sh
. "$root/scripts/compose-lifecycle.sh"
(
  state_dir=$state
  env_file=$state/compose.env
  printf '  export RYKER_VERSION="old"\nexport RYKER_IMAGE=ryker:old\n' >>"$env_file"
  pin_release new ryker:new
  [[ $(compose_env_value RYKER_VERSION "$env_file") == new &&
     $(compose_env_value RYKER_IMAGE "$env_file") == ryker:new &&
     $(grep -c RYKER_VERSION= "$env_file") == 1 ]]
) || { echo 'FAIL an exported override survived repinning'; failures=$((failures + 1)); }

rolling="$work/rolling"
rolling_input="$work/rolling-input"
mkdir -p "$rolling" "$rolling_input"
printf 'captured custody\n' >"$rolling_input/database.dump"
for old in ryker-manual.tar.gz scheduled-old.tar.gz pre-upgrade-old.tar.gz; do
  printf 'old snapshot\n' >"$rolling/$old"
done
write_backup "$rolling/ryker-latest.tar.gz" "$rolling_input" database.dump
check "one archive replaces every previous backup producer" 1 "$(find "$rolling" -type f | wc -l | tr -d ' ')"
check "the rolling archive is complete" database.dump "$(tar -tzf "$rolling/ryker-latest.tar.gz")"
cp "$rolling/ryker-latest.tar.gz" "$work/last-valid-rolling.tar.gz"
if (tar() { printf broken >"$2"; return 1; }; write_backup "$rolling/ryker-latest.tar.gz" "$rolling_input" database.dump); then
  write_status=0
else
  write_status=$?
fi
check "a failed snapshot fails its writer" 1 "$write_status"
check "failed capture preserves the valid predecessor" same "$(cmp -s "$rolling/ryker-latest.tar.gz" "$work/last-valid-rolling.tar.gz" && echo same)"
printf 'rescue snapshot\n' >"$rolling/scheduled-rescue.tar.gz"
if (mv() { return 1; }; write_backup "$rolling/ryker-latest.tar.gz" "$rolling_input" database.dump); then
  write_status=0
else
  write_status=$?
fi
check "a failed atomic rename fails its writer" 1 "$write_status"
check "failed rename preserves all earlier archives" 2 "$(find "$rolling" -maxdepth 1 -name '*.tar.gz' | wc -l | tr -d ' ')"
check "failed rename removes its incomplete archive" 0 "$(find "$rolling" -name '.partial-*' | wc -l | tr -d ' ')"
check "failed rename preserves the valid predecessor" same "$(cmp -s "$rolling/ryker-latest.tar.gz" "$work/last-valid-rolling.tar.gz" && echo same)"

# A second commit can land during Docker discovery in the shared checkout.
# Building moving HEAD under the first commit's name makes even a matching
# version header falsely attest to the wrong code.
seed
selected=$(git -C "$repo" rev-parse HEAD)
touch "$fake/advance-main"
out=$(DEPLOY_TEST_REPO="$repo" run)
check "concurrent work does not interrupt a deploy" "exit=0" "$out"
refute "main advanced during the deploy" "$selected" "$(git -C "$repo" rev-parse HEAD)"
check "the deploy builds the exact commit it named" "$selected" "$(cat "$fake/built-commit")"
check "the deploy pins that commit" "RYKER_VERSION=0.1.0-g$selected" "$(cat "$state/compose.env")"

if [[ $failures -gt 0 ]]; then
  echo "$failures deploy check(s) failed"
  exit 1
fi
echo "deploy self-test passed"
