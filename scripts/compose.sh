#!/bin/sh
# The one lifecycle helper for the Docker Compose deployment. Every command
# runs against the same project (compose.yml) and the same owner-only
# environment file, so install, upgrade, backup and restore cannot drift
# apart in how they name the project or find its roots.
set -eu

repository=$(CDPATH='' cd -- "$(dirname -- "$0")/.." && pwd)
state_dir=${RYKER_INSTALL_STATE:-$repository/.ryker}
env_file=$state_dir/compose.env
# shellcheck source=scripts/compose-lifecycle.sh
. "$repository/scripts/compose-lifecycle.sh"

# The commands that start, stop or replace part of the project hold the
# lifecycle lock until they exit.
lock_lifecycle() {
  take_lifecycle_lock "$1"
  trap release_lifecycle_lock EXIT
}

usage() {
  echo "usage: scripts/compose.sh install|status|logs|stop|start|restart|upgrade|worker-upgrade|sign-in|worker-token WORKER_ID WORKSPACE_REF OPERATOR_REF|worker-drain|worker-resume|worker-revoke|worker-stop-admission|worker-start-admission WORKER_ID OPERATOR_REF|fleet-submit JOB_UUID ENVIRONMENT REPOSITORY [COMMIT] < prompt.txt|fleet-submit-local JOB_UUID ENVIRONMENT REPOSITORY LOCAL_REPO BASE_COMMIT [UNTRACKED_FILE ...] < prompt.txt|fleet-checkout JOB_UUID SOURCE_REPO OUTPUT_PARENT|fleet-artifacts JOB_UUID OUTPUT_PARENT [FILE ...]|fleet-show JOB_UUID|fleet-cancel JOB_UUID|fleet-services JOB_UUID|fleet-forward JOB_UUID SERVICE PORT|fleet-service-logs JOB_UUID SERVICE CONTAINER [CURSOR]|fleet-events JOB_UUID [PAGE]|fleet-workers [PAGE]|fleet-list [PAGE]|replay SOURCE_INPUT_REF REQUEST_REF OPERATOR ACTION_REF|replay-show REPLAY_INPUT_REF|doctor|backup [--controller-only]|restore FILE [--controller-only]|uninstall|destroy" >&2
  exit 2
}

need() {
  command -v "$1" >/dev/null 2>&1 || {
    echo "Ryker needs $1. Install it, then run ./install.sh again." >&2
    exit 1
  }
}

require_install() {
  [ -r "$env_file" ] || {
    echo "Ryker is not installed here. Run ./install.sh first, or restore a Ryker backup." >&2
    exit 1
  }
}

refuse_separate_pool_custody() {
  if [ -f "$state_dir/worker-pool/state.json" ]; then
    echo "A separate worker pool owns additional sessions. This command cannot capture, restore, or remove that custody. Use --controller-only for controller backup/restore; leave both workers and their volumes intact." >&2
    exit 1
  fi
}

compose() {
  docker compose --env-file "$env_file" "$@"
}

# A new major cannot open the old cluster. Detect it while the current
# service is still available, before Compose replaces it or upgrade repins Ryker.
require_database_major() {
  # shellcheck disable=SC2016 # PGDATA belongs to the running database.
  running_major=$(compose exec -T database sh -c 'cat "$PGDATA/PG_VERSION"' 2>/dev/null) || return 0
  case $running_major in ''|*[!0-9]*) return 0 ;; esac
  target_image=$(compose config --images database) || return 1
  case $target_image in
    postgres:"$running_major".*) return 0 ;;
    postgres:[0-9]*.*)
      echo "Running PostgreSQL $running_major needs a major upgrade before switching to $target_image. See docs/operations.md (Upgrade the bundled PostgreSQL database)." >&2
      return 1
      ;;
  esac
}

# The commands that build the Ryker image build this checkout and label it with
# the pinned RYKER_VERSION. A dirty checkout would ship unreviewed files under
# that label, and the version header could not tell (2026-10-04 review).
require_clean_checkout() {
  if git -C "$repository" rev-parse --is-inside-work-tree >/dev/null 2>&1 &&
     [ -n "$(git -C "$repository" status --porcelain)" ]; then
    echo "This checkout has uncommitted changes, and $1 builds the checkout as it is. Commit or discard them first." >&2
    exit 1
  fi
}

# A worker image named in the environment file is a supplied build, made for
# example from a Coop checkout ahead of the Dockerfile's pin. Building the
# worker would tag the pin's image with that name, and a newer Coop may have
# moved the worker's state to a schema the pinned one refuses.
supplied_worker_image() {
  [ -n "$(compose_env_value RYKER_COOP_IMAGE "$env_file")" ]
}

wait_ready() {
  control_port=$(compose_env_value RYKER_CONTROL_PORT "$env_file")
  origin=$(control_origin "$(compose_env_value RYKER_CONTROL_BIND "$env_file")" "${control_port:-4321}")
  expected=$(compose_env_value RYKER_VERSION "$env_file")
  # As long as a deploy waits: a release runs its migrations as it boots.
  deadline=$(($(date +%s) + ${RYKER_READY_TIMEOUT:-180}))

  while :; do
    probe_console "$origin"
    if [ "$healthz_code" = 200 ] && [ "$readyz_code" = 200 ] && [ "$running_version" = "$expected" ]; then
      echo "Ryker is ready: $origin"
      return 0
    fi
    # After a restore every archived worker needs a new identity. The controller
    # can finish recovery before an operator re-enrolls the fleet.
    if [ "${1:-}" = restore ] && [ "$healthz_code" = 200 ] && [ "$readyz_code" = 503 ] &&
       [ "$running_version" = "$expected" ]; then
      case "$readyz_body" in
        'not ready: no_eligible_workers; no_session_capacity; no_turn_capacity; no_workspace_capacity'|\
        'not ready: no_eligible_workers; no_session_capacity; no_turn_capacity; no_workspace_capacity; expired_current_placements')
          echo "Controller restored at $origin. Fleet execution awaits worker re-enrollment and admission."
          return 0 ;;
      esac
    fi
    if [ "$(date +%s)" -ge "$deadline" ]; then
      echo "Ryker did not become ready as version $expected at $origin (last: /healthz $healthz_code, /readyz $readyz_code${readyz_body:+ \"$readyz_body\"}, version ${running_version:-none})." >&2
      return 1
    fi
    sleep 1
  done
}

# The image the Ryker container runs, read before an upgrade replaces it.
running_image() {
  container=$(compose ps --all --quiet ryker 2>/dev/null | head -n 1)
  [ -n "$container" ] || return 0
  docker inspect --format '{{.Config.Image}}' "$container" 2>/dev/null || true
}

# The image the bundled worker runs.
running_worker_image() {
  container=$(compose ps --all --quiet ryker-coop 2>/dev/null | head -n 1)
  [ -n "$container" ] || return 0
  docker inspect --format '{{.Config.Image}}' "$container" 2>/dev/null || true
}

