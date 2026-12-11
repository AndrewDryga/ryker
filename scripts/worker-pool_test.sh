#!/usr/bin/env bash
# Exercise the actual CLI and streamed Elixir decisions without touching a worker.
set -euo pipefail
umask 077
root=$(cd "$(dirname "$0")/.." && pwd -P)
work=$(mktemp -d)
trap 'rm -rf -- "$work"' EXIT
export POOL_TEST="$work" ERL_FLAGS="+S 2:2"
mkdir -p "$work/bin" "$work/install"
echo 'RYKER_IMAGE=ryker:test' >"$work/install/compose.env"
export PATH="$work/bin:$PATH" DOCKER_CONTEXT=selected
printf '#!/bin/sh\nexit 127\n' >"$work/bin/python3"
chmod +x "$work/bin/python3"
cat >"$work/bin/docker" <<'DOCKER'
#!/usr/bin/env bash
set -euo pipefail
f=$POOL_TEST
id=$(printf 'a%.0s' {1..64})
if [[ $1 == context ]]; then
  case $2 in show) echo selected ;; inspect) [[ $3 == selected ]]; cat "$f/endpoint" ;; *) exit 2 ;; esac
  exit
fi
case $1 in
  --context) [[ $2 == selected ]] ;;
  --host) [[ $2 == "$(cat "$f/endpoint")" ]] ;;
  *) exit 2 ;;
esac
shift 2
case $1 in
  info) echo engine; exit ;;
  inspect)
    case $3 in '{{.Image}}') echo "sha256:$id" ;; '{{.Config.Image}}') cat "$f/running" ;; *Mounts*) echo ryker-worker_state ;; *) exit 2 ;; esac
    exit ;;
  image) echo "$id"; exit ;;
  volume)
    case $2 in
      ls) cat "$f/volumes" ;;
      create) echo "${!#}" >>"$f/volumes"; printf '%s\n' "${4#*=}" >"$f/owner" ;;
      inspect)
        shift 2; owner=$(cat "$f/owner")
        if [[ -e $f/foreign ]]; then owner=foreign; fi
        sep=; printf '['
        for name in "$@"; do
          printf '%s{"Name":"%s","Driver":"local","Options":null,"Labels":{"io.ryker.worker-pool.owner":"%s"}}' "$sep" "$name" "$owner"
          sep=,
        done
        echo ']' ;;
      *) exit 2 ;;
    esac; exit ;;
  run)
    if [[ " $* " == *" --entrypoint coop "* ]]; then
      [[ " $* " == *" --network none "* && " $* " == *"target=/var/lib/coop,readonly "* ]]
      case $(cat "$f/native") in idle) echo '{"idle":true}' ;; busy) exit 3 ;; empty) exit 0 ;; *) exit 2 ;; esac
      exit
    fi
    [[ " $* " == *" --network none "* && " $* " == *" --read-only "* && " $* " == *" --log-driver none "* &&
       " $* " == *" --entrypoint sh sha256:$id "* && " $* " != *" --mount "* ]]
    IFS= read -r code
    printf '%s' "$code" | openssl base64 -d -A >"$f/policy.$$.exs"
    tee "$f/request.$$" | elixir -r "$f/policy.$$.exs" -e 'Ryker.WorkerPool.serve()' | tee "$f/reply.$$"
    exit ;;
  compose)
    shift; [[ $1 == --env-file && $3 == --file ]]; env_file=$2; recipe=$4; shift 4 ;;
  *) exit 2 ;;
