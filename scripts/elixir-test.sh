#!/bin/bash
set -euo pipefail

root=$(cd "$(dirname "$0")/.." && pwd)

cd "$root"

# The static half of the gate needs no database. No compile-time dependency
# cycle, as Emisar's gate: every file in one recompiles on any change to any of
# them, and until 2026-10-08 one cycle held 124 files. Sobelow's security checks
# run as Emisar's do (.sobelow-conf).
if [[ ${1:-} == "--static" ]]; then
  exec env MIX_ENV=test scripts/elixir-mix.sh "do" \
    format --check-formatted + \
    compile --warnings-as-errors + \
    xref graph --format cycles --label compile --fail-above 0 + \
    credo --strict + \
    sobelow --config
fi

databases=()
private_postgres=

cleanup() {
  status=$?
  trap - EXIT

  # A private server goes whole, so only a shared one needs its databases dropped,
  # by force: a run stopped part-way leaves its VMs' connections open for a
  # moment, and a plain drop then refused and left five databases behind
  # (2026-10-14).
  if [[ -z $private_postgres ]]; then
    for database in ${databases[@]+"${databases[@]}"}; do
      PGDATABASE=$database env MIX_ENV=test scripts/elixir-mix.sh ecto.drop --quiet --force-drop >/dev/null 2>&1 &
    done
    wait
  fi

  if [[ -n $private_postgres ]]; then
    pg_ctl stop --pgdata="$private_postgres/data" --mode=immediate >/dev/null 2>&1 || true
    rm -rf "$private_postgres"
  fi

  exit "$status"
}

trap cleanup EXIT

# A fleet job without declared test services has no Docker, so the run can use
# the image's server binaries with compose.test.yml's settings and remove it at exit.
start_private_postgres() {
  private_postgres=$(mktemp -d "${TMPDIR:-/tmp}/ryker-test-postgres.XXXXXX")
  # C.UTF-8 is built into glibc and needs no locales package, which a box may
  # lack (2026-10-04 review); the alpine server in compose.test.yml, on musl, sorts like C.
  initdb --pgdata="$private_postgres/data" --username=postgres --auth=trust \
    --encoding=UTF8 --locale=C.UTF-8 >/dev/null

  # A random port, retried, so concurrent runs in one box each get their own.
  for _ in 1 2 3 4 5; do
    PGPORT=$((20000 + RANDOM % 40000))
    if pg_ctl start --wait --pgdata="$private_postgres/data" --log="$private_postgres/log" \
      --options="-c listen_addresses=127.0.0.1 -c port=$PGPORT \
        -c unix_socket_directories=$private_postgres -c max_connections=500 \
        -c shared_buffers=256MB -c fsync=off -c synchronous_commit=off \
        -c full_page_writes=off -c dynamic_shared_memory_type=mmap" >/dev/null; then
      export PGHOST=127.0.0.1 PGPORT
      return
    fi
  done

  cat "$private_postgres/log" >&2
  exit 1
}

# shellcheck source=scripts/test-database.sh
. "$root/scripts/test-database.sh"

if ! use_test_database_server; then
  if command -v pg_ctl >/dev/null 2>&1; then
    start_private_postgres
    export PGPASSWORD=postgres
    export PGUSER=postgres
  else
    echo "no docker, no PGHOST and no pg_ctl: nothing can serve a test PostgreSQL" >&2
    exit 1
  fi
fi

# A test that commits for real (Ryker.ConcurrencyCase, an unboxed run, a
# `sandbox: false` tag) leaves its rows behind when its run is killed or fails
# before its cleanup. In the shared ryker_test every later run's claim tests
# then claimed that work instead of their own: one episode left on 2026-11-19
# failed 219 of 404 tests there the next day, the pre-commit hook's included.
# So a run that may reach one gets a database of its own, as the gate's runs
# do. A run of named files that commit nothing keeps the shared database,
# which is already migrated.
commits_for_real() {
  local argument path named=0
  local pattern='use Ryker\.ConcurrencyCase|unboxed_run|sandbox: false'

  for argument in "$@"; do
    # A test file may carry a line number: test/ryker/x_test.exs:120.
    path=${argument%%:*}
    if [[ -d $path ]]; then
      named=1
      grep -r -q -E --include='*_test.exs' "$pattern" "$path" && return 0
    elif [[ -f $path || $path == *.exs ]]; then
      named=1
      [[ -f $path ]] && grep -q -E "$pattern" "$path" && return 0
    fi
  done

  # No file named: the whole suite, or the part of it --stale picks.
  ((named == 0))
}