# Sets KEY to VALUE in compose.env, as pin_release does the release.
pin_value() {
  pinned=$(mktemp "$state_dir/.compose.env.XXXXXX")
  awk -v key="$1" -v value="$2" '
    index($0, key "=") == 1 { print key "=" value; seen = 1; next }
    { print }
    END { if (!seen) print key "=" value }' "$env_file" >"$pinned"
  chmod 0600 "$pinned"
  mv -f "$pinned" "$env_file"
}

# The release HEAD builds: an annotated tag's version, else
# 0.1.0-source.g<12 hex digits>. The tenant install's upgrades set these by
# hand, from a script holding the tag of the day (2026-10-14).
head_release() {
  if tag=$(git -C "$repository" describe --exact-match --tags --match 'v[0-9]*' HEAD 2>/dev/null) &&
     [ "$(git -C "$repository" cat-file -t "$tag")" = tag ]; then
    echo "${tag#v}"
  else
    echo "0.1.0-source.g$(git -C "$repository" rev-parse --short=12 HEAD)"
  fi
}

# An upgrade runs a commit origin's main holds: one only this checkout has is a
# release nobody else can review, rebuild or restore.
require_published_head() {
  git -C "$repository" remote get-url origin >/dev/null 2>&1 || return 0
  if ! git -C "$repository" fetch --quiet origin main; then
    echo "Could not fetch origin's main to check this checkout against it." >&2
    exit 1
  fi
  if ! git -C "$repository" merge-base --is-ancestor HEAD FETCH_HEAD; then
    echo "This checkout's HEAD is not on origin's main. Push it, or check out a commit that is, then upgrade." >&2
    exit 1
  fi
}

# Work the bundled worker is carrying out. A swap restarts it, so it waits
# for none to be left.
# A command counts while its placement is still the session's: one of a placement
# replaced or retired can never finish. Two create_session commands of
# placements replaced on 2026-10-13 stayed acknowledged on the tenant install,
# and every worker upgrade there waited ten minutes for them and gave up
# (2026-10-16). Ryker.ComposeWorkerUpgradeTest runs this query.
worker_commands_in_flight() {
  count=$(compose exec -T database psql -X -v ON_ERROR_STOP=1 -U ryker -d ryker -Atc \
    "SELECT count(*) FROM coop_worker_commands AS command WHERE command.worker_id = 'ryker-compose' AND command.status IN ('delivered', 'acknowledged') AND EXISTS (SELECT 1 FROM coop_session_placements AS placement WHERE placement.session_id = command.session_id AND placement.generation = command.placement_generation AND placement.state NOT IN ('replaced', 'retired'))") || return 1
  count=$(printf '%s' "$count" | tr -d '[:space:]')
  case $count in '' | *[!0-9]*) return 1 ;; esac
  printf '%s\n' "$count"
}

# This invocation releases only its own exact drain.
release_worker_upgrade_drain() {
  [ -n "${worker_drain_at:-}" ] || return 0
  if ! compose exec -T ryker /opt/ryker/bin/ryker eval \
    "case Ryker.Release.resume_worker_upgrade(\"ryker-compose\", \"$worker_drain_owner\", \"$worker_drain_at\") do {:ok, _} -> :ok; error -> IO.inspect(error); System.halt(1) end"; then
    echo "Could not release this upgrade's drain. Inspect the worker before resuming it." >&2
    return 1
  fi
  worker_drain_at=
}

finish_worker_upgrade() {
  result=$?
  trap - EXIT
  release_worker_upgrade_drain || result=1
  release_lifecycle_lock
  exit "$result"
}

worker_native_quiescence() {
  # Only the state volume is exposed, read-only, with neither a Docker socket nor network.
  # Settings initialization uses only disposable memory, never the worker's agent credentials.
  # The candidate CLI understands the previous schema without starting or migrating the daemon.
  docker run --rm --network none --read-only --cap-drop ALL --security-opt no-new-privileges \
    --tmpfs /tmp:rw,noexec,nosuid,size=8m -e HOME=/tmp -e COOP_CONFIG_DIR=/tmp/agents -e TMPDIR=/tmp \
    --mount "type=volume,source=$worker_state_volume,target=/var/lib/coop,readonly" \
    --entrypoint coop "$image" sessions quiescence --state /var/lib/coop/sessions --json
}

# Keeps the running worker image and the one before it, the way back, and
# removes other worker images: 18 of them held 8.5 GB here (2026-10-04).
remove_older_worker_images() {
  [ -n "$2" ] || return 0
  pool_images=
  if [ -f "$state_dir/worker-pool/state.json" ]; then
    # Unknown custody preserves every tag; a healthy pool protects its pins.
    pool_images=$(python3 -B - "$state_dir/worker-pool/state.json" 2>/dev/null <<'PYTHON'
import json, re, sys
from pathlib import Path
state = json.loads(Path(sys.argv[1]).read_text())
assert state["version"] == 3
images = [state[key] for key in ("image", "previous_image", "upgrade_image") if key in state]
assert images and all(isinstance(image, str) and re.fullmatch(r"ryker-coop:[0-9a-f]{8}-[0-9a-f]{8}", image) for image in images)
print("\n".join(images))
PYTHON
    ) || return 0
  fi
  docker image ls --format '{{.Repository}}:{{.Tag}}' ryker-coop 2>/dev/null |
    while IFS= read -r tag; do
      if [ "$tag" != "$1" ] && [ "$tag" != "$2" ] &&
        ! printf '%s\n' "$pool_images" | grep -Fqx "$tag" &&
        docker image rm "$tag" >/dev/null 2>&1; then
        echo "Removed the older worker image $tag."
      fi
    done
}

# Every upgrade builds a Ryker image of about 650 MB, and nothing removed one:
# an installation upgraded for two weeks held 50 old Ryker and worker images,
# about 16 GB (2026-10-14). Once an upgrade's release is ready, the
# installation's older source builds go. The release it replaced stays, since
# a restore of the backup taken before the upgrade runs it, and a tagged
# release or a hand-made tag is never touched. Nothing goes when the replaced
# release is unknown.
remove_older_releases() {
  current=$1
  replaced=$2
  [ -n "$replaced" ] || return 0
  docker image ls --format '{{.Repository}}:{{.Tag}}' ryker 2>/dev/null |
    grep -E '^ryker:0\.1\.0-source\.g[0-9a-f]{12}(\.dirty)?$' |
    while IFS= read -r tag; do
      if [ "$tag" != "$current" ] && [ "$tag" != "$replaced" ] &&
         docker image rm "$tag" >/dev/null 2>&1; then
        echo "Removed the older release image $tag."
      fi
    done
}

# The project's name is fixed in compose.yml, so an install or restore from a
# second checkout acted on this host's live project: new keys and a new
# database password for containers that could then not read their own data,
# or a restore that skipped the roots check (2026-10-04 review). With no
# environment file here, an existing database volume means Ryker is installed
# from another checkout.
refuse_foreign_installation() {
  if docker volume inspect ryker_ryker-database >/dev/null 2>&1; then
    echo "Ryker is already installed on this host from another checkout: its database volume ryker_ryker-database exists, but $env_file does not. Run this from that checkout, or restore its compose.env here first." >&2
    exit 1
  fi
}

