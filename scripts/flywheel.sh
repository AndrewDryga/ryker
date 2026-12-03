#!/bin/sh
# The installed release owns the ledger. JSON is data on stdin, never Elixir
# source or shell arguments; user evidence cannot become an eval expression.
set -eu
repository=$(CDPATH='' cd -- "$(dirname -- "$0")/.." && pwd)
state_dir=${RYKER_INSTALL_STATE:-$repository/.ryker}
case ${1:--} in
  collect)
    shift
    caller=$(pwd -P)
    cd "$repository"
    code=$repository/.agent/skills/flywheel/scripts/collect.exs
    exec elixir -r "$code" -e 'Ryker.FlywheelEvidence.main(System.argv())' -- "$caller" "$@" ;;
  tasks)
    shift
    cd "$repository"
    umask 077
    directory=$repository/.ryker/flywheel
    mkdir -p "$directory"
    lock=$directory/tasks.lock
    touch "$lock"
    chmod 600 "$lock"
    set -- elixir -r "$repository/.agent/skills/flywheel/scripts/tasks.exs" \
      -e 'Ryker.FlywheelTasks.main(System.argv())' -- "$repository" "$@"
    # Both tools use the same kernel flock and existing inode as older checkouts.
    if command -v flock >/dev/null 2>&1; then exec flock -x "$lock" "$@"; fi
    exec lockf -kws "$lock" "$@" ;;
  -) ;;
  --help|-h)
    echo 'usage: scripts/flywheel.sh [REQUEST.json|-]'
    echo '       scripts/flywheel.sh collect --config FILE --source KEY --window FILE'
    echo '       scripts/flywheel.sh tasks --run RUN_UUID --lease LEASE_UUID'
    echo 'See .agent/skills/flywheel/references/commands.md.'
    exit 0 ;;
  *) exec <"$1" ;;
esac
[ "$#" -le 1 ] || { echo 'one JSON request expected' >&2; exit 2; }
[ -r "$state_dir/compose.env" ] || { echo 'Ryker is not installed here' >&2; exit 1; }
cd "$repository"
exec docker compose --env-file "$state_dir/compose.env" exec -T ryker \
  /opt/ryker/bin/ryker eval 'Ryker.Release.flywheel()'
