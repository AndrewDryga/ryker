#!/usr/bin/env bash
# Two cold model downloads once coincided with host failures. Exercise the host
# boundary with a fake Docker engine, the real planner and a measured storage guard.
set -euo pipefail
root=$(cd "$(dirname "$0")/.." && pwd)
work=$(mktemp -d)
trap 'rm -rf -- "$work"' EXIT
export FIXTURE="$work"
mkdir -p "$work/scripts" "$work/deploy/compose/models" "$work/bin"
cp "$root/scripts/"{model-services.sh,compose-lifecycle.sh,model-builds.exs} "$work/scripts/"
touch "$work/compose.yml" "$work/env"
printf 'FROM example@sha256:abc\n' >"$work/deploy/compose/models/test.Dockerfile"
cat >"$work/scripts/storage_maintenance.py" <<'PY'
from pathlib import Path
import os
root = Path(os.environ["FIXTURE"])
with (root / "calls").open("a") as log:
    log.write("guard\n")
raise SystemExit((root / "low").exists())
PY
cat >"$work/bin/docker" <<'SH'
#!/usr/bin/env bash
set -eu
if [[ -n ${CHECK_OVERRIDE:-} && " $* " == *" --file "* ]]; then exit 2; fi
case " $* " in
  *" ps --format "*) echo ryker ;;
  *" ps --all --quiet "*) [[ ! -f $FIXTURE/old ]] || echo old-qwen ;;
  *" inspect --format "*) echo ryker-routing-model:local ;;
  " stop old-qwen "|" rm old-qwen ") echo "$1" >>"$FIXTURE/calls" ;;
  *" config --services "*) echo whisper ;;
  *" config --images "*) echo model:test ;;
  *" config --format json "*) echo '{"services":{"whisper":{"image":"model:test","build":{"context":".","dockerfile":"deploy/compose/models/test.Dockerfile","args":{"MODEL_SHA256":"one"}}}}}' ;;
  *" image inspect "*) cat "$FIXTURE/label" ;;
  *" run --rm "*)
    input=$(mktemp -d)
    trap 'rm -rf -- "$input"' EXIT
    tar -xf - -C "$input"
    if [[ -f $FIXTURE/invalid ]]; then
      printf 'reuse\tryker\t%064d\n' 0
    else
      elixir -r "$input/model-builds.exs" -e 'Ryker.ModelBuilds.print_plan!(hd(System.argv()))' "$input"
    fi
    ;;
  *" build whisper "*)
    echo build >>"$FIXTURE/calls"
    [[ ! -e $FIXTURE/broken ]] || { echo "fixture-sensitive-value" >&2; exit 1; }
    printf '%s\n' "$RYKER_MODEL_BUILD_ID" >"$FIXTURE/label"
    [[ ! -e $FIXTURE/wrong ]] || echo stale >"$FIXTURE/label"
    ;;
  *" up --detach --no-build --no-deps --wait --wait-timeout 180 whisper "*) echo up >>"$FIXTURE/calls" ;;
  *) exit 2 ;;
esac
SH
chmod +x "$work/bin/docker"
export PATH="$work/bin:$PATH"
run() {
  : >"$work/calls"
  "$work/scripts/model-services.sh" "$work/env" "$work/compose.yml"
}
run
[[ $(cat "$work/calls") == $'guard\nbuild\nup' ]]
run
[[ $(cat "$work/calls") == up ]]
# A normal start inherits the same Compose file selection as the controller.
: >"$work/calls"
CHECK_OVERRIDE=1 COMPOSE_FILE="$work/compose.yml" "$work/scripts/model-services.sh" "$work/env"
[[ $(cat "$work/calls") == up ]]
for failure in low broken wrong; do
  : >"$work/label"
  touch "$work/$failure"
  if run >"$work/result" 2>&1; then exit 1; fi
  if grep -q fixture-sensitive-value "$work/result"; then exit 1; fi
  if [[ $failure == low ]]; then
    [[ $(cat "$work/calls") == guard ]]
  else
    [[ $(cat "$work/calls") == $'guard\nbuild' ]]
  fi
  rm "$work/$failure"
done
touch "$work/invalid"
if run; then exit 1; fi
[[ ! -s "$work/calls" ]]
rm "$work/invalid"
touch "$work/old"
run
[[ $(head -2 "$work/calls") == $'stop\nrm' ]]
echo "Model storage, label verification and startup checks passed."