esac
if [[ $recipe != *deploy/worker-pool/compose.yml ]]; then
  case "$*" in
    "ps --all --quiet ryker") echo "$id" ;;
    *" SELECT count("*|*"SELECT count("* ) echo 0 ;;
    *"psql "*)
      [[ -e $f/registered ]] || exit 0
      held=null; by=null; drained=null; owner=null
      if [[ -f $f/hold ]]; then held='"2026-11-03T10:00:00"'; by='"operator:worker-pool"'; fi
      if [[ -f $f/drain ]]; then drained='"2026-11-03T10:15:00"'; owner="\"$(cat "$f/drain")\""; fi
      printf '{"state":"eligible","workspace":"ryker-compose","age":1,"protocol":"2","capacity":"{\\"state\\":\\"eligible\\",\\"turn_slots_free\\":1,\\"workspace_slots_free\\":1,\\"session_slots_free\\":1}","capabilities":"[{\\"name\\":\\"controller-tools\\",\\"version\\":\\"1\\"},{\\"name\\":\\"model-proxy\\",\\"version\\":\\"1\\"}]","admission_stopped_at":%s,"admission_stopped_by":%s,"drain_requested_at":%s,"drain_requested_by":%s}\n' "$held" "$by" "$drained" "$owner" ;;
    *"cat /var/lib/ryker/pki/ca.pem"*) echo '-----BEGIN CERTIFICATE-----' ;;
    *"issue_worker_token"*) touch "$f/registered"; if [[ $* == *"stop_admission: true"* ]]; then touch "$f/hold"; fi
      printf '2099-11-01T00:00:00Z\nprivate-enrollment-sentinel' ;;
    *"model_account_statuses"*) echo '{"codex@default":{"state":"configured"}}' ;;
    *"resume_worker_admission"*) [[ -f $f/hold ]]; rm "$f/hold" ;;
    *"resume_worker_upgrade"*) [[ -f $f/drain && $* == *"$(cat "$f/drain")"* ]]; rm "$f/drain" ;;
    *'worker_lifecycle(:stop_admission'*) [[ ! -e $f/retain-fails ]] || exit 2; touch "$f/retained" ;;
    *'worker_lifecycle(:drain'*) [[ ! -e $f/drain ]]; printf '%s\n' "$*" | sed -nE 's/.*(operator:worker-upgrade:pool:[0-9a-f]+).*/\1/p' >"$f/drain"
      echo '{"status":"draining","drain_requested_at":"2026-11-03T10:15:00Z"}' ;;
    *) exit 2 ;;
  esac
else
  case "$*" in
    *" enrollment-status") cat "$f/identity" ;;
    *" rm -f /var/lib/ryker-coop/enrollment-token") rm -f "$f/config/enrollment-token" ;;
    *"volume-init -ec"*)
      script=${9:-}
      [[ $script == *'mktemp '* ]]
      script=${script//\/var\/lib\/ryker-coop/$f\/config}
      script=${script//chown 1000:1000/true}
      sh -ec "$script" sh "${!#}" ;;
    *"ryker-coop -s") cat >/dev/null; echo prewarm >>"$f/events" ;;
    "ps --all --quiet ryker-coop") echo "$id" ;;
    up*" ryker-coop")
      printf '%s\n' "${RYKER_POOL_IMAGE:-$(sed -n 's/^RYKER_POOL_IMAGE=//p' "$env_file")}" >"$f/running"
      echo up >>"$f/events" ;;
    "up --detach --no-build --wait ryker-coop-docker"|"exec -T ryker-coop coop net setup"|*"coop sessions doctor"*|start*) : ;;
    *) exit 2 ;;
  esac
fi
DOCKER
chmod +x "$work/bin/docker"
mkdir "$work/config"
touch "$work/volumes" "$work/events"
echo 'ssh://operator@docker-host' >"$work/endpoint"
echo absent >"$work/identity"
echo idle >"$work/native"
pool() { "$root/scripts/worker-pool.sh" "$1" --state-dir "$work/install"; }
"$root/scripts/worker-pool.sh" status --state-dir "$work/fresh" | grep 'No dedicated' >/dev/null
"$root/scripts/worker-pool.sh" maintain --state-dir "$work/fresh"
"$root/scripts/worker-pool.sh" upgrade --state-dir "$work/fresh"
[[ ! -e $work/fresh ]]
# Old manifests used Python's escaped, indented JSON. Read the intended engine
# before starting the release helper, regardless of nested fields or shell context.
cat >"$work/selector.json" <<'JSON'
{
  "notes": ["context", {"context": "foreign"}], "extra": "line\nbreak",
  "version": 3, "worker": "ryker-pool", "workspace": "ryker-compose",
  "repository": "/work/\u00e9", "context": null, "controller_context": null,
  "controller_endpoint": "unix:\/\/\/tmp\/\ud83d\udc33.sock", "daemon": "recorded"
}
JSON
read_selector() { LC_ALL=C RYKER_POOL_REPOSITORY="/work/é" awk -f "$root/scripts/worker-pool-selector.awk"; }
read_selector <"$work/selector.json" >"$work/actual"
printf '\nunix:///tmp/🐳.sock\nrecorded\n' >"$work/expected"
cmp "$work/actual" "$work/expected"
for value in '"3"' 30; do
  if sed "s/\"version\": 3/\"version\": $value/" "$work/selector.json" | read_selector >/dev/null; then exit 1; fi
