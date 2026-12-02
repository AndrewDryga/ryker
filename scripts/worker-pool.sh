#!/usr/bin/env bash
# Operate the separate Compose worker on its recorded Docker engine. Keep the
# Docker client, credentials, private files and atomic writes on the operator's host.
set -euo pipefail
umask 077
root=$(cd "$(dirname "$0")/.." && pwd -P)
# shellcheck source=scripts/compose-lifecycle.sh
. "$root/scripts/compose-lifecycle.sh"

fail() { echo "worker pool: $*" >&2; exit 1; }
action=${1:-}
case $action in install|start|status|maintain|activate|upgrade|--image-pins) ;; *) fail "expected install, start, status, maintain, activate or upgrade" ;; esac
shift
install_dir=${RYKER_INSTALL_STATE:-$root/.ryker}
if [[ $# == 2 && $1 == --state-dir ]]; then install_dir=$2; shift 2; fi
[[ $# == 0 ]] || fail "unexpected arguments"
absent() {
  case $action in
    status) echo "No dedicated worker pool is installed."; exit 0 ;;
    maintain|upgrade) exit 0 ;;
    *) fail "no worker pool is installed; run scripts/worker-pool.sh install" ;;
  esac
}
[[ -d $install_dir ]] || absent
install_dir=$(cd "$install_dir" && pwd -P)
pool=$install_dir/worker-pool
manifest=$pool/state.json
if [[ ! -e $pool && ! -L $pool ]]; then
  [[ $action == install ]] || absent
  mkdir -m 700 "$pool" || [[ -d $pool ]]
fi
private() {
  local mode
  [[ ! -L $1 && -O $1 ]] || fail "worker pool state must be private and owned by this operator"
  mode=$(stat -c %a "$1" 2>/dev/null) || mode=$(stat -f %Lp "$1") || fail "cannot inspect worker pool permissions"
  [[ $mode == *00 ]] || fail "worker pool state must be private and owned by this operator"
}
[[ -d $pool ]] || fail "invalid worker pool directory"
private "$pool"
if [[ ! -e $manifest && ! -L $manifest && $action != install ]]; then absent; fi

tmp=$(mktemp -d)
helper=
drain_owned=0
cleanup() {
  local status=$?
  trap - EXIT
  if [[ $drain_owned == 1 ]]; then (set -e; resume_upgrade) || status=1; fi
  if [[ -n $helper ]]; then
    exec 3>&- 4<&-
    kill -TERM -- "-$helper" 2>/dev/null || :
    for _ in 1 2 3 4 5; do kill -0 "$helper" 2>/dev/null || break; sleep 0.1; done
    kill -KILL -- "-$helper" 2>/dev/null || :
    wait "$helper" 2>/dev/null || :
  fi
  exec 9>&-
  rm -rf -- "$tmp"
  exit "$status"
}
trap cleanup EXIT
trap 'exit 1' HUP INT TERM

# Use the same kernel flock and the same inode as version-3 installations.
# The shell owns the descriptor, so an interrupted process releases its hold.
if [[ $action != --image-pins ]]; then
  lock=$pool/operation.lock
  [[ ! -L $lock && ( ! -e $lock || -f $lock ) ]] || fail "invalid worker pool lock"
  exec 9>>"$lock"
  if command -v flock >/dev/null 2>&1; then
    if [[ $action == start ]]; then flock 9; else flock -n 9 || { [[ $action == maintain ]] && exit 0; exit 75; }; fi
  elif command -v lockf >/dev/null 2>&1; then
    if [[ $action == start ]]; then lockf -s 9; else
      lockf -s -t 0 9 || { code=$?; [[ $code == 75 && $action == maintain ]] && exit 0; exit "$code"; }
    fi
  else
    fail "worker pool operations require flock or lockf"
  fi
fi

# Only the operator process owns the kernel lock. Docker plugins and timer children must not inherit it.
bounded() { within_deadline "$@" 9>&-; }

raw=
if [[ -e $manifest || -L $manifest ]]; then
  [[ -f $manifest ]] || fail "worker pool manifest must be a regular file"
  private "$manifest"
  [[ $(wc -c <"$manifest") -le 65536 ]] || fail "worker pool manifest is too large"
  raw=$(cat "$manifest")
  RYKER_POOL_REPOSITORY="$root" LC_ALL=C awk -f "$root/scripts/worker-pool-selector.awk" "$manifest" >"$tmp/selector" || fail "invalid saved Docker selector"
  { IFS= read -r context; IFS= read -r endpoint; IFS= read -r saved_daemon; } <"$tmp/selector"
else
  context=${DOCKER_CONTEXT:-}
  endpoint=${DOCKER_HOST:-}
  if [[ -z $context && -z $endpoint ]]; then context=$(bounded 15 docker context show); fi
  if [[ -n $context ]]; then endpoint=$(bounded 15 docker context inspect "$context" --format '{{.Endpoints.docker.Host}}'); fi
  saved_daemon=
fi
if [[ -n $context ]]; then
  [[ $(bounded 15 docker context inspect "$context" --format '{{.Endpoints.docker.Host}}') == "$endpoint" ]] || fail "controller Docker context changed"
  engine=(docker --context "$context")
else
  [[ -n $endpoint ]] || fail "missing Docker endpoint"
  engine=(docker --host "$endpoint")
fi
daemon=$(bounded 20 "${engine[@]}" info --format '{{.ID}}') || fail "Docker engine is unavailable"
[[ -n $daemon && ( -z $saved_daemon || $daemon == "$saved_daemon" ) ]] || fail "Docker engine identity changed"
controller=("${engine[@]}" compose --env-file "$install_dir/compose.env" --file "$root/compose.yml")
container=$(bounded 20 "${controller[@]}" ps --all --quiet ryker)
if [[ -n $container ]]; then
  [[ $container =~ ^[0-9a-f]{12,64}$ ]] || fail "ambiguous controller container"
  image=$(bounded 20 "${engine[@]}" inspect --format '{{.Image}}' "$container")
else
  pin=$(compose_env_value RYKER_IMAGE "$install_dir/compose.env")
  [[ $pin =~ ^[a-zA-Z0-9][a-zA-Z0-9_./:@-]*$ ]] || fail "missing controller image"
  image=$(bounded 20 "${engine[@]}" image inspect --format '{{.Id}}' "$pin")
fi
[[ $image =~ ^sha256:[0-9a-f]{64}$ ]] || fail "unknown controller image identity"
worker=("${engine[@]}" compose --env-file "$pool/compose.env" --file "$root/deploy/worker-pool/compose.yml")
volumes=(ryker-worker_state ryker-worker_config ryker-worker_docker ryker-worker_socket)

# A single clean Elixir process handles the whole command, including on a remote
# Docker context. Only the policy source and framed data cross stdin.
mkfifo "$tmp/in" "$tmp/out"
set -m
# shellcheck disable=SC2016 # The release resolves its own executable paths.
"${engine[@]}" run --rm -i --log-driver none --pull=never --network none --read-only --cap-drop ALL \
  --security-opt no-new-privileges --tmpfs /tmp --entrypoint sh "$image" -ec '
    IFS= read -r code
    printf %s "$code" | base64 -d > /tmp/worker-pool.exs
    set -- /opt/ryker/releases/*/elixir
    tool=$1
    PATH="$(echo /opt/ryker/erts-*/bin):$PATH"
    export PATH
    exec "$tool" --boot "${tool%/*}/start_clean" --boot-var RELEASE_LIB /opt/ryker/lib \
      -pa "/opt/ryker/lib/*/ebin" -r /tmp/worker-pool.exs -e "Ryker.WorkerPool.serve()"
  ' 9>&- <"$tmp/in" >"$tmp/out" &