if [[ ${RYKER_TEST_ISOLATED:-0} == 1 ]] || commits_for_real "$@"; then
  export PGDATABASE="ryker_test_$$_${RANDOM}"
  isolate=1
else
  # The compose project name changed with the 2026-09-13 rename, so a fresh
  # container may be serving; ecto.create makes the shared database when it is
  # absent and is a no-op when it already exists.
  export PGDATABASE=${PGDATABASE:-ryker_test}
  isolate=0
fi

# The full suite spends most of its time in `async: false` modules, which one VM
# runs one at a time: 283 of 336 seconds on 2026-10-02. So the async files run
# together in one VM, as before, and the serial files are dealt across more VMs
# that run beside it, each with a database of its own. Mix's own --partitions
# put async files in every VM: four of them ran ~96 async tests at once and
# turned a loaded host's local test servers into timeouts. One serial VM per
# two cores: a serial VM keeps about one core busy, and on this Mac's twelve
# six of them took the gate from 4 min 27 s with four to 3 min 45 s
# (2026-10-14, quiet host). CI names its own count. RYKER_TEST_PARTITION=N runs
# partition N alone (0 is the async files), which is how CI gives each
# partition a runner of its own.
#
# The serial files are dealt by the time test/serial-times.txt measured for
# each, longest first, each to the partition with the least so far, so the
# partitions end together; a file it has no time for counts as the median.
# Dealt in path order, four partitions ended 103 s apart (2026-10-14). Every
# CI job deals from the same file, so each runs exactly its own share.
# RYKER_TEST_TIMES_OUT=FILE writes this run's serial times there
# (make serial-times).
test_partitions() {
  local count=${RYKER_TEST_PARTITIONS:-$(($(getconf _NPROCESSORS_ONLN) / 2))}
  local logs partition file status=0 red="" noisy="" median
  local times=test/serial-times.txt
  # Emisar's rule: test output stays boring. Logs are captured per test, and a
  # failing test prints what it captured, so a passing VM that printed a log
  # line let one escape every test: a defect, or a process still running
  # after its test ended.
  local noise='^[[:space:]]*[0-9]{2}:[0-9]{2}:[0-9]{2}[.][0-9]{3} [[](warning|error)[]]'
  local pids=()
  [[ $count == 0 && -z ${RYKER_TEST_PARTITIONS:-} ]] && count=1
  if [[ ! $count =~ ^[1-9][0-9]*$ ]] ||
     [[ -n ${RYKER_TEST_PARTITION:-} && ! $RYKER_TEST_PARTITION =~ ^(0|[1-9][0-9]*)$ ]] ||
     (( ${RYKER_TEST_PARTITION:-0} > count )); then
    echo "Invalid test partition ${RYKER_TEST_PARTITION:-all} of $count" >&2
    return 1
  fi
  local started=0
  logs=$(mktemp -d "${TMPDIR:-/tmp}/ryker-test-partitions.XXXXXX")

  selected() {
    [[ -s $logs/$1.files ]] && [[ -z ${RYKER_TEST_PARTITION:-} || $1 == "$RYKER_TEST_PARTITION" ]]
  }

  : >"$logs/serial"
  while IFS= read -r file; do
    if grep -q -E '^[[:space:]]*use [A-Za-z.]+,.*async: true' "$file"; then
      echo "$file" >>"$logs/0.files"
    else
      echo "$file" >>"$logs/serial"
    fi
  done < <(find test -name '*_test.exs' | LC_ALL=C sort)

  if [[ -s $times ]]; then
    median=$(awk '{ print $1 }' "$times" | sort -n | awk '{ t[NR] = $1 } END { print t[int((NR + 1) / 2)] }')
    awk -v median="$median" 'NR == FNR { t[$2] = $1; next } { print (($0 in t) ? t[$0] : median), $0 }' \
      "$times" "$logs/serial" | LC_ALL=C sort -k1,1nr -k2,2
  else
    # Without times every file weighs the same, which deals them in path order.
    awk '{ print 1, $0 }' "$logs/serial"
  fi | awk -v count="$count" -v logs="$logs" '{
    best = 1
    for (p = 2; p <= count; p++) if (load[p] < load[best]) best = p
    load[best] += $1
    print $2 >> (logs "/" best ".files")
  }'

  for ((partition = 0; partition <= count; partition++)); do
    selected "$partition" || continue

    if [[ $isolate == 1 ]]; then
      databases+=("${PGDATABASE}_p$partition")
    fi

    if [[ -n ${RYKER_TEST_TIMES_OUT:-} && $partition != 0 ]]; then
      export RYKER_TEST_TIMES=$logs/$partition.times
    else
      unset RYKER_TEST_TIMES
    fi

    PGDATABASE="${PGDATABASE}_p$partition" \
      test_files "$logs/$partition.files" "$@" >"$logs/$partition.log" 2>&1 &
    pids[partition]=$!
    started=$((started + 1))
  done

  if ((started == 0)); then
    echo "No test files selected for partition ${RYKER_TEST_PARTITION:-all} of $count" >&2
    rm -rf "$logs"
    return 1
  fi

  for ((partition = 0; partition <= count; partition++)); do
    selected "$partition" || continue

    if wait "${pids[partition]}"; then
      if grep -E -q "$noise" "$logs/$partition.log"; then
        ((status != 0)) || status=1
        red="$red $partition"
        noisy="$noisy $partition"
      fi
    else
      status=$?
      red="$red $partition"
    fi

    if ((partition == 0)); then
      echo "== async files"
    else
      echo "== serial files, partition $partition of $count"
    fi

    cat "$logs/$partition.log"

    if [[ " $noisy " == *" $partition "* ]]; then
      echo "== partition $partition passed, but these lines escaped every test's log capture:"
      grep -E "$noise" "$logs/$partition.log"
    fi
  done

  echo "== red partitions:${red:- none}"
  # A failed test still took the time it took; only a serial VM that never
  # finished leaves the times incomplete.
  if [[ -n ${RYKER_TEST_TIMES_OUT:-} ]]; then
    local recorded=0 expected=0
    for ((partition = 1; partition <= count; partition++)); do
      selected "$partition" || continue
      expected=$((expected + 1))
      [[ ! -s $logs/$partition.times ]] || recorded=$((recorded + 1))
    done
    if ((recorded > 0 && recorded == expected)); then
      cat "$logs"/*.times | LC_ALL=C sort -k2,2 >"$RYKER_TEST_TIMES_OUT"
      echo "== serial file times in $RYKER_TEST_TIMES_OUT"
    else
      echo "== $recorded of $expected serial partitions recorded times, so none were written"
    fi
  fi
  rm -rf "$logs"
  return "$status"
}

# Creates and migrates PGDATABASE, then tests the files listed in $1.
test_files() {
  local list=$1 file
  local files=()
  shift

  while IFS= read -r file; do
    files+=("$file")
  done <"$list"

  env MIX_ENV=test scripts/elixir-mix.sh "do" ecto.create --quiet + ecto.migrate --quiet + \
    test "$@" "${files[@]}"
}

if [[ ${1:-} == "--partitions" ]]; then
  shift
  # A test file that compiles with a warning fails the gate, as lib does in --static.
  test_partitions --warnings-as-errors "$@"
else
  if [[ $isolate == 1 ]]; then
    databases+=("$PGDATABASE")
  fi

  env MIX_ENV=test scripts/elixir-mix.sh "do" ecto.create --quiet + ecto.migrate --quiet + test "$@"
fi