done
if sed 's/"daemon": "recorded"/"daemon": "first", "daemon": "second"/' "$work/selector.json" | read_selector >/dev/null; then exit 1; fi
if sed 's/"daemon": "recorded"/"daemon": "two\\nlines"/' "$work/selector.json" | read_selector >/dev/null; then exit 1; fi
pool install >"$work/status"
manifest=$work/install/worker-pool/state.json
grep -q '"phase":"qualified"' "$manifest"
[[ $(cat "$work/config/enrollment-token") == private-enrollment-sentinel && -f $work/hold ]]
[[ $(wc -l <"$work/volumes") -eq 4 ]]
echo valid >"$work/identity"
export DOCKER_CONTEXT=unrelated
pool status >"$work/status"
grep -q '"phase":"qualified"' "$work/status"
touch "$work/foreign"
if pool start >"$work/error" 2>&1; then exit 1; fi
grep -q 'belong to another installation' "$work/error"
rm "$work/foreign"

# The controller committed the release before the retained worker stop failed.
# A retry must perform only the missing stop and retain the new pool's authority.
touch "$work/retain-fails"
if pool activate >"$work/error" 2>&1; then exit 1; fi
[[ ! -e $work/hold && ! -e $work/retained ]]
grep -q '"phase":"active"' "$manifest"
rm "$work/retain-fails"; pool activate >/dev/null
[[ -e $work/retained ]]
pool maintain
[[ ! -e $work/config/enrollment-token ]]
pool start
candidate=$(cat "$work/running")
echo ryker-coop:22222222-bbbbbbbb >"$work/running"
echo expired >"$work/identity"
if pool upgrade >"$work/error" 2>&1; then exit 1; fi
grep -q 'expired-identity recovery' "$work/error"
if grep -q prewarm "$work/events"; then exit 1; fi
echo valid >"$work/identity"
echo invalid >"$work/native"
if pool upgrade >"$work/error" 2>&1; then exit 1; fi
grep -q 'native pool work cannot be inspected' "$work/error"
[[ ! -e $work/drain && $(cat "$work/running") != "$candidate" ]]
echo idle >"$work/native"
pool upgrade >/dev/null
[[ ! -e $work/drain && $(cat "$work/running") == "$candidate" ]]
pool --image-pins >"$work/pins"
grep -Fxq 'ryker-coop:22222222-bbbbbbbb' "$work/pins"
grep -Fxq "$candidate" "$work/pins"
# A controller command owns the secret. The isolated helper never receives or echoes it.
encoded=$(printf '%s' private-enrollment-sentinel | openssl base64 -A)
if grep -F -e private-enrollment-sentinel -e "$encoded" "$work"/request.* "$work"/reply.* "$manifest"; then exit 1; fi
cp "$manifest" "$work/saved"
rm "$manifest"; ln -s "$work/saved" "$manifest"
if pool status >"$work/error" 2>&1; then exit 1; fi
rm "$manifest"; cp "$work/saved" "$manifest"
chmod 644 "$manifest"
if pool status >"$work/error" 2>&1; then exit 1; fi
chmod 600 "$manifest"
echo 'tcp://foreign:2376' >"$work/endpoint"
if pool status >"$work/error" 2>&1; then exit 1; fi
grep -q 'context changed' "$work/error"

# A caller opening the same kernel lock, including a previously installed pool
# command, excludes all writers before any Docker or state mutation.
(
  exec 9>>"$work/install/worker-pool/operation.lock"
  if command -v flock >/dev/null 2>&1; then flock 9; else lockf -s 9; fi
  pool maintain
  code=0; pool activate >"$work/error" 2>&1 || code=$?
  [[ $code == 75 ]]
)
echo "Pool enrollment, activation, locked state, exact drain recovery and image rollback checks passed."
