# shellcheck shell=sh
# shellcheck disable=SC2154 # state_dir and env_file belong to the script that sources this
# What scripts/deploy.sh, scripts/compose.sh and scripts/watchdog.sh share about
# the Compose project: how compose.env is read, one lifecycle command at a
# time, how a release is pinned, and where and how the console is asked
# whether it is ready.

# Its Bash callers probe a daemon that can itself be hung. Give the command and
# timer separate process groups so neither a Docker plugin nor a sleeping timer
# outlives the probe. Preserve stdin for streamed builds and the exit code.
within_deadline() (
  duration=$1
  shift
  set -m
  (set +m; "$@") <&0 &
  command_pid=$!
  (
    set +m
    sleep "$duration"
    kill -ALRM -- "-$command_pid" 2>/dev/null || exit 0
    sleep 1
    kill -KILL -- "-$command_pid" 2>/dev/null
  ) </dev/null >/dev/null 2>&1 &
  timer_pid=$!
  trap 'kill -KILL -- "-$command_pid" "-$timer_pid" 2>/dev/null || :; exit 1' HUP INT TERM
  status=0
  wait "$command_pid" 2>/dev/null || status=$?
  kill -KILL -- "-$timer_pid" "-$command_pid" 2>/dev/null || :
  wait "$timer_pid" 2>/dev/null || :
  exit "$status"
)

# Only these operations may cross from a pool decision into the live controller.
# An acknowledgement can contain an Ecto struct; only data-returning calls encode it.
pool_release_expression() {
  operation=$1
  actor=${2:-}
  instant=${3:-}
  case $operation in
    accounts) call='Ryker.Release.model_account_statuses("ryker-compose", log: false)' ;;
    issue-held|issue-active)
      hold=true; [ "$operation" = issue-held ] || hold=false
      call="Ryker.Release.issue_worker_token(\"ryker-pool\", \"ryker-compose\", \"operator:worker-pool\", stop_admission: $hold, log: false)" ;;
    stop-retained) call='Ryker.Release.worker_lifecycle(:stop_admission, "ryker-compose", "operator:worker-pool", log: false)' ;;
    drain|resume-upgrade|resume-admission)
      if [ "$operation" = resume-admission ]; then
        [ "$actor" = operator:worker-pool ] || return 1
      else
        case $actor in operator:worker-upgrade:pool:?*) ;; *) return 1 ;; esac
        case $actor in *[!A-Za-z0-9._:-]*) return 1 ;; esac
      fi
      if [ "$operation" = drain ]; then
        call="Ryker.Release.worker_lifecycle(:drain, \"ryker-pool\", \"$actor\", log: false)"
      else
        case $instant in ''|*[!0-9T:.+Z-]*) return 1 ;; esac
        method=Ryker.Release.resume_worker_upgrade
        [ "$operation" != resume-admission ] || method=Ryker.Release.resume_worker_admission
        call="$method(\"ryker-pool\", \"$actor\", \"$instant\", log: false)"
      fi ;;
    *) return 1 ;;
  esac
  case $operation in
    accounts|drain) success='{:ok, value} -> IO.puts(Jason.encode!(value))' ;;
    issue-*) success='{:ok, value} -> IO.puts(DateTime.to_iso8601(value.expires_at)); IO.write(value.token)' ;;
    *) success='{:ok, _} -> :ok' ;;
  esac
  printf 'case %s do %s; _ -> System.halt(1) end\n' "$call" "$success"
}

# Two deploys, or a backup beside a restore, each stopped and started the one
# ryker project under the other: a backup lost its quiet database and a probe
# passed the wrong release (2026-10-04 review).
#
# The lock is a directory, because mkdir is atomic and macOS has no flock. Its
# owner file names the process and the command; a lock whose process is gone
# is taken over.

