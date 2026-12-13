#!/bin/bash
# Proves scripts/agent-guard.sh refuses the commands that cost this repository an outage, a
# sign-in or another session's work, and lets the everyday ones through.
#
# Each refused command is one that happened: a pattern kill that took production down, a stash
# popped into the wrong worktree (2026-09-11), a sign-in deleted by `coop login`, and a replay on
# the tenant install recorded as its operator. Each was in a memory note an agent had to read
# first; the hook does not depend on that.
set -uo pipefail

root=$(cd "$(dirname "$0")/.." && pwd)
failures=0

# The test writes each hook event with the same node the guard prefers.
event() {
  PATH="/opt/homebrew/bin:/usr/local/bin:$PATH" node -e \
    'process.stdout.write(JSON.stringify({tool_name:"Bash", tool_input:{command:process.argv[1]}}))' -- "$1"
}

decide() {
  local status=0
  event "$1" | "$root/scripts/agent-guard.sh" >/dev/null 2>&1 || status=$?
  if [[ $status == 2 ]]; then echo refused; else echo allowed; fi
}

expect() {
  local verdict="$1" command="$2" actual
  actual=$(decide "$command")
  if [[ $actual == "$verdict" ]]; then
    printf 'ok   %s: %s\n' "$verdict" "$command"
  else
    printf 'FAIL %s, wanted %s: %s\n' "$actual" "$verdict" "$command"
    failures=$((failures + 1))
  fi
}

expect refused 'git stash'
expect refused 'git stash pop'
expect refused 'cd /tmp/x && git -C /repo stash push -- lib/a.ex'
expect refused 'FOO=1 git stash apply'
expect refused 'pkill -f beam.smp'
expect refused 'sleep 1; killall beam.smp'
expect refused 'sudo pkill -9 -f "mix test"'
expect refused 'docker exec -u coop ryker-ryker-coop-1 coop login codex'
expect refused 'coop login'
expect refused 'if true; then git stash; fi'
expect refused 'for pid in 1 2; do pkill -P 7; done'
# shellcheck disable=SC2088 # the command's own text, never expanded here
expect refused "~/.cache/ryker-blitz-ssh/ssh.sh 'cd ~/Projects/ryker-blitz && scripts/compose.sh replay abc'"
expect refused 'ssh mac-server scripts/compose.sh replay abc'

expect allowed 'git stash list'
expect allowed 'git stash show -p stash@{0}'
expect allowed 'git status --short && git log --oneline -3'
expect allowed 'kill 12345 12346'
expect allowed 'pgrep -fl beam.smp'
expect allowed 'grep -n "git stash" docs/testing.md'
expect allowed "python3 - <<'EOF'
text = 'refuses \`git stash\`, \`pkill\` and \`coop login\`'
EOF"
expect allowed 'docker exec -u coop ryker-ryker-coop-1 coop credentials codex'
expect allowed 'scripts/compose.sh replay-show abc'
expect allowed 'scripts/compose.sh replay abc'
expect allowed 'make quick'

# An unreadable tool event must be reported, just as a refused command is.
for event in 'malformed' '{"tool_input":{"command":17}}'; do
  rc=0
  printf '%s' "$event" | "$root/scripts/agent-guard.sh" >/dev/null 2>&1 || rc=$?
  if [[ $rc != 2 ]]; then echo 'FAIL unreadable hook event was accepted'; failures=$((failures + 1)); fi
done

# On 2026-12-13 an asdf node shim came first on PATH and refused in this checkout, whose
# .tool-versions names no Node. The guard could not read any command, so every Bash call of
# every agent session here was refused until the hook was edited by hand.
shim=$(mktemp -d)
trap 'rm -rf "$shim"' EXIT
printf '#!/bin/sh\necho "No version is set for command node" >&2\nexit 126\n' >"$shim/node"
chmod +x "$shim/node"
for check in 'allowed:ls' 'refused:git stash'; do
  rc=0
  event "${check#*:}" | PATH="$shim:$PATH" "$root/scripts/agent-guard.sh" >/dev/null 2>&1 || rc=$?
  actual=allowed
  [[ $rc == 2 ]] && actual=refused
  if [[ $actual == "${check%%:*}" ]]; then
    printf 'ok   %s behind a refusing node shim: %s\n' "$actual" "${check#*:}"
  else
    printf 'FAIL %s behind a refusing node shim, wanted %s: %s\n' "$actual" "${check%%:*}" "${check#*:}"
    failures=$((failures + 1))
  fi
done

if ((failures > 0)); then
  echo "agent-guard_test: $failures failure(s)"
  exit 1
fi
echo "agent-guard_test: all checks passed"