helper=$!
set +m
exec 3>"$tmp/in" 4<"$tmp/out"
write_source() { openssl base64 -A <"$root/scripts/worker-pool.exs" >&3 && printf '\n' >&3; }
bounded 30 write_source || fail "could not start the worker pool decision process"
write_request() {
  local op=$1 field
  shift
  {
    printf '%s' "$op"
    for field in "$@"; do printf '\t'; printf '%s' "$field" | openssl base64 -A; done
    printf '\n'
  } >&3
}
policy() {
  local reply
  bounded 30 write_request "$@" || fail "could not reach the worker pool decision process"
  IFS= read -r -t 30 reply <&4 || fail "worker pool decision process did not answer"
  case $reply in
    ok:*) printf '%s' "${reply#ok:}" | openssl base64 -d -A ;;
    error:*) fail "$(printf '%s' "${reply#error:}" | openssl base64 -d -A)" ;;
    *) fail "invalid worker pool decision response" ;;
  esac
}
# No helper may source the manifest or a response as shell code.
digest=$(
  for f in "$root"/deploy/worker-pool/*; do
    if [[ -f $f ]]; then printf '%s\0' "${f##*/}"; cat "$f"; fi
  done | sha256_hex
)
policy open "$raw" "$root" "$context" "$endpoint" "$daemon" "$digest"