# The bundled worker's image is named for the Coop its Dockerfile pins and for what else is built
# into it: that Dockerfile, the worker's entrypoint and the box Dockerfile. Named for the Coop
# alone, a change to one of the others reached no install that had built that Coop's image
# already: worker-upgrade found the name and built nothing (2026-10-17). Callers take it from a
# command substitution, so its variables stay its own.
worker_image() {
  worker_recipe="$1/deploy/compose/coop"
  worker_revision=$(sed -n 's/^ARG COOP_REVISION=//p' "$worker_recipe/Dockerfile" 2>/dev/null)
  case $worker_revision in
    *[!0-9a-f]* | "") return 1 ;;
  esac
  worker_inputs=$(cat "$worker_recipe/Dockerfile" "$worker_recipe/entrypoint.sh" \
    "$worker_recipe/Box.Dockerfile" 2>/dev/null | sha256_hex)
  printf 'ryker-coop:%s-%s\n' "$(printf '%s' "$worker_revision" | cut -c1-8)" \
    "$(printf '%s' "$worker_inputs" | cut -c1-8)"
}

sha256_hex() {
  if command -v sha256sum >/dev/null 2>&1; then sha256sum; else shasum -a 256; fi | cut -d' ' -f1
}

lifecycle_busy() {
  echo "Another Ryker lifecycle command is running or initializing at $lifecycle_lock. Wait for it to finish. Remove an abandoned lock only after checking its owner." >&2
  exit 75
}

take_lifecycle_lock() {
  lifecycle_lock=$state_dir/lifecycle.lock
  mkdir -p "$state_dir"

  # An empty owner may be a backup between mkdir and publication. Reclaim
  # only a known dead owner, with one contender replacing it in place.
  if ! mkdir "$lifecycle_lock" 2>/dev/null; then
    holder=$(cat "$lifecycle_lock/owner" 2>/dev/null) || lifecycle_busy
    holder_pid=${holder%% *}
    case $holder_pid in ''|*[!0-9]*) lifecycle_busy ;; esac
    if kill -0 "$holder_pid" 2>/dev/null; then lifecycle_busy; fi
    mkdir "$lifecycle_lock/reclaim" 2>/dev/null || lifecycle_busy
    if [ "$(cat "$lifecycle_lock/owner" 2>/dev/null)" != "$holder" ]; then
      rmdir "$lifecycle_lock/reclaim"
      lifecycle_busy
    fi
  fi

  owner_file=$(mktemp "$lifecycle_lock/owner.XXXXXX")
  lifecycle_owner="$$ $1 ${owner_file##*.}"
  echo "$lifecycle_owner" >"$owner_file"
  mv "$owner_file" "$lifecycle_lock/owner"
  rmdir "$lifecycle_lock/reclaim" 2>/dev/null || :
  lifecycle_locked=1
}

release_lifecycle_lock() {
  if [ "${lifecycle_locked:-0}" = 1 ]; then
    if [ "$(cat "$lifecycle_lock/owner" 2>/dev/null)" = "$lifecycle_owner" ]; then
      rm -f "$lifecycle_lock/owner"
      rmdir "$lifecycle_lock" 2>/dev/null || :
    fi
    lifecycle_locked=0
  fi
}

# Update the effective assignments together. The reader and writer both
# recognize indented and exported names. Keep unrelated lines untouched.
pin_values() (
  pinned=$(mktemp "$state_dir/.compose.env.XXXXXX")
  trap 'rm -f "$pinned"' EXIT
  awk '
    BEGIN {
      for (i = 1; i < ARGC - 1; i += 2) {
        key = ARGV[i]
        order[++n] = key
        value[key] = ARGV[i+1]
        delete ARGV[i]
        delete ARGV[i+1]
      }
    }
    {
      name = $0
      sub(/^[[:space:]]*(export[[:space:]]+)?/, "", name)
      sub(/=.*/, "", name)
      if (index($0, "=") && name in value) {
        if (!seen[name]++) print name "=" value[name]
        next
      }
      print
    }
    END { for (i = 1; i <= n; i++) if (!seen[order[i]]) print order[i] "=" value[order[i]] }' "$@" "$env_file" >"$pinned" || exit 1
  chmod 0600 "$pinned" && mv -f "$pinned" "$env_file"
)

