.DEFAULT_GOAL := dev-check

.PHONY: flywheel-check quick retention-simulation product-e2e live-acceptance live-acceptance-wrapper-check eval-world-smoke eval-world eval-routing-replay eval-improvement-replay eval-replay eval-trend customer-check elixir-test elixir-static elixir-partitions slow-tests serial-times static-check coverage elixir-release elixir-release-check release-dist control-plane-js-check shellcheck script-checks watchdog-check worker-pool-check model-services-check deploy-check backup-schedule-check runtime-releases-check gate-check quick-check-check elixir-test-check agent-guard-check land-check memory-lint-check doctor-check auto-upgrade-check eval-trend-check deps-audit test-db-ready dev-check check release-check clean

LIVE_CHANNEL ?=
DEV_CHECK_JOBS ?= 4
EVAL_HISTORY ?= $(HOME)/.local/state/ryker/eval-history
# How many world-eval shards run at once; each is its own VM, campaign database
# and listener-port pair. Override with RYKER_WORLD_EVAL_SHARDS=8 on the
# make command line or in the environment.
RYKER_WORLD_EVAL_SHARDS ?= 4
export RYKER_WORLD_EVAL_SHARDS

# sha256sum on Linux, shasum on macOS; both print "<digest>  <file>".
sha256 = $$(command -v sha256sum >/dev/null 2>&1 && echo sha256sum || echo 'shasum -a 256')
# The release that elixir-release just built: the version Mix stamped into
# start_erl.data, its archive, and the archive's digest. Defined once for
# every target that qualifies or packages that archive.
built_release = version=$$(awk '{print $$2}' _build/prod/rel/ryker/releases/start_erl.data) && \
	archive="_build/prod/ryker-$$version.tar.gz" && \
	digest=$$($(sha256) "$$archive" | awk '{print $$1}')

$(EVAL_HISTORY):
	@mkdir -p "$@"

elixir-test:
	scripts/elixir-test.sh $(ELIXIR_TEST)

# Seconds, on the files changed since HEAD; the pre-commit hook runs it on the
# files a commit takes. scripts/quick-check.sh says what it covers.
quick:
	scripts/quick-check.sh

# Thirty accelerated days of workspace cleanup through real custody; minutes, not
# hours, and deliberately outside the fast gate. Evidence lands in artifacts/.
retention-simulation:
	RYKER_TEST_ISOLATED=1 scripts/elixir-test.sh --include simulation \
		test/ryker/retention/thirty_day_simulation_test.exs

# Format, compile warnings, compile-time cycles, Credo and Sobelow: no
# database, about half a minute.
# The browser connection tests exercise the locked Phoenix client itself.
# Prepare its dependency before static checks fan out; otherwise a cold CI
# cache races the JavaScript test against the Elixir dependency fetch.
.PHONY: elixir-deps-ready
elixir-deps-ready:
	MIX_ENV=test scripts/elixir-mix.sh deps >/dev/null

elixir-static: elixir-deps-ready
	scripts/elixir-test.sh --static

# The suite but its `slow` capacity tests, each partition in a fresh database.
elixir-partitions:
	RYKER_TEST_ISOLATED=1 scripts/elixir-test.sh --partitions --exclude slow

# The `slow` capacity tests, which only the full gate runs, in a VM of their
# own: run inside the partitions they made one of CI's shards twice as long as
# the others, beyond the times the partitions are dealt by (2026-10-14).
slow-tests:
	RYKER_TEST_ISOLATED=1 scripts/elixir-test.sh --warnings-as-errors --only slow

# Measures each serial test file, so the partitions are dealt to end together.
# Run it and commit test/serial-times.txt when dev-check's serial partitions
# finish far apart.
serial-times:
	RYKER_TEST_TIMES_OUT=$(CURDIR)/test/serial-times.txt $(MAKE) --no-print-directory elixir-partitions

# Coverage instrumentation slows the suite and gates nothing; run it on demand.
coverage:
	RYKER_TEST_ISOLATED=1 scripts/elixir-test.sh --cover

# Incremental: only changed modules recompile. The version lives in the .app
# file, and Mix only rewrites that when mix.exs or the ebin directory changed,
# so compile.app is forced to stamp the exact commit — in its own invocation,
# because inside one `mix do` chain a task that already ran is skipped and the
# release then carried the previous commit's version. Previous release trees
# and archives are dropped first; a hundred of them once grew to two gigabytes.
# Warnings fail it, as they fail the image build, so a warning only the
# production compile raises fails CI, not the deploy (2026-10-04 review).
elixir-release:
	@version=$$(scripts/elixir-release-version.sh); \
		rm -rf _build/prod/rel _build/prod/ryker-*.tar.gz; \
		export RYKER_ELIXIR_VERSION="$$version" MIX_ENV=prod; \
		scripts/elixir-mix.sh compile --warnings-as-errors && \
		scripts/elixir-mix.sh compile.app --force && \
		scripts/elixir-mix.sh release ryker --overwrite