same_root() {
  name=$1
  [ "$(compose_env_value "$name" "$env_file")" = "$(compose_env_value "$name" "$2")" ]
}

random_urlsafe() {
  openssl rand -base64 "$1" | tr '+/' '-_' | tr -d '=\n'
}

random_base64() {
  openssl rand -base64 "$1" | tr -d '\n'
}

# The environment file is generated once: the database password and the
# cryptographic roots in it are what a backup needs to be readable, so a
# later install reuses the file rather than replacing it.
generate_env() {
  version=${RYKER_VERSION:-}
  if [ -z "$version" ] && command -v git >/dev/null 2>&1; then
    revision=$(git -C "$repository" rev-parse --short=12 HEAD 2>/dev/null || true)
    if [ -n "$revision" ]; then
      dirty=
      git -C "$repository" diff-index --quiet HEAD -- 2>/dev/null || dirty=.dirty
      version="0.1.0-source.g$revision$dirty"
    fi
  fi
  version=${version:-0.1.0}
  version=${version#v}

  (
    umask 077
    db_password=$(random_urlsafe 32)
    checkpoint_key=$(random_base64 32)
    credential_key=$(random_base64 32)
    state_tools_token=$(random_urlsafe 32)
    # sh has no pipefail: an openssl that failed left these empty, the file was
    # written anyway, and every later run reused it (2026-10-04 review). Base64
    # of 32 bytes is 43 characters or more.
    for secret in "$db_password" "$checkpoint_key" "$credential_key" "$state_tools_token"; do
      [ "${#secret}" -ge 43 ] || {
        echo "openssl did not generate Ryker's secrets; nothing was written to $env_file." >&2
        exit 1
      }
    done
    partial=$(mktemp "$state_dir/.compose.env.XXXXXX")
    {
      echo "# RYKER_GENERATED_ENV - generated once by install.sh; keep this file with backups."
      echo "RYKER_VERSION=$version"
      echo "RYKER_IMAGE=${RYKER_IMAGE:-ryker:$version}"
      case ${RYKER_COOP_IMAGE:-} in
        '') ;;
        -* | *[!A-Za-z0-9_.:@/-]*) echo "RYKER_COOP_IMAGE requires a Docker image reference." >&2; exit 1 ;;
        *) echo "RYKER_COOP_IMAGE=$RYKER_COOP_IMAGE" ;;
      esac
      echo "RYKER_DATABASE_PASSWORD=$db_password"
      echo "RYKER_CHECKPOINT_KEY=$checkpoint_key"
      echo "RYKER_CREDENTIAL_KEY=$credential_key"
      echo "RYKER_STATE_TOOLS_TOKEN=$state_tools_token"
      echo "RYKER_CONTROL_BIND=${RYKER_CONTROL_BIND:-127.0.0.1}"
      echo "RYKER_CONTROL_PORT=${RYKER_CONTROL_PORT:-4321}"
      case ${RYKER_FLEET_ADDRESS:-} in *[!0-9.]*) echo "RYKER_FLEET_ADDRESS requires a private IPv4 address." >&2; exit 1 ;; esac
      echo "RYKER_FLEET_ADDRESS=${RYKER_FLEET_ADDRESS:-}"
      echo "RYKER_GITHUB_BIND=${RYKER_GITHUB_BIND:-127.0.0.1}"
      echo "RYKER_GITHUB_PORT=${RYKER_GITHUB_PORT:-4319}"
      echo "RYKER_WEBHOOK_BIND=${RYKER_WEBHOOK_BIND:-127.0.0.1}"
      echo "RYKER_WEBHOOK_PORT=${RYKER_WEBHOOK_PORT:-4320}"
    } >"$partial"
    mv -f "$partial" "$env_file"
  ) || exit 1
  chmod 0600 "$env_file"
}

# start_models [--build] starts the models beside Ryker, building those whose
# image is missing, or every one with --build. One that does not start is said
# and stops nothing (compose-lifecycle.sh).
start_models() {
  models=$(model_services compose)
  [ -n "$models" ] || return 0
  # shellcheck disable=SC2086 # one service name per word
  if ! compose up --detach "$@" --wait $models; then
    echo "Some models beside Ryker did not start, so Ryker works with less until they do. See: scripts/compose.sh logs" $models >&2
  fi
}

install_ryker() {
  need docker
  need openssl
  need curl
  docker compose version >/dev/null 2>&1 || {
    echo "Ryker needs Docker Compose v2 (the 'docker compose' command)." >&2
    exit 1
  }

  mkdir -p "$state_dir"
  chmod 0700 "$state_dir"
  if [ ! -f "$env_file" ]; then
    refuse_foreign_installation
    generate_env
  fi

  if supplied_worker_image; then
    worker_image=$(compose_env_value RYKER_COOP_IMAGE "$env_file")
    docker image inspect -- "$worker_image" >/dev/null 2>&1 || {
      echo "Build or pull the configured worker image $worker_image before installing." >&2
      exit 1
    }
  fi
  compose up --detach --build --wait database ryker ryker-coop-docker
  compose exec -T ryker \
    /opt/ryker/bin/ryker eval 'Ryker.Release.prepare_bundled_coop(log: false)'
  # Those settings were saved by a one-off process, and the running Ryker applies
  # settings saved elsewhere only when it starts: without this its worker gateway
  # never opened and the worker could not connect.
  compose restart ryker
  compose up --detach --wait ryker
  # Coop refuses to build from a directory that holds its own network records, as
  # the container's "/" does, and a fresh volume has no temporary directory until
  # the worker's entrypoint makes one.
  # shellcheck disable=SC2016 # $TMPDIR is expanded by the container's shell
  compose run --rm --no-deps -w /tmp --entrypoint /bin/sh ryker-coop \
    -c 'umask 077; mkdir -p "$TMPDIR"; coop build; exit $?'

  echo "Set up model account access in Settings → Models. Provider credentials stay in Ryker."

  if supplied_worker_image; then
    compose up --detach --wait ryker-coop
  else
    compose up --detach --build --wait ryker-coop
  fi

  worker_attempt=0
  while [ "$worker_attempt" -lt 120 ]; do
    if compose exec -T ryker \
      /opt/ryker/bin/ryker eval \
      'if Ryker.Release.bundled_coop_ready?(log: false), do: :ok, else: System.halt(1)' \
      >/dev/null 2>&1; then
      break
    fi
    worker_attempt=$((worker_attempt + 1))
    sleep 1
  done

  [ "$worker_attempt" -lt 120 ] || {
    echo "Ryker started, but its bundled work runtime did not become ready. Run: ./scripts/compose.sh logs ryker-coop" >&2
    exit 1
  }

  start_models --build
  wait_ready || {
    echo "Ryker started, but the exact version did not become ready. Run: ./scripts/compose.sh status" >&2
    exit 1
  }

  # Nobody uses the console without signing in, and nobody is an operator in Slack yet.
  echo "Open this link to sign in and finish setting up Ryker. It works once, within the hour:"
  sign_in_link /setup
}

