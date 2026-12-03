#!/bin/bash
set -euo pipefail
root=$(cd "$(dirname "$0")/.." && pwd)
scratch=$(mktemp -d)
trap 'rm -rf "$scratch"' EXIT
mkdir -p "$scratch/bin" "$scratch/state"
printf 'RYKER_VERSION=test\n' >"$scratch/state/compose.env"
cat >"$scratch/bin/docker" <<'FAKE'
#!/bin/sh
printf '%s\n' "$@" >"$FLYWHEEL_TEST_CALLS"
cat >"$FLYWHEEL_TEST_INPUT"
FAKE
chmod +x "$scratch/bin/docker"
export PATH="$scratch/bin:$PATH" RYKER_INSTALL_STATE="$scratch/state"
export FLYWHEEL_TEST_CALLS="$scratch/calls" FLYWHEEL_TEST_INPUT="$scratch/input"
# Literal shell syntax must survive the transport as data.
# shellcheck disable=SC2016
printf '%s' '{"action":"report","text":"$(touch /tmp/never) `echo never`"}' >"$scratch/request"
"$root/scripts/flywheel.sh" "$scratch/request"
cmp "$scratch/request" "$scratch/input"
grep -Fxq 'Ryker.Release.flywheel()' "$scratch/calls"
"$root/scripts/flywheel.sh" - <"$scratch/request"
cmp "$scratch/request" "$scratch/input"
if RYKER_INSTALL_STATE="$scratch/missing" "$root/scripts/flywheel.sh" - <"$scratch/request" 2>/dev/null; then
  echo 'an uninstalled target must fail' >&2
  exit 1
fi
helpers=.agent/skills/flywheel/scripts
elixir "$root/$helpers/tasks_test.exs"
elixir "$root/$helpers/collect_test.exs"

# A contributor can invoke the checkout by absolute path while working in an exports directory.
printf '%s\n' '{"local":{"kind":"jsonl","path":"source.jsonl","coverage_description":"Retained decisions"}}' >"$scratch/sources.json"
printf '%s\n' '{"from":"2026-10-01T00:00Z","until":"2026-10-02T00:00Z","cursor":null}' >"$scratch/window.json"
printf '%s\n' '{"at":"20261001T123000Z","ref":"kept","data":{"value":1}}' >"$scratch/source.jsonl"
(cd "$scratch" && "$root/scripts/flywheel.sh" collect --source local --config sources.json --window window.json) >"$scratch/result"
node -e 'const doc=JSON.parse(require("node:fs").readFileSync(process.argv[1])); if (doc.records[0].ref !== "kept" || !doc.complete) process.exit(1)' "$scratch/result"

# Exercise the real lock, argument transport and ledger diagnostics in a disposable checkout.
mkdir -p "$scratch/checkout/scripts" "$scratch/checkout/$helpers"
cp "$root/scripts/flywheel.sh" "$scratch/checkout/scripts/"
cp "$root/$helpers/tasks.exs" "$scratch/checkout/$helpers/"
cat >"$scratch/bin/docker" <<'LEDGER'
#!/bin/sh
[ -z "${RYKER_FLYWHEEL_REQUEST+x}" ] || exit 90
document=$(cat)
echo 'ignored Compose warning' >&2
case $document in
  *bad-lease*) echo 'flywheel_lease_lost' >&2; exit 1 ;;
  *heartbeat*) echo '{}' ;;
  *report*) echo '{"findings":{"ready":[],"in_progress":[]}}' ;;
  *) exit 1 ;;
esac
LEDGER
"$scratch/checkout/scripts/flywheel.sh" tasks --run local --lease valid >"$scratch/result"
grep -Fxq '[]' "$scratch/result"
if "$scratch/checkout/scripts/flywheel.sh" tasks --run local --lease bad-lease >"$scratch/result" 2>"$scratch/error"; then exit 1; fi
grep -Fq 'Flywheel ledger refused: flywheel_lease_lost' "$scratch/error"
echo 'flywheel transport and task reconciliation passed'