elixir-release-check: elixir-release
	@$(built_release) && scripts/check-elixir-release.sh "$$archive" "$$version" "$$digest"

# The directory CI publishes: the archive under its public name and the
# checksum manifest the release workflow signs.
release-dist: elixir-release-check
	@$(built_release) && rm -rf dist && install -d -m 0755 dist && \
		install -m 0644 "$$archive" "dist/ryker_$${version}_elixir_linux_amd64.tar.gz" && \
		(cd dist && $(sha256) ryker_*_elixir_linux_amd64.tar.gz > checksums.txt) && \
		echo "release directory: dist/ryker_$${version}_elixir_linux_amd64.tar.gz"

product-e2e:
	scripts/elixir-test.sh \
		test/ryker/acceptance/live_test.exs \
		test/ryker/control_plane/conversation_lab_end_to_end_test.exs \
		test/ryker/control_plane/router_test.exs \
		test/ryker/slack/end_to_end_test.exs \
		test/ryker/slack/question_end_to_end_test.exs \
		test/ryker/slack/artifact_end_to_end_test.exs \
		test/ryker/slack/task_end_to_end_test.exs \
		test/ryker/slack/incident_rooms_test.exs \
		test/ryker/github/end_to_end_test.exs \
		test/ryker/webhooks/end_to_end_test.exs \
		test/ryker/emisar/end_to_end_test.exs \
		test/ryker/schedules/schedules_test.exs \
		test/ryker/behaviors/automations_test.exs \
		test/ryker/memories/memories_test.exs \
		test/ryker/behaviors/behaviors_test.exs \
		test/ryker/coop_fleet/failover_end_to_end_test.exs

# Runs inside the deployed ryker container against the installation's own
# durable settings; see docs/testing.md "Live acceptance".
live-acceptance:
	@test -n "$(LIVE_CHANNEL)" || { echo "LIVE_CHANNEL must be the joined Slack test channel ID"; exit 2; }
	scripts/elixir-live-acceptance.sh "$(LIVE_CHANNEL)"

live-acceptance-wrapper-check:
	scripts/elixir-live-acceptance_test.sh

# Both world targets run through the sharded wrapper: RYKER_WORLD_EVAL_SHARDS
# VMs observe slices of one plan at once, and one merged report lands under
# $(EVAL_HISTORY) with the per-shard logs and partial results beside it in
# <report>.shards/. eval-world is the model release gate.
eval-world-smoke: | $(EVAL_HISTORY)
	scripts/elixir-world-eval.sh \
		"$(EVAL_HISTORY)/world-smoke-$$(date -u +%Y%m%dT%H%M%SZ).json" \
		--tag smoke --repeat 1 \
		--min-overall-pass-rate 1 --min-case-pass-rate 1

eval-world: | $(EVAL_HISTORY)
	scripts/elixir-world-eval.sh \
		"$(EVAL_HISTORY)/world-$$(date -u +%Y%m%dT%H%M%SZ).json" \
		--repeat 3 --paired-baseline \
		--min-overall-pass-rate 0.9 --min-case-pass-rate 0.6666666666666666 \
		--max-paired-regression 0.1

# Asks the routing decisions in a routing examples export again with today's
# prompt and contract (docs/testing.md, Routing replay). Needs the eval worker
# and RYKER_EVAL_ROUTING_TARGET; EXAMPLES is the export's absolute path.
eval-routing-replay: | $(EVAL_HISTORY)
	MIX_ENV=test scripts/elixir-mix.sh ryker.eval routing-replay \
		--examples "$(EXAMPLES)" \
		--results "$(EVAL_HISTORY)/routing-replay-$$(date -u +%Y%m%dT%H%M%SZ).json"

eval-improvement-replay: | $(EVAL_HISTORY)
	MIX_ENV=test scripts/elixir-mix.sh ryker.eval improvement-replay \
		--runs "$(RUNS)" \
		--results "$(EVAL_HISTORY)/improvement-replay-$$(date -u +%Y%m%dT%H%M%SZ).json"

# The deterministic side of the checked-in scenario bundles and the recorded
# repository-knowledge answers, in a database of its own: `make check` runs it
# beside the full suite, and sharing ryker_test once made four world cases
# reject their supposedly disposable database.
eval-replay:
	RYKER_TEST_ISOLATED=1 scripts/elixir-test.sh \
		test/ryker/episodes/replay_test.exs \
		test/ryker/evals/knowledge_judge_test.exs \
		test/ryker/evals/world_case_test.exs \
		test/ryker/evals/world_concurrency_test.exs \
		test/ryker/evals/world_coverage_test.exs \
		test/ryker/evals/world_runner_test.exs

# eval-replay runs the world runner's journeys, so product-e2e leaves them out.
customer-check: product-e2e eval-replay