# sign_in_link [PAGE] prints a link that signs the host's owner in to the console once, within
# the hour, and then opens PAGE.
sign_in_link() {
  if [ -n "${1:-}" ]; then
    compose exec -T ryker /opt/ryker/bin/ryker eval "Ryker.Release.sign_in_link(return_to: \"$1\")"
  else
    compose exec -T ryker /opt/ryker/bin/ryker eval 'Ryker.Release.sign_in_link()'
  fi
}

# A path an operator names is read from where they stood, before this moves
# into the checkout (2026-10-04 review).
caller_dir=$(pwd)
if [ "${1:-}" = fleet-checkout ] && [ "$#" -eq 4 ]; then
  source_repo=$(CDPATH='' cd -- "$3" && pwd -P)
  result_parent=$(CDPATH='' cd -- "$4" && pwd -P)
  set -- "$1" "$2" "$source_repo" "$result_parent"
fi
if [ "${1:-}" = fleet-submit-local ] && [ "$#" -ge 6 ]; then
  local_source=$(CDPATH='' cd -- "$5" && pwd -P)
fi
cd "$repository"
command=${1:-}

case "$command" in
  install|start|restart|restore|upgrade|worker-upgrade)
    if [ -e "$state_dir/storage/backing-volume.json" ] || [ -L "$state_dir/storage/backing-volume.json" ]; then
      python3 "$repository/scripts/backing_volume.py" --install "$state_dir" check
    fi
    ;;
esac