atomic_write() {
  local target=$1 staged
  [[ ! -L $target ]] || fail "refusing a symbolic link for worker pool state"
  staged=$(mktemp "$pool/.writing.XXXXXXXX")
  if ! cat >"$staged"; then rm -f "$staged"; return 1; fi
  sync "$staged" 2>/dev/null || sync
  mv -f "$staged" "$target"
}
save() {
  local serialized
  serialized=$(policy state) || return 1
  [[ $serialized == \{*\} ]] || return 1
  printf '%s\n' "$serialized" | atomic_write "$manifest"
}
change() { policy "$@" || return 1; save; }
command_output() {
  local limit=$1
  shift
  local output
  output=$(bounded "$limit" "$@" 2>/dev/null) || fail "Docker operation failed on the recorded worker engine"
  [[ ${#output} -le 1048576 ]] || fail "operator response exceeded 1 MiB"
  printf '%s\n' "$output"
}
pool_command() { local limit=$1; shift; command_output "$limit" "${worker[@]}" "$@"; }
engine_command() { command_output 30 "${engine[@]}" "$@"; }
release() {
  local expression
  expression=$(pool_release_expression "$@") || fail "invalid worker lifecycle operation"
  command_output 30 "${controller[@]}" exec -T ryker /opt/ryker/bin/ryker eval "$expression"
}
sql() { command_output 30 "${controller[@]}" exec -T database psql -X -v ON_ERROR_STOP=1 -U ryker -d ryker -Atc "$1"; }
worker_status() {
  local row
  row=$(sql "SELECT json_build_object('state', state, 'workspace', workspace_ref,
    'age', EXTRACT(EPOCH FROM now()-last_seen_at), 'capacity', capacity,
    'admission_stopped_at', admission_stopped_at, 'admission_stopped_by', admission_stopped_by,
    'drain_requested_at', drain_requested_at, 'drain_requested_by', drain_requested_by,
    'protocol', protocol_version, 'capabilities', capabilities) FROM coop_workers WHERE id = 'ryker-pool'") || return 1
  policy worker "$row"
}
accounts() { release accounts; }
verify_volumes() {
  local records
  records=$(engine_command volume inspect "$@")
  policy volumes "$records" "$@"
}
create_volumes() {
  local names name owner existing=()
  names=$(engine_command volume ls --quiet); owner=$(policy get owner)
  for name in "${volumes[@]}"; do
    if grep -Fxq "$name" <<<"$names"; then existing+=("$name"); fi
  done
  if ((${#existing[@]})); then verify_volumes "${existing[@]}"; fi
  for name in "${volumes[@]}"; do
    if ! grep -Fxq "$name" <<<"$names"; then
      engine_command volume create --label "io.ryker.worker-pool.owner=$owner" \
        --label com.docker.compose.project=ryker-worker --label "com.docker.compose.volume=${name#ryker-worker_}" "$name" >/dev/null
    fi
  done
}
write_env() {
  [[ $1 =~ ^ryker-coop:[0-9a-f]{8}-[0-9a-f]{8}$ ]] || fail "worker image is not a pinned build"
  printf 'RYKER_POOL_IMAGE=%s\nRYKER_POOL_WORKER_ID=ryker-pool\nRYKER_POOL_WORKSPACE=ryker-compose\n' "$1" | atomic_write "$pool/compose.env"
}
seed_file() {
  case $1 in worker-ca.pem|enrollment-token) ;; *) fail "invalid enrollment file" ;; esac
  # shellcheck disable=SC2016 # Certificate/token bytes go through stdin, never command arguments.
  pool_command 60 run --rm --no-deps -T --entrypoint sh volume-init -ec '
    umask 077; mkdir -p /var/lib/ryker-coop
    tmp=$(mktemp "/var/lib/ryker-coop/.$1.XXXXXX"); trap '"'"'rm -f "$tmp"'"'"' EXIT HUP INT TERM
    cat >"$tmp"; chmod 600 "$tmp"; chown 1000:1000 "$tmp"; mv "$tmp" "/var/lib/ryker-coop/$1"
  ' sh "$1" >/dev/null
}
enroll() {
  local identity decision issued expiry token
  identity=$(pool_command 60 run --rm --no-deps -T --entrypoint ryker-coop-entrypoint ryker-coop enrollment-status)
  case $identity in
    valid)
      pool_command 60 run --rm --no-deps -T --entrypoint sh volume-init -ec 'rm -f /var/lib/ryker-coop/enrollment-token' >/dev/null
      change enrolled; return ;;
    expired) fail "worker must finish its own expired-identity recovery" ;;
    absent) ;;
    *) fail "worker identity is invalid for enrollment recovery" ;;
  esac
  decision=$(policy enroll)
  case $decision in reuse) return ;; active|held) ;; *) fail "unqualified enrollment" ;; esac
  issued=$(release "issue-$decision")
  expiry=${issued%%$'\n'*}; token=${issued#*$'\n'}
  [[ $expiry != "$issued" && -n $token && $token != *[[:space:]]* ]] || fail "invalid enrollment response"
  printf '%s' "$token" | seed_file enrollment-token
  change token-issued "$expiry"
}
wait_qualified() {
  local limit=$((SECONDS + 90)) row answer
  while ((SECONDS < limit)); do
    row=$(worker_status) || return 1
    answer=$(policy eligible "$row" "$1") || return 1
    if [[ $answer == yes ]]; then printf '%s' "$row"; return; fi
    sleep 2
  done
  fail "worker did not report qualified capacity; admission remains unchanged"
}
show_status() {
  local row providers
  row=$(worker_status); providers=$(accounts)
  policy status "$row" "$providers"; printf '\n'
}
install_pool() {
  local phase candidate ca
  phase=$(policy get phase)
  if [[ $phase == qualified || $phase == active ]]; then verify_volumes "${volumes[@]}"; show_status; return; fi
  if [[ -z $raw ]]; then
    [[ $(worker_status) == null ]] || fail "worker ID already has controller custody"
    save
  fi
  create_volumes; verify_volumes "${volumes[@]}"
  candidate=$(worker_image "$root"); engine_command image inspect "$candidate" --format '{{.Id}}' >/dev/null
  write_env "$candidate"; change initial-image "$candidate"
  pool_command 180 up --detach --no-build --wait ryker-coop-docker >/dev/null
  ca=$(command_output 30 "${controller[@]}" exec -T ryker cat /var/lib/ryker/pki/ca.pem)
  [[ $ca == *"BEGIN CERTIFICATE"* ]] || fail "controller did not supply its public worker CA"
  printf '%s\n' "$ca" | seed_file worker-ca.pem
  enroll
  pool_command 600 up --detach --no-build --wait ryker-coop >/dev/null
  pool_command 180 exec -T ryker-coop coop net setup >/dev/null
  wait_qualified held >/dev/null
  change qualified; show_status
}
activate() {
  local providers missing phase hold=any row statement
  providers=$(accounts); missing=$(policy accounts "$providers")
  [[ -z $missing ]] || fail "configure account access in Settings → Models for: $missing"
  phase=$(policy get phase)
  [[ $phase != qualified ]] || hold=held
  row=$(wait_qualified "$hold")
  change activate-intent "$row"
  statement=$(policy activation-release "$row")
  if [[ -n $statement ]]; then release resume-admission operator:worker-pool "$statement" >/dev/null; fi
  change activated
  release stop-retained >/dev/null
  change retained; show_status
}
running_image() {
  worker_container=$(pool_command 30 ps --all --quiet ryker-coop)
  [[ $worker_container =~ ^[0-9a-f]{12,64}$ ]] || fail "pool worker container is unavailable"
  running=$(engine_command inspect --format '{{.Config.Image}}' "$worker_container")
}
resume_upgrade() {
  local present row statement
  present=$(policy drain-present) || return 1
  [[ $present == yes ]] || return 0
  row=$(worker_status) || return 1
  statement=$(policy drain-release "$row") || return 1
  if [[ -n $statement ]]; then
    local actor instant
    IFS=$'\t' read -r actor instant <<<"$statement"
    release resume-upgrade "$actor" "$instant" >/dev/null || return 1
  fi
  change resumed
}
upgrade() {
  local candidate volume row statement drained='' busy cutoff result
  resume_upgrade
  candidate=$(worker_image "$root"); running_image
  if [[ $candidate != "$running" ]]; then
    enroll
    engine_command image inspect "$candidate" --format '{{.Id}}' >/dev/null
    RYKER_POOL_IMAGE="$candidate" pool_command 600 run --rm --no-deps -T --entrypoint sh ryker-coop -s <"$root/deploy/compose/coop/prewarm.sh" >/dev/null
    volume=$(engine_command inspect --format '{{range .Mounts}}{{if eq .Destination "/var/lib/coop"}}{{.Name}}{{end}}{{end}}' "$worker_container")
    [[ $volume == ryker-worker_state ]] || fail "worker state is not its owned named volume"
    change drain-intent
    row=$(worker_status); statement=$(policy drain-request "$row")
    if [[ -n $statement ]]; then drained=$(release drain "$statement"); fi
    change drained "$row" "$drained"
    drain_owned=1
    cutoff=$((SECONDS + 600))
    while :; do
      busy=$(sql "SELECT count(*) FROM coop_worker_commands AS command WHERE command.worker_id='ryker-pool'
        AND command.status IN ('delivered','acknowledged') AND EXISTS (SELECT 1 FROM coop_session_placements AS placement
        WHERE placement.session_id=command.session_id AND placement.generation=command.placement_generation
        AND placement.state NOT IN ('replaced','retired'))")
      [[ $busy =~ ^[0-9]+$ ]] || fail "invalid controller work count"
      if [[ $busy == 0 ]]; then
        result=0
        bounded 30 "${engine[@]}" run --rm --network none --read-only --cap-drop ALL \
          --security-opt no-new-privileges --tmpfs /tmp:rw,noexec,nosuid,size=8m \
          -e HOME=/tmp -e COOP_CONFIG_DIR=/tmp/agents -e TMPDIR=/tmp \
          --mount "type=volume,source=$volume,target=/var/lib/coop,readonly" --entrypoint coop \
          "$candidate" sessions quiescence --state /var/lib/coop/sessions --json >"$tmp/quiescent" 2>/dev/null || result=$?
        if [[ $result == 0 && -s $tmp/quiescent ]] && grep -q '[^[:space:]]' "$tmp/quiescent"; then break; fi
        [[ $result == 3 ]] || fail "native pool work cannot be inspected"
      fi
      ((SECONDS < cutoff)) || fail "pool still has work in flight; existing worker stays running"
      sleep 5
    done
    change replacement "$candidate"
    RYKER_POOL_IMAGE="$candidate" pool_command 300 up --detach --no-build --wait --no-deps ryker-coop >/dev/null
    resume_upgrade; drain_owned=0
  else
    pool_command 30 exec -T ryker-coop coop sessions doctor --socket /var/lib/coop/sessions/control.sock >/dev/null
  fi
  wait_qualified any >/dev/null
  write_env "$candidate"; change pin "$candidate" "$running"; show_status
}

case $action in
  install) install_pool ;;
  --image-pins) policy pins ;;
  *)
    verify_volumes "${volumes[@]}"
    case $action in
      start)
        running_image
        [[ $running == "$(policy get image)" || $running == "$(policy get upgrade_image)" ]] || fail "worker image changed outside the guarded upgrade"
        pool_command 60 start ryker-coop-docker ryker-coop >/dev/null
        echo '{"worker":"ryker-pool","started":true}' ;;
      status) show_status ;;
      maintain)
        enroll
        row=$(worker_status); warning=$(policy maintained "$row"); save
        if [[ -n $warning ]]; then echo "$warning"; fi ;;
      activate) activate ;;
      upgrade) upgrade ;;
    esac ;;
esac