eval-trend:
	MIX_ENV=test scripts/elixir-mix.sh ryker.eval trend "$(EVAL_HISTORY)"

control-plane-js-check: elixir-deps-ready
	node --test test/js/*_test.mjs

# Every present shell file, including uncommitted additions; deleted scripts
# must not prevent review of an uncommitted candidate. Git hooks are included.
shellcheck:
	shellcheck $(wildcard $(shell git ls-files --cached --others --exclude-standard '*.sh' '.githooks/*'))

# The script self-tests: each breaks its subject on purpose, against a fake
# control plane and a fake Docker, and watches it complain.
watchdog-check:
	scripts/watchdog_test.sh

worker-pool-check:
	elixir scripts/worker-pool_test.exs
	scripts/worker-pool_test.sh

model-services-check:
	elixir scripts/model-builds_test.exs
	sh scripts/download-whisper-model_test.sh
	scripts/model-services_test.sh

deploy-check:
	scripts/deploy_test.sh

backup-schedule-check:
	scripts/scheduled-backup_test.sh

runtime-releases-check:
	scripts/runtime-releases_test.sh

.PHONY: worker-vm-check
worker-vm-check:
	python3 -B deploy/worker-vm/test-launch.py

gate-check:
	scripts/gate_test.sh

quick-check-check:
	scripts/quick-check_test.sh

elixir-test-check:
	scripts/elixir-test_test.sh

agent-guard-check:
	scripts/agent-guard_test.sh

land-check:
	scripts/land_test.sh

memory-lint-check:
	scripts/memory-lint_test.sh

doctor-check:
	scripts/doctor_test.sh

auto-upgrade-check:
	scripts/auto-upgrade_test.sh

eval-trend-check:
	scripts/test-eval-trend.sh

# Every script self-test; the full gate and CI's static job run them.
flywheel-check:
	scripts/flywheel_test.sh

script-checks: worker-vm-check flywheel-check watchdog-check worker-pool-check model-services-check live-acceptance-wrapper-check deploy-check backup-schedule-check runtime-releases-check quick-check-check elixir-test-check agent-guard-check land-check memory-lint-check doctor-check auto-upgrade-check eval-trend-check

# Hex checks the lock against its registry for advisories and retirements.
deps-audit:
	scripts/elixir-mix.sh hex.audit

# A fresh Compose project cannot safely be created by two `up` processes at
# once. The full gate fans out two Elixir targets, so establish their shared
# PostgreSQL service before that fan-out; each target still gets its own DB.
# A Coop box has no Docker; Coop started the same service as its sidecar.
test-db-ready:
	if command -v docker >/dev/null 2>&1; then \
		docker compose --project-name ryker-kernel-pg19 --file compose.test.yml up --detach --wait episode-db >/dev/null; \
	fi

# The checks that need no test database, side by side; dev-check runs them
# before the suite, so a format slip fails in half a minute, not six. The
# gate's own self-test is among them: the gate passing a failure it misread
# is the one defect no later gate would catch.
.PHONY: chart-check
# Gate snapshots give the same installer a fresh mtime. Share its binary
# by platform and installer contents, including the pinned checksums.
chart_root := _build/charts
ifdef MIX_BUILD_ROOT
chart_root := $(MIX_BUILD_ROOT)/charts/$(shell git hash-object scripts/install-chart-renderer.sh)
endif
chart_renderer := $(chart_root)/$(shell uname -s)-$(shell uname -m)/vl-convert
chart-check: $(chart_renderer) | elixir-deps-ready
	RYKER_CHART_RENDERER="$(abspath $(chart_renderer))" MIX_ENV=test scripts/elixir-mix.sh test --no-start test/charts/native_chart_test.exs

$(chart_renderer): $(if $(MIX_BUILD_ROOT),,scripts/install-chart-renderer.sh)
	scripts/install-chart-renderer.sh "$@" --host

static-check:
	+$(MAKE) --no-print-directory -j$(DEV_CHECK_JOBS) elixir-static control-plane-js-check shellcheck chart-check gate-check

# The commit and deploy gate: everything deterministic that the suite itself
# proves, minus the `slow` capacity tests, and nothing that is already inside
# it. The full gate runs the suite complete, the host replay again in its own
# database, the script self-tests, and the simulation. scripts/gate.sh runs
# dev-check on a snapshot of the checkout.
dev-check: static-check
	+$(MAKE) --no-print-directory elixir-partitions

# CI runs the same parts as jobs of their own (.github/workflows/ci.yml).
check: test-db-ready
	+$(MAKE) --no-print-directory -j$(DEV_CHECK_JOBS) static-check script-checks deps-audit
	+$(MAKE) --no-print-directory -j$(DEV_CHECK_JOBS) elixir-partitions slow-tests eval-replay
	+$(MAKE) --no-print-directory retention-simulation

release-check: check elixir-release-check

clean:
	rm -rf dist _build cover