case "$command" in
  install)
    [ "$#" -eq 1 ] || usage
    lock_lifecycle install
    # Run again over an installation, install rebuilds it from this checkout.
    if [ -r "$env_file" ]; then
      require_clean_checkout install
      require_database_major
    fi
    install_ryker
    ;;
  restore)
    controller_only=0
    case $# in
      2) ;;
      3) [ "$3" = --controller-only ] || usage; controller_only=1 ;;
      *) usage ;;
    esac
    [ "$controller_only" = 1 ] || refuse_separate_pool_custody
    case $2 in
      /*) backup=$2 ;;
      *) backup=$caller_dir/$2 ;;
    esac
    [ -r "$backup" ] || { echo "Cannot read backup: $backup" >&2; exit 1; }
    take_lifecycle_lock restore
    scratch=$(mktemp -d "${TMPDIR:-/tmp}/ryker-restore.XXXXXX")
    trap 'rm -rf -- "$scratch"; release_lifecycle_lock' EXIT
    trap 'exit 1' HUP INT TERM
    tar -xzf "$backup" -C "$scratch"
    if [ ! -r "$scratch/database.dump" ] || [ ! -r "$scratch/compose.env" ] ||
       [ ! -r "$scratch/ryker-state.tar.gz" ]; then
      echo "The backup does not contain Ryker's database, key custody and encrypted files. Nothing was changed." >&2
      exit 1
    fi

    restore_worker=0
    if [ "$controller_only" = 0 ] && [ -r "$scratch/worker-state.tar.gz" ]; then
      if [ "$(cat "$scratch/worker-custody" 2>/dev/null || true)" != complete-v1 ]; then
        echo "This worker archive omitted working-copy identity links. It cannot safely restore worker custody. Use --controller-only to leave the worker untouched." >&2
        exit 1
      fi
      tar -tzf "$scratch/worker-state.tar.gz" >/dev/null || {
        echo "The worker archive cannot be read. Nothing was changed." >&2
        exit 1
      }
      restore_worker=1
    fi

    archive_version=$(compose_env_value RYKER_VERSION "$scratch/compose.env")
    archive_image=$(compose_env_value RYKER_IMAGE "$scratch/compose.env")
    repin=0

    if [ -r "$env_file" ]; then
      # The two keys encrypt what the backup holds. The state-tools token signs only the tool
      # tokens of turns running now and is rotated when it leaks, so a backup taken before a
      # rotation restores (2026-10-06).
      for root in RYKER_CHECKPOINT_KEY RYKER_CREDENTIAL_KEY; do
        same_root "$root" "$scratch/compose.env" || {
          echo "The backup belongs to an installation with different encryption keys. Nothing was changed." >&2
          exit 1
        }
      done

      # The restored rows belong to the release the backup was taken on. The
      # pinned one kept running and migrated them forward again, so a restore
      # could not roll back a deploy, or ran old code on a newer schema
      # (2026-10-04 review).
      if [ "$archive_image" != "$(compose_env_value RYKER_IMAGE "$env_file")" ]; then
        docker image inspect "$archive_image" >/dev/null 2>&1 || {
          echo "The backup was taken on Ryker $archive_version, and its image $archive_image is not on this host; this installation pins $(compose_env_value RYKER_VERSION "$env_file"). Nothing was changed." >&2
          exit 1
        }
        repin=1
      fi
    else
      refuse_foreign_installation
      docker image inspect "$archive_image" >/dev/null 2>&1 || {
        echo "The backup was taken on Ryker $archive_version, and its image $archive_image is not on this host. Nothing was changed." >&2
        exit 1
      }
      mkdir -p "$state_dir"
      chmod 0700 "$state_dir"
      cp "$scratch/compose.env" "$env_file"
      chmod 0600 "$env_file"
    fi

    # Everything that can refuse the backup does so before anything changes:
    # the restore once stopped Ryker and dropped the live database first, and an
    # archive that would not restore left an empty one (2026-10-04 review).
    require_database_major
    compose up --detach --no-build --wait database
    compose exec -T database pg_restore --list <"$scratch/database.dump" >/dev/null || {
      echo "The backup's database dump cannot be read. Nothing was changed." >&2
      exit 1
    }

    compose stop ryker
    if [ "$restore_worker" = 1 ]; then
      compose stop ryker-coop
      compose stop ryker-coop-docker
    fi
    # Restored beside the live database, which is swapped out only once the
    # restore is whole and kept as ryker_before_restore until the next restore.
    compose exec -T database dropdb -U ryker --if-exists ryker_restoring
    compose exec -T database createdb -U ryker ryker_restoring
    compose exec -T database pg_restore -U ryker -d ryker_restoring --exit-on-error \
      --no-owner --no-privileges <"$scratch/database.dump" || {
      compose exec -T database dropdb -U ryker --if-exists ryker_restoring
      echo "The database did not restore. The previous database is unchanged; Ryker remains stopped. Run: scripts/compose.sh start" >&2
      exit 1
    }
    # The dump predates any revocations made after backup. Fence it offline before
    # swapping databases, leaving work, checkpoints and uncertain provider charges intact.
    compose exec -T database psql -X -U ryker -d ryker_restoring -v ON_ERROR_STOP=1 \
      --single-transaction >/dev/null <<'RESTORE_FLEET_SQL'
DO $restore$
BEGIN
  IF to_regclass('public.coop_workers') IS NULL THEN RETURN; END IF;
  UPDATE public.coop_worker_certificates SET revoked_at = now(), revoked_by = 'controller:restore'
    WHERE revoked_at IS NULL;
  DELETE FROM public.coop_worker_enrollment_tokens WHERE consumed_at IS NULL;
  UPDATE public.coop_session_placements SET state = 'revoking', lease_expires_at = now(), updated_at = now()
    WHERE state IN ('active', 'revoking', 'assigning', 'draining');
  UPDATE public.episode_work_turns t SET state_tools_endpoint = NULL, state_tools_token_sha256 = NULL
    WHERE state_tools_token_sha256 IS NOT NULL AND EXISTS
      (SELECT 1 FROM public.coop_session_placements p WHERE p.session_id = t.session_id);
  UPDATE public.coop_workers SET state = 'offline', last_seen_at = NULL WHERE state <> 'revoked';
  IF EXISTS (SELECT 1 FROM information_schema.columns WHERE table_schema = 'public'
             AND table_name = 'coop_workers' AND column_name = 'admission_stopped_at') THEN
    UPDATE public.coop_workers SET admission_stopped_at = now(), admission_stopped_by = 'controller:restore'
      WHERE state <> 'revoked' AND admission_stopped_at IS NULL;
  END IF;
  IF EXISTS (SELECT 1 FROM information_schema.columns WHERE table_schema = 'public'
             AND table_name = 'coop_workers' AND column_name = 'enrollment_epoch') THEN
    UPDATE public.coop_workers SET enrollment_epoch = gen_random_uuid();
  END IF;
  IF to_regclass('public.coop_model_runs') IS NOT NULL THEN
    UPDATE public.coop_model_runs SET expires_at = now() WHERE expires_at > now();
  END IF;
END
$restore$;
RESTORE_FLEET_SQL
    compose exec -T database psql -X -U ryker -d postgres -v ON_ERROR_STOP=1 \
      -c 'DROP DATABASE IF EXISTS ryker_before_restore' \
      -c 'ALTER DATABASE ryker RENAME TO ryker_before_restore' \
      -c 'ALTER DATABASE ryker_restoring RENAME TO ryker' >/dev/null
    compose run --rm --no-deps -T --entrypoint tar volume-init \
      -xzf - -C /var/lib/ryker <"$scratch/ryker-state.tar.gz"
    if [ "$restore_worker" = 1 ]; then
      compose up --detach --no-build --wait volume-init
      # Overlaying older SQLite onto newer journals and working copies mixes
      # custody generations. Move current contents aside on their own volumes
      # first; retain them for rescue, including every hardlink and dirty file.
      # shellcheck disable=SC2016 # Evaluated inside the worker container.
      compose run --rm --no-deps -T --entrypoint sh ryker-coop -ec '
        for root in "$1/coop" "$1/ryker-coop"; do
          held=$(mktemp -d "$root/.restore-held.XXXXXX")
          for entry in "$root"/* "$root"/.[!.]* "$root"/..?*; do
            [ -e "$entry" ] || [ -L "$entry" ] || continue
            case ${entry##*/} in .restore-held.*) continue ;; esac
            mv "$entry" "$held/"
          done
          echo "Previous worker state retained at $held" >&2
        done
        tar -xzf - -C "$1" coop ryker-coop
        # The paired worker keeps its workspace. The controller fenced every old
        # certificate, including the identity and invitation just unpacked here.
        for entry in coop/sessions/identity.json ryker-coop/enrolled ryker-coop/enrollment-token; do
          rm -f -- "$1/$entry"
        done
      ' -- /var/lib <"$scratch/worker-state.tar.gz"
    fi
    if [ "$repin" = 1 ]; then
      pin_release "$archive_version" "$archive_image"
      echo "Pinned Ryker $archive_version, the release the backup was taken on."
    fi
    compose up --detach --no-build --wait ryker
    if [ "$restore_worker" = 1 ]; then
      compose exec -T ryker /opt/ryker/bin/ryker eval 'Ryker.Release.prepare_bundled_coop(log: false)'
      compose up --detach --no-build --wait ryker-coop
    fi
    wait_ready restore
    echo "The database Ryker ran on before is kept as ryker_before_restore."
    ;;
  status)
    require_install
    compose ps
    ;;
  logs)
    require_install
    shift
    compose logs --tail 200 --follow "$@"
    ;;
  stop)
    require_install
    lock_lifecycle stop
    compose stop
    ;;
  start)
    require_install
    lock_lifecycle start
    require_database_major
    compose up --detach --no-build --wait ryker ryker-coop
    start_models
    wait_ready
    ;;
  restart)
    require_install
    lock_lifecycle restart
    compose restart
    compose up --detach --no-build --wait ryker ryker-coop
    start_models
    wait_ready
    ;;
  upgrade)
    require_install
    require_clean_checkout upgrade
    require_published_head
    lock_lifecycle upgrade
    require_database_major
    python3 "$repository/scripts/storage_maintenance.py" --prepare-build --env-file "$env_file"
    replaced=$(running_image)
    release=$(head_release)
    pin_release "$release" "ryker:$release"
    echo "Upgrading to $release."
    # The worker moves only with worker-upgrade, which prepares its box first;
    # an upgrade that rebuilt or repinned it restarted it unprepared, or put
    # back an older image a script still named (2026-10-14).
    worker=$(running_worker_image)
    if [ -n "$worker" ] && [ "$worker" != "$(compose_env_value RYKER_COOP_IMAGE "$env_file")" ]; then
      pin_value RYKER_COOP_IMAGE "$worker"
      echo "Kept the running worker image $worker."
    fi
    # Each image names its digest, so one the install has is the one it would fetch: the
    # registry is asked only for those it lacks. The tenant install's upgrade stopped on
    # 2026-10-17 when Docker Hub's TLS handshake timed out while it checked a database image the
    # install already had.
    compose pull --ignore-buildable --policy missing
    if supplied_worker_image; then
      compose build ryker
    else
      compose build ryker ryker-coop
    fi
    # As a deploy does: migrations run on their own, with the new image and the
    # running release stopped, not inside the container's healthcheck budget.
    compose stop ryker
    compose run --rm --no-deps -T --entrypoint /opt/ryker/bin/ryker ryker \
      eval 'Ryker.Release.migrate()' || {
      echo "The database did not migrate, and Ryker is stopped. Restore the backup you took before upgrading: scripts/compose.sh restore FILE" >&2
      exit 1
    }
    compose up --detach --wait ryker ryker-coop
    start_models --build
    wait_ready
    remove_older_releases "$(compose_env_value RYKER_IMAGE "$env_file")" "$replaced"
    ;;
  worker-upgrade)
    # The bundled worker moves to the Coop the worker Dockerfile pins: build
    # it, preserve the canonical sign-in, prepare its box on the live worker's
    # volumes while that worker keeps working, then swap only the worker. By
    # hand this was a dozen steps across five copies of the pin (2026-10-14).
    [ "$#" -eq 1 ] || usage
    require_install
    require_clean_checkout worker-upgrade
    lock_lifecycle worker-upgrade
    if ! image=$(worker_image "$repository"); then
      echo "deploy/compose/coop/Dockerfile names no COOP_REVISION." >&2
      exit 1
    fi
    replaced=$(running_worker_image)
    if [ "$replaced" = "$image" ]; then
      wait_ready
      pin_value RYKER_COOP_IMAGE "$image"
      echo "The worker already runs $image."
      exit 0
    fi
    # Prewarm builds in the nested daemon even when the outer image is cached.
    python3 "$repository/scripts/storage_maintenance.py" --prepare-build --env-file "$env_file"
    if ! docker image inspect "$image" >/dev/null 2>&1; then
      docker build --file "$repository/deploy/compose/coop/Dockerfile" --tag "$image" "$repository"
    fi
    # The new image in the worker's own place: its volumes, network and the
    # Docker daemon it builds boxes with. The environment wins over the file.
    env RYKER_COOP_IMAGE="$image" docker compose --env-file "$env_file" run --rm --no-deps -T \
      --entrypoint sh ryker-coop -s <"$repository/deploy/compose/coop/prewarm.sh"
    worker_container=$(compose ps --quiet ryker-coop)
    [ -n "$worker_container" ] || { echo "Cannot inspect the running worker." >&2; exit 1; }
    worker_state_volume=$(docker inspect --format '{{range .Mounts}}{{if eq .Destination "/var/lib/coop"}}{{.Name}}{{end}}{{end}}' "$worker_container")
    case $worker_state_volume in
      '' | *[!A-Za-z0-9_.-]*) echo "Cannot identify the worker's state volume." >&2; exit 1 ;;
    esac
    worker_drain_owner="operator:worker-upgrade:$(openssl rand -hex 16)"
    worker_drain_at=
    trap finish_worker_upgrade EXIT
    trap 'exit 1' HUP INT TERM
    drain=$(compose exec -T ryker /opt/ryker/bin/ryker eval \
      "case Ryker.Release.worker_lifecycle(:drain, \"ryker-compose\", \"$worker_drain_owner\") do {:ok, %{\"status\" => \"draining\", \"drain_requested_at\" => at}} -> IO.puts(\"RYKER_UPGRADE_DRAIN=\" <> DateTime.to_iso8601(at)); error -> IO.inspect(error); System.halt(1) end") || {
      echo "Cannot acquire an upgrade drain; the previous worker is still running." >&2
      exit 1
    }
    worker_drain_at=$(printf '%s\n' "$drain" | sed -n 's/^RYKER_UPGRADE_DRAIN=//p')
    case $worker_drain_at in
      '' | *[!0-9TZ.:+-]*) echo "The upgrade drain receipt is invalid; inspect the worker before resuming it." >&2; worker_drain_at=; exit 1 ;;
    esac
    deadline=$(($(date +%s) + ${RYKER_WORKER_IDLE_TIMEOUT:-600}))
    while :; do
      busy=$(worker_commands_in_flight) || { echo "Cannot count the worker's commands; refusing to restart it." >&2; exit 1; }
      if [ "$busy" = 0 ]; then
        if native=$(worker_native_quiescence); then
          [ -n "$native" ] || { echo "The native work check returned no evidence." >&2; exit 1; }
          break
        else
          native_status=$?
          if [ "$native_status" != 3 ]; then
            echo "Cannot inspect native worker work; refusing to restart it." >&2
            exit 1
          fi
        fi
        echo "Waiting for native worker work: $native"
      else
        echo "Waiting for the worker's $busy commands in flight."
      fi
      if [ "$(date +%s)" -ge "$deadline" ]; then
        echo "The worker is still carrying out $busy commands or native work; it runs ${replaced:-nothing} still. Run worker-upgrade again later." >&2
        exit 1
      fi
      sleep 10
    done
    env RYKER_COOP_IMAGE="$image" docker compose --env-file "$env_file" up --detach --no-build --wait --no-deps ryker-coop
    # Controller readiness requires eligible capacity. A healthy replacement must resume
    # first, then its next heartbeat makes it eligible again.
    release_worker_upgrade_drain
    if ! wait_ready; then
      echo "The replacement worker runs $image, but controller readiness failed; the old pin is retained. Inspect it before another upgrade." >&2
      exit 1
    fi
    pin_value RYKER_COOP_IMAGE "$image"
    remove_older_worker_images "$image" "$replaced"
    echo "The worker runs $image; it ran ${replaced:-nothing}, which stays as the way back."
    ;;
  sign-in)
    [ "$#" -eq 1 ] || usage
    require_install
    sign_in_link
    ;;
  worker-token)
    # A one-time enrolment token for a worker this installation does not run
    # itself, printed once. Each value is a plain reference, never Elixir.
    require_install
    [ "$#" -eq 4 ] || usage
    for value in "$2" "$3" "$4"; do
      case $value in
        '' | *[!A-Za-z0-9._:-]*)
          echo "Worker, workspace and operator references use letters, digits, '.', '_', ':' and '-'." >&2
          exit 1
          ;;
      esac
    done
    compose exec -T ryker /opt/ryker/bin/ryker eval \
      "Ryker.Release.issue_worker_token(\"$2\", \"$3\", \"$4\")"
    ;;
  worker-drain | worker-resume | worker-revoke | worker-stop-admission | worker-start-admission)
    # Drain stops new work and lets held work finish, resume takes a drained
    # worker back, and revoke cuts a worker off at once. Each value is a plain
    # reference, never Elixir. Admission controls leave existing workflows running.
    require_install
    [ "$#" -eq 3 ] || usage
    for value in "$2" "$3"; do
      case $value in
        '' | *[!A-Za-z0-9._:-]*)
          echo "Worker and operator references use letters, digits, '.', '_', ':' and '-'." >&2
          exit 1
          ;;
      esac
    done
    case $1 in
      worker-stop-admission) action=stop_admission ;;
      worker-start-admission) action=start_admission ;;
      *) action=${1#worker-} ;;
    esac
    compose exec -T ryker /opt/ryker/bin/ryker eval \
      "case Ryker.Release.worker_lifecycle(:$action, \"$2\", \"$3\") do {:ok, _} -> :ok; error -> IO.inspect(:stderr, error); System.halt(1) end"
    ;;
  fleet-submit-local)
    require_install
    [ "$#" -ge 6 ] || usage
    need coop
    id=$2 environment=$3 repo=$4 base=$6
    shift 6
    umask 077
    tmp=$(mktemp -d)
    trap 'rm -rf "$tmp"' EXIT
    head -c 12001 > "$tmp/prompt"
    prompt_bytes=$(wc -c < "$tmp/prompt" | tr -d ' ')
    if [ "$prompt_bytes" -lt 1 ] || [ "$prompt_bytes" -gt 12000 ]; then
      echo "The prompt must contain 1 to 12000 UTF-8 bytes." >&2
      exit 1
    fi
    coop sessions fleet snapshot "$id" "$repo" "$local_source" "$base" "$@" > "$tmp/workspace"
    bytes=$(wc -c < "$tmp/workspace" | tr -d ' ')
    if command -v sha256sum >/dev/null 2>&1; then
      digest=$(sha256sum < "$tmp/workspace")
    else
      digest=$(shasum -a 256 < "$tmp/workspace")
    fi
    cat "$tmp/prompt" "$tmp/workspace" | compose exec -T -e RYKER_JOB_PURPOSE -e RYKER_JOB_CPU_MILLIS -e RYKER_JOB_MEMORY_MIB -e "RYKER_JOB_ID=$id" -e "RYKER_JOB_ENVIRONMENT=$environment" -e "RYKER_JOB_REPOSITORY=$repo" -e "RYKER_JOB_COMMIT=$base" -e "RYKER_JOB_INPUT_BYTES=$bytes" -e "RYKER_JOB_INPUT_SHA=${digest%% *}" -e "RYKER_JOB_PROMPT_BYTES=$prompt_bytes" ryker /opt/ryker/bin/ryker eval \
      'Ryker.Release.fleet_submit_local(System.fetch_env!("RYKER_JOB_ID"), %{environment: System.fetch_env!("RYKER_JOB_ENVIRONMENT"), repository: System.fetch_env!("RYKER_JOB_REPOSITORY"), commit: System.fetch_env!("RYKER_JOB_COMMIT"), purpose: System.get_env("RYKER_JOB_PURPOSE"), cpu_millis: System.get_env("RYKER_JOB_CPU_MILLIS"), memory_mib: System.get_env("RYKER_JOB_MEMORY_MIB")}, String.to_integer(System.fetch_env!("RYKER_JOB_PROMPT_BYTES")), %{"sha256" => System.fetch_env!("RYKER_JOB_INPUT_SHA"), "byte_size" => String.to_integer(System.fetch_env!("RYKER_JOB_INPUT_BYTES"))}) |> Ryker.Release.print_fleet_result()'
    ;;
  fleet-submit)
    require_install
    [ "$#" -eq 4 ] || [ "$#" -eq 5 ] || usage
    compose exec -T -e RYKER_JOB_PURPOSE -e RYKER_JOB_CPU_MILLIS -e RYKER_JOB_MEMORY_MIB -e "RYKER_JOB_ID=$2" -e "RYKER_JOB_COMMIT=${5:-}" -e "RYKER_JOB_ENVIRONMENT=$3" -e "RYKER_JOB_REPOSITORY=$4" ryker /opt/ryker/bin/ryker eval \
      'Ryker.Release.fleet_submit(System.fetch_env!("RYKER_JOB_ID"), %{environment: System.fetch_env!("RYKER_JOB_ENVIRONMENT"), repository: System.fetch_env!("RYKER_JOB_REPOSITORY"), purpose: System.get_env("RYKER_JOB_PURPOSE"), cpu_millis: System.get_env("RYKER_JOB_CPU_MILLIS"), memory_mib: System.get_env("RYKER_JOB_MEMORY_MIB"), commit: case System.get_env("RYKER_JOB_COMMIT") do "" -> nil; sha -> sha end}, IO.read(:stdio, 12_001)) |> Ryker.Release.print_fleet_result()'
    ;;
  fleet-checkout|fleet-artifacts)
    require_install
    case "$1" in
      fleet-checkout) [ "$#" -eq 4 ] || usage ;;
      fleet-artifacts) [ "$#" -ge 3 ] || usage ;;
    esac
    operation=${1#fleet-}
    shift
    need coop
    # The FIFO separates the binary stream from release logs without spooling the checkpoint.
    # shellcheck disable=SC2016
    compose exec -T -e "RYKER_JOB_ID=$1" ryker sh -ec '
      umask 077
      tmp=$(mktemp -d)
      reader=
      cleanup() {
        if [ -n "$reader" ]; then kill "$reader" 2>/dev/null || true; wait "$reader" 2>/dev/null || true; fi
        rm -rf "$tmp"
      }
      trap cleanup EXIT
      cd "$tmp"
      mkfifo -m 600 workspace.pipe
      cat workspace.pipe &
      reader=$!
      /opt/ryker/bin/ryker eval '\''Ryker.Release.fleet_export(System.fetch_env!("RYKER_JOB_ID")) |> Ryker.Release.print_fleet_result()'\'' >&2
      wait "$reader"
      reader=
    ' | coop sessions fleet "$operation" "$@"
    ;;
  fleet-show)
    require_install
    [ "$#" -eq 2 ] || usage
    compose exec -T -e "RYKER_JOB_ID=$2" ryker /opt/ryker/bin/ryker eval \
      'Ryker.Release.fleet_status(System.fetch_env!("RYKER_JOB_ID")) |> Ryker.Release.print_fleet_result()'
    ;;
  fleet-cancel)
    require_install
    [ "$#" -eq 2 ] || usage
    compose exec -T -e "RYKER_JOB_ID=$2" ryker /opt/ryker/bin/ryker eval \
      'Ryker.Release.fleet_cancel(System.fetch_env!("RYKER_JOB_ID")) |> Ryker.Release.print_fleet_result()'
    ;;
  fleet-forward)
    require_install
    [ "$#" -eq 4 ] || usage
    need coop
    gateway=$(compose port ryker 4322)
    # Keep the bearer inside the pipe. The operator URL names only the local preview.
    # shellcheck disable=SC2016
    compose exec -T -e "RYKER_JOB_ID=$2" -e "RYKER_SERVICE=$3" -e "RYKER_PORT=$4" ryker sh -ec '
      umask 077
      tmp=$(mktemp -d)
      trap '\''rm -rf "$tmp"'\'' EXIT
      cd "$tmp"
      /opt/ryker/bin/ryker eval '\''Ryker.Release.fleet_forward(System.fetch_env!("RYKER_JOB_ID"), System.fetch_env!("RYKER_SERVICE"), System.fetch_env!("RYKER_PORT")) |> Ryker.Release.print_fleet_result()'\'' >&2
      cat preview.json
    ' | coop sessions fleet forward "$gateway"
    ;;
  fleet-services)
    require_install
    [ "$#" -eq 2 ] || usage
    compose exec -T -e "RYKER_JOB_ID=$2" ryker /opt/ryker/bin/ryker eval \
      'Ryker.Release.fleet_services(System.fetch_env!("RYKER_JOB_ID")) |> Ryker.Release.print_fleet_result()'
    ;;
  fleet-service-logs)
    require_install
    [ "$#" -ge 4 ] && [ "$#" -le 5 ] || usage
    compose exec -T -e "RYKER_JOB_ID=$2" -e "RYKER_SERVICE=$3" -e "RYKER_CONTAINER=$4" -e "RYKER_CURSOR=${5:-}" ryker /opt/ryker/bin/ryker eval \
      'Ryker.Release.fleet_service_logs(System.fetch_env!("RYKER_JOB_ID"), System.fetch_env!("RYKER_SERVICE"), System.fetch_env!("RYKER_CONTAINER"), System.fetch_env!("RYKER_CURSOR")) |> Ryker.Release.print_fleet_result()'
    ;;
  fleet-events)
    require_install
    [ "$#" -ge 2 ] && [ "$#" -le 3 ] || usage
    compose exec -T -e "RYKER_JOB_ID=$2" -e "RYKER_PAGE=${3:-1}" ryker /opt/ryker/bin/ryker eval \
      'Ryker.Release.fleet_page(:events, System.fetch_env!("RYKER_JOB_ID"), System.fetch_env!("RYKER_PAGE")) |> Ryker.Release.print_fleet_result()'
    ;;
  fleet-list|fleet-workers)
    require_install
    [ "$#" -le 2 ] || usage
    compose exec -T -e "RYKER_VIEW=$1" -e "RYKER_PAGE=${2:-1}" ryker /opt/ryker/bin/ryker eval \
      'kind = if System.fetch_env!("RYKER_VIEW") == "fleet-list", do: :jobs, else: :workers
       Ryker.Release.fleet_page(kind, nil, System.fetch_env!("RYKER_PAGE")) |> Ryker.Release.print_fleet_result()'
    ;;
  replay)
    # A private replay of one retained Slack message, as a Slack operator: the
    # normal admission and Work path runs with every visible Slack effect
    # forbidden. Each value is a plain reference, never Elixir.
    require_install
    [ "$#" -eq 5 ] || usage
    for value in "$2" "$3" "$4" "$5"; do
      case $value in
        '' | *[!A-Za-z0-9._:-]*)
          echo "Replay references use letters, digits, '.', '_', ':' and '-'." >&2
          exit 1
          ;;
      esac
    done
    compose exec -T ryker /opt/ryker/bin/ryker eval \
      "Ryker.Release.replay(\"$2\", \"$3\", \"$4\", \"$5\")"
    ;;
  replay-show)
    require_install
    [ "$#" -eq 2 ] || usage
    case $2 in
      '' | *[!A-Za-z0-9._:-]*)
        echo "Replay references use letters, digits, '.', '_', ':' and '-'." >&2
        exit 1
        ;;
    esac
    compose exec -T ryker /opt/ryker/bin/ryker eval "Ryker.Release.replay_status(\"$2\")"
    ;;
  doctor)
    require_install
    [ "$#" -eq 1 ] || usage
    compose exec -T ryker /opt/ryker/bin/ryker eval 'Ryker.Release.doctor()'
    ;;
  backup)
    controller_only=0
    case $# in
      1) ;;
      2) [ "$2" = --controller-only ] || usage; controller_only=1 ;;
      *) usage ;;
    esac
    [ "$controller_only" = 1 ] || refuse_separate_pool_custody
    require_install
    take_lifecycle_lock backup
    backup_dir=$state_dir/backups
    mkdir -p "$backup_dir"
    chmod 0700 "$backup_dir"
    scratch=$(mktemp -d "${TMPDIR:-/tmp}/ryker-backup.XXXXXX")
    restart_controller=0
    restart_worker=0
    restart_worker_docker=0
    finish_backup() {
      backup_status=$?
      if [ "$restart_worker_docker" = 1 ]; then
        compose start ryker-coop-docker >/dev/null || backup_status=1
      fi
      if [ "$restart_worker" = 1 ]; then
        compose start ryker-coop >/dev/null || backup_status=1
      fi
      if [ "$restart_controller" = 1 ]; then
        compose start ryker >/dev/null || backup_status=1
      fi
      rm -rf -- "$scratch"
      release_lifecycle_lock
      exit "$backup_status"
    }
    trap finish_backup EXIT
    trap 'exit 1' HUP INT TERM
    running_services=$(compose ps --status running --services)
    if printf '%s\n' "$running_services" | grep -qx ryker; then
      echo "Pausing Ryker to capture the database and encrypted files consistently." >&2
      restart_controller=1
      compose stop ryker
    fi
    if [ "$controller_only" = 0 ]; then
      if printf '%s\n' "$running_services" | grep -qx ryker-coop; then
        restart_worker=1
        compose stop ryker-coop
      fi
      if printf '%s\n' "$running_services" | grep -qx ryker-coop-docker; then
        restart_worker_docker=1
        compose stop ryker-coop-docker
      fi
    fi
    compose exec -T database pg_dump -U ryker -d ryker --format=custom --no-owner --no-privileges >"$scratch/database.dump"
    compose run --rm --no-deps -T --entrypoint tar volume-init \
      -czf - -C /var/lib/ryker . >"$scratch/ryker-state.tar.gz"
    cp "$env_file" "$scratch/compose.env"
    # job-sources also holds live repository-forks. Capturing private anchors
    # without those forks split their hardlinks on rollback and quarantined
    # retained work. One quiesced archive preserves both halves and SQLite WAL.
    if [ "$controller_only" = 0 ]; then
      compose run --rm --no-deps -T --entrypoint tar ryker-coop \
        -czf - -C /var/lib \
        --exclude='coop/.restore-held.*' --exclude='ryker-coop/.restore-held.*' \
        --exclude=coop/sessions/control.sock --exclude=coop/sessions/lock --exclude='coop/sessions.*' \
        --exclude=coop/tmp coop ryker-coop >"$scratch/worker-state.tar.gz"
      printf 'complete-v1\n' >"$scratch/worker-custody"
    fi
    chmod 0600 "$scratch"/*
    backup=$backup_dir/ryker-latest.tar.gz
    if [ "$controller_only" = 1 ]; then
      write_backup "$backup" "$scratch" database.dump ryker-state.tar.gz compose.env
    else
      write_backup "$backup" "$scratch" database.dump ryker-state.tar.gz worker-state.tar.gz worker-custody compose.env
    fi
    echo "$backup"
    ;;
  uninstall)
    refuse_separate_pool_custody
    require_install
    lock_lifecycle uninstall
    compose down
    echo "Ryker stopped. Data and keys remain in Docker volumes and $env_file."
    ;;
  destroy)
    refuse_separate_pool_custody
    require_install
    [ "${RYKER_DESTROY_CONFIRM:-}" = "delete-ryker-data" ] || {
      echo "This deletes Ryker's database, stored work, and encryption keys." >&2
      echo "Run again with RYKER_DESTROY_CONFIRM=delete-ryker-data only if that is intended." >&2
      exit 1
    }
    lock_lifecycle destroy
    compose down --volumes
    rm -f -- "$env_file"
    echo "Ryker containers, volumes, and generated keys were deleted. This cannot be recovered without a backup."
    ;;
  *)
    usage
    ;;
esac