pin_release() {
  pin_values RYKER_VERSION "$1" RYKER_IMAGE "$2"
}

# compose_env_value KEY FILE prints KEY's last assignment in FILE as Compose
# reads it: without an `export` in front or the quotes around it. The three
# scripts each read the file their own way, and a quoted RYKER_CONTROL_PORT,
# which Compose accepts, sent deploy.sh to a port that does not exist
# (2026-10-04 review). The file is never sourced: it holds the database
# password and every root key.
compose_env_value() {
  sed -n "s/^[[:space:]]*\(export[[:space:]][[:space:]]*\)\{0,1\}$1=//p" "$2" 2>/dev/null | tail -n 1 |
    sed -e 's/^"\(.*\)"$/\1/' -e "s/^'\(.*\)'\$/\1/"
}

# Both deploy.sh and a source upgrade use the bare version for an annotated
# release tag. Only untagged builds carry their commit in the version itself.
release_commit() (
  case $2 in
    ''|*[!0-9A-Za-z.-]*) return 1 ;;
  esac
  commit=$(printf '%s' "$2" | sed -n 's/.*[.-]g\([0-9a-f]\{7,40\}\)$/\1/p')
  if [ -z "$commit" ]; then
    commit="refs/tags/v$2^{tag}"
  fi
  git -C "$1" rev-parse --verify -q "$commit^{commit}" 2>/dev/null
)

# Where the host reaches the console: the address it is published on
# (RYKER_CONTROL_BIND, which Ryker requires to be 127.0.0.1 or ::1) and its
# port. The probes asked 127.0.0.1 whatever the bind, or wrote ::1 into a URL
# without its brackets (2026-10-04 review).
control_origin() {
  case $1 in
    "") printf 'http://127.0.0.1:%s\n' "$2" ;;
    *:*) printf 'http://[%s]:%s\n' "$1" "$2" ;;
    *) printf 'http://%s:%s\n' "$1" "$2" ;;
  esac
}

# probe_console ORIGIN asks the console whether it is healthy and ready and
# which release answers, and sets healthz_code, readyz_code, readyz_body (the
# first line of /readyz) and running_version. Each request gets three seconds,
# and one that is not answered reads as 000.
# shellcheck disable=SC2034 # the script that sources this reads what it sets
probe_console() {
  probe_headers=$(mktemp)
  probe_body=$(mktemp)
  healthz_code=$(curl --silent --output /dev/null --write-out '%{http_code}' --max-time 3 \
    "$1/healthz" 2>/dev/null) || true
  readyz_code=$(curl --silent --dump-header "$probe_headers" --output "$probe_body" \
    --write-out '%{http_code}' --max-time 3 "$1/readyz" 2>/dev/null) || true
  readyz_body=$(head -n 1 "$probe_body" 2>/dev/null) || true
  running_version=$(awk 'tolower($1) == "x-ryker-version:" { sub(/\r$/, "", $2); print $2; exit }' \
    "$probe_headers" 2>/dev/null) || true
  rm -f "$probe_headers" "$probe_body"
}

# write_backup ARCHIVE DIRECTORY FILE... packs the FILEs in DIRECTORY into
# ARCHIVE, owner-only, under a hidden name until it is whole: a backup written
# under its final name and cut short looked like a good one (2026-10-04 review).
write_backup() {
  backup_archive=$1
  backup_partial=$(dirname "$backup_archive")/.partial-$(basename "$backup_archive")
  shift
  if (umask 077 && tar -czf "$backup_partial" -C "$@"); then
    if ! mv -f "$backup_partial" "$backup_archive"; then
      rm -f "$backup_partial"
      return 1
    fi
    # Every producer shares this directory and lifecycle lock. Only a complete
    # replacement may remove earlier manual, scheduled or upgrade archives.
    for old_backup in "$(dirname "$backup_archive")"/*.tar.gz; do
      [ "$old_backup" = "$backup_archive" ] || [ ! -f "$old_backup" ] || rm -f -- "$old_backup" || return 1
    done
  else
    rm -f "$backup_partial"
    return 1
  fi
}
