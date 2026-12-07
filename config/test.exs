import Config

world_eval? = System.get_env("RYKER_WORLD_EVAL") == "1"

repo_pool = if world_eval?, do: DBConnection.ConnectionPool, else: Ecto.Adapters.SQL.Sandbox

# The pool serves test processes, not CPUs. Deriving it from the scheduler
# count meant `ERL_FLAGS='+S 2:2'` — the usual advice for a contended host —
# silently shrank it to four, so any test checking out four or more unboxed
# connections failed for a reason that had nothing to do with the code.
#
# A world-eval VM is one shard running one observation at a time and is
# model-bound: sampled twenty times mid-matrix it had zero busy connections.
# It gets the production pool of ten: its campaign databases share
# compose.test.yml's server (500 connections) with every test VM running
# beside it (scripts/test-database.sh).
repo_pool_size = if world_eval?, do: 10, else: 24

# No query is logged: the test Logger level applies only once the application
# starts, so an applied migration that reads rows printed its query into
# every run on a fresh database.
config :ryker, Ryker.Repo,
  database: System.get_env("PGDATABASE", "ryker_test"),
  hostname: System.get_env("PGHOST", "127.0.0.1"),
  log: false,
  pool: repo_pool,
  pool_size: repo_pool_size,
  port: String.to_integer(System.get_env("PGPORT", "5432")),
  queue_interval: 10_000,
  queue_target: 5_000,
  username: System.get_env("PGUSER", "postgres")

# Postgrex can read the disposable server's public password directly. Keeping
# "postgres" among the application's secrets made a real Terraform fixture
# about va1-postgres impossible to cite. Private test-server credentials still
# exercise the same redaction rule as an installation's database password.
case System.get_env("PGPASSWORD") do
  nil -> System.put_env("PGPASSWORD", "postgres")
  "postgres" -> :ok
  password -> config :ryker, Ryker.Repo, password: password
end

config :logger, level: :warning

config :ryker, :credential_key, :binary.copy(<<73>>, 32)

# The HTTP pool lets go of a connection idle this long instead of reusing it
# (`Ryker.Delivery.HTTPClient.pool_options/0`); short, so a test waits little.
config :ryker, :http_idle_connection_ms, 200

# A console page read slower than this is logged as slow (Ryker.ControlPlane.PageCost).
# Under a loaded gate host test pages took a second, and the warning, logged by a LiveView
# that outlived its test, failed the gate's rule that a passing run prints nothing
# (2026-10-14). A page that runs too many queries is still logged at any speed.
config :ryker, :page_slow_ms, 60_000

# Voice messages are transcribed by a deterministic stand-in: no test runs a
# speech model.
config :ryker, :transcriber, Ryker.TestTranscriber

# Emisar is answered by its recorded double: no test reaches Emisar. A
# catalog read gives up sooner than in production, so the test of an Emisar
# that does not answer in time takes a moment rather than four seconds. At
# 300 ms an ordinary read of the double ran out on a loaded machine and
# failed the gate (2026-10-04); hanging.example holds far longer than this.
config :ryker, :emisar_requester, Ryker.TestSupport.EmisarMCP

# What the knowledge lane and setup read from GitHub answers from replies each
# test records: no test reaches GitHub.
config :ryker, :github_files_requester, Ryker.TestSupport.RecordedGitHub

# A working copy's tools, services and check are read from the repository's
# .agent/project.yaml (Ryker.CoopFleet.JobSetup); tests read none unless they
# name a reader.
config :ryker, :job_setup_reader, Ryker.TestSupport.NoProjectFile

# Plugs initialize at runtime, as in development (config/dev.exs).
config :phoenix, :plug_init_mode, :runtime
