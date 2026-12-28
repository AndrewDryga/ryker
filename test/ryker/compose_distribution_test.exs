defmodule Ryker.ComposeDistributionTest do
  use ExUnit.Case, async: true

  @root Path.expand("../..", __DIR__)
  @integration_environment ~w(
    SLACK_APP_TOKEN
    SLACK_BOT_TOKEN
    GITHUB_APP_ID
    GITHUB_APP_PRIVATE_KEY
    GITHUB_WEBHOOK_SECRET
    EMISAR_API_TOKEN
    EMISAR_RPC_URL
    RYKER_WEBHOOK_SECRET_NAMES
  )

  test "the public Compose contract contains only host and machine-root settings" do
    public = read("compose.yml") <> read("install.sh") <> read("scripts/compose.sh")

    assert read(".gitignore") =~ "/.ryker/"

    Enum.each(@integration_environment, fn name ->
      refute public =~ name, "#{name} leaked into the public Compose setup"
    end)

    for required <- ~w(
          DATABASE_URL RYKER_CHECKPOINT_KEY RYKER_CREDENTIAL_KEY RYKER_STATE_TOOLS_TOKEN
        ) do
      assert public =~ required
    end

    assert public =~ ~s(127.0.0.1)
    assert public =~ "restart: unless-stopped"
    assert public =~ "healthcheck:"
    assert public =~ "postgres:19.0-bookworm"
    assert public =~ "ryker-database:/var/lib/postgresql"
    assert public =~ "ryker-database:"
    assert public =~ "ryker-state:"
    refute public =~ "ryker-workspaces:"
    refute public =~ "RYKER_BUNDLED_COOP_ROOT"
    assert public =~ "ryker-coop:"
    assert public =~ "RYKER_BUNDLED_COOP_WORKER_ID"
    assert public =~ "RYKER_WORKER_PUBLIC_URL"
    # The console published through Cloudflare Access (docs/operations.md).
    assert public =~
             "RYKER_CLOUDFLARE_ACCESS_TEAM_DOMAIN: ${RYKER_CLOUDFLARE_ACCESS_TEAM_DOMAIN:-}"

    assert public =~ "RYKER_CLOUDFLARE_ACCESS_AUD: ${RYKER_CLOUDFLARE_ACCESS_AUD:-}"
    assert public =~ "deploy/compose/coop/Dockerfile"
    assert public =~ "ryker-coop-docker:"
    assert public =~ "DOCKER_HOST"
    assert public =~ "ipv4_address: 172.30.42.10"
    assert public =~ "RYKER_COMPOSE_WORKER_IP: 172.30.42.10"
    refute public =~ "- /var/run/docker.sock"
  end

  test "the bundled worker is enrolled and managed by the distribution" do
    installer = read("install.sh")
    lifecycle = read("scripts/compose.sh")
    worker = read("deploy/compose/coop/entrypoint.sh")

    # install.sh is the documented name; the lifecycle helper owns the install
    # itself, so install, upgrade, backup and restore share one project and
    # one readiness check.
    assert installer =~ ~s(scripts/compose.sh" install)
    assert lifecycle =~ "install_ryker"
    assert lifecycle =~ "prepare_bundled_coop"
    assert lifecycle =~ "docker compose"
    assert lifecycle =~ "0.1.0-source.g"
    # Provider credentials are configured in Ryker, never installed in worker volumes.
    refute lifecycle =~ "CODEX_HOME"
    refute lifecycle =~ "model_login"
    refute lifecycle =~ "coop login"
    assert lifecycle =~ "Set up model account access in Settings"
    assert worker =~ "coop sessions connect"
    assert worker =~ ~s(--controller "$controller" --token-file "$token")
    assert worker =~ ~s(--ca-file "$ca" --state "$state/sessions")
    # Reading the identity runs find, jq and openssl about ten times; done every two seconds it
    # kept an idle worker at 11 to 17% CPU (2026-10-04). The connector is checked every two
    # seconds, its identity once a minute.
    assert worker =~ "if [ $((checks % 30)) -eq 0 ]; then"
    refute worker =~ "ryker-coop-load-policies"
    refute worker =~ "worker.json"
    # A laptop can sleep through the normal client-certificate renewal window.
    # The Compose distribution must then discard only that expired identity and
    # request a fresh single-use enrollment token instead of staying offline.
    assert worker =~ ~s(identity=$state/sessions/identity.json)
    assert worker =~ ~s(openssl x509 -noout -checkend 0)
    assert worker =~ ~s(rm -f "$identity" "$marker")
    refute worker =~ ~s(rm -f "$identity" "$marker" "$token")
    assert worker =~ ~s(trap stop_connector EXIT)
    assert worker =~ ~s(wait "$connector")
    assert read("lib/ryker/application.ex") =~ "Ryker.BundledCoop.Reconciler"
    # Andrew, 2026-09-20: the worker client and its bundled Docker daemon are
    # separate containers. Generated bind-mount sources in the worker's
    # private /tmp were invisible to the daemon; Docker substituted
    # directories (including AGENTS.md), and every clean-install Chat turn
    # died before the provider could answer. Keep temporary run artifacts on
    # the state volume both containers share.
    assert worker =~ ~s("$state/tmp")
    assert worker_image = read("deploy/compose/coop/Dockerfile")
    assert worker_image =~ "TMPDIR=/var/lib/coop/tmp"
    assert worker_image =~ "git git-lfs"
    refute worker_image =~ "git lfs install"
    # The worker itself resolves and trusts the Compose-only Ryker certificate,
    # but its Docker-in-Docker boxes have a separate DNS and trust boundary.
    # Without both projections Chat is admitted and then stalls because every
    # controller-tools MCP startup fails inside the model box.
    assert worker =~ "prepare_ryker_box"
    assert worker =~ ~s(controller=https://172.30.42.10:4322)
    assert worker =~ "COOP_BASE_IMAGE=ryker-coop-box"
    assert worker_image =~ "deploy/compose/coop/Box.Dockerfile"
    trusted_box = read("deploy/compose/coop/Box.Dockerfile")
    assert trusted_box =~ "update-ca-certificates"
    assert trusted_box =~ "NODE_EXTRA_CA_CERTS"
    # The worker creates bind-mount sources that the coop-box image reads as
    # its non-root node user. A different host UID makes both the generated
    # config and restricted-run seed unreadable inside the box.
    assert read("Dockerfile") =~ "useradd --uid 1000 --gid"
    assert worker_image =~ "useradd --uid 1000 --gid"
    assert read("compose.yml") =~ "-exec chown -h 1000:1000 {} +"

    assert read("deploy/compose/entrypoint.sh") =~
             ~S(ryker-gateway-pki "$pki" "${RYKER_COMPOSE_WORKER_IP:-127.0.0.1}")

    gateway_pki = read("deploy/compose/gateway-pki.sh")
    assert gateway_pki =~ ~S(IP:$worker_ip)
    assert gateway_pki =~ ~S(-checkip "$worker_ip")
    assert gateway_pki =~ "grep -q 'does match certificate'"
    refute worker =~ "capabilities:"
    refute worker =~ "slots_free:"
    # The recipe pins the Coop the live workers run: `scripts/compose.sh worker-upgrade` builds
    # the worker from it, so the pin is what a worker becomes, and it is pinned here alone. It
    # pinned cb5178eb, worker protocol v1, for days after Ryker spoke only v2 (2026-09-27), and
    # copies of the pin in this test and four scripts were bumped by hand at every swap. The
    # version a worker reports is the revision's own.
    [revision] =
      Regex.run(~r/^ARG COOP_REVISION=([0-9a-f]{40})$/m, worker_image, capture: :all_but_first)

    [version] = Regex.run(~r/^ARG COOP_VERSION=(\S+)$/m, worker_image, capture: :all_but_first)
    assert version =~ ~r/^v\d+\.\d+\.\d+(-\d+-g[0-9a-f]{7,})?$/

    if suffix = Regex.run(~r/-g([0-9a-f]+)$/, version, capture: :all_but_first) do
      assert String.starts_with?(revision, hd(suffix))
    end

    # The Coop pin lives in one place, the worker Dockerfile. Two copies of the
    # default once had to be bumped together, and compose.yml's COOP_VERSION
    # override relabeled the pinned revision as whatever it named (2026-10-04
    # review); another Coop is a prebuilt image named in RYKER_COOP_IMAGE.
    assert worker_image =~ ~r/^ARG COOP_VERSION=v/m

    # Coop refuses / as a project root. Its image preparation used to inherit
    # Docker's / cwd, so upgrading the binary would stop the worker at boot.
    assert worker_image =~ ~r/^WORKDIR \/tmp$/m
    refute read("compose.yml") =~ "COOP_VERSION"
    assert worker_image =~ "COPY --from=build /out/coop /usr/local/bin/coop"
    refute worker_image =~ "coop help sessions policies"
    assert worker_image =~ "coop help sessions connect"
    refute worker_image =~ "raw.githubusercontent.com"
    refute read("lib/ryker/bundled_coop.ex") =~ "policy_digests"
    refute worker_image =~ "COOP_REPO="
    assert read("lib/ryker/release.ex") =~ "BundledCoop.prepare_distribution!"
    assert read("lib/ryker/release.ex") =~ "with_pubsub"
    assert lifecycle =~ "ryker-coop"
    refute installer =~ "ryker.coop_worker enroll"
    refute installer =~ "policy digest"
  end

  test "the worker backup retains custody but no retired checkout volume" do
    lifecycle = read("scripts/compose.sh")
    # Excluding repository bases broke restored workspace anchors. The deploy script
    # self-test checks the archive and its hardlinks using real tar operations.
    refute lifecycle =~ "--exclude=coop/sessions/job-sources"
    assert lifecycle =~ "complete-v1"
    assert lifecycle =~ "coop ryker-coop >\"$scratch/worker-state.tar.gz\""
    assert lifecycle =~ ~s(tar -xzf - -C "$1" coop ryker-coop)
    refute lifecycle =~ "ryker-workspaces"
    refute read("release-assets.txt") =~ "load-policies.sh"
    refute File.exists?(Path.join(@root, "deploy/compose/coop/load-policies.sh"))
    refute read("lib/ryker/application.ex") =~ "ProblemWatcher"
  end

  # The BEAM writes erl_crash.dump where it runs. Only /crash.dump was ignored, so one crash
  # left the checkout dirty and deploy.sh refused every deploy until someone deleted it
  # (2026-10-04 review).
  test "an Erlang crash dump never dirties the checkout" do
    assert {_ignored, 0} = System.cmd("git", ["check-ignore", "-q", "erl_crash.dump"])
  end

  # The gate checked scripts/*.sh only, so the two container entrypoints, which run as
  # PID 1, and install.sh were never checked (2026-10-04 review).
  test "ShellCheck reads every shell file in the repository" do
    # A clean make environment: inside the gate this child inherited the
    # parent's jobserver flags and printed a warning into every run.
    {command, 0} =
      System.cmd("make", ["-n", "shellcheck"],
        env: [{"MAKEFLAGS", nil}, {"MFLAGS", nil}, {"MAKELEVEL", nil}]
      )

    {tracked, 0} =
      System.cmd("git", ["ls-files", "--cached", "--others", "--exclude-standard", "*.sh"])

    for file <- String.split(tracked, "\n", trim: true), File.regular?(file) do
      assert command =~ file, "make shellcheck skips #{file}"
    end
  end

  # Test files compiled with warnings and the gate passed: two type warnings, an unused
  # helper and an unused attribute stood for weeks (2026-10-04 review). The gate's test runs
  # refuse a warning as the compile step already does.
  test "the gate's test runs refuse a compiler warning" do
    script = File.read!("scripts/elixir-test.sh")

    [check] =
      Regex.run(~r/if \[\[ \$\{1:-\} == "--partitions" \]\]; then\n(.*?)\nelse/s, script,
        capture: :all_but_first
      )

    assert check =~ "test_partitions --warnings-as-errors"
  end

  test "the production image is an Elixir release without a Node runtime" do
    dockerfile = read("Dockerfile")

    assert dockerfile =~ "mix release ryker"
    assert dockerfile =~ "RYKER_ELIXIR_VERSION=${RYKER_VERSION}"
    # The image carries the release, not an install kit beside it.
    refute dockerfile =~ "COPY Dockerfile compose.yml install.sh ./"
    assert dockerfile =~ ~r/^FROM debian:trixie-\d{8}-slim@sha256:[0-9a-f]{64} AS runtime$/m
    assert dockerfile =~ "LANG=C.UTF-8"
    refute dockerfile =~ ~r/^FROM node:/m
    refute dockerfile =~ ~r/apt-get install[^\n]*(nodejs|npm)/
    refute dockerfile =~ "npm install"
  end

  # OTP 29 printed a missing libsctp warning on stdout before the model plan.
  # That blocked all three model services and can pollute the box's Elixir version check.
  test "the release and trusted box supply the socket library for the copied Erlang runtime" do
    [_, runtime] = String.split(read("Dockerfile"), " AS runtime\n")

    for stage <- [runtime, read("deploy/compose/coop/Box.Dockerfile")] do
      assert stage =~ ~r/apt-get install[^\n]*\blibsctp1\b/
    end
  end

  # 2026-10-07: the release became root's so a compromised Ryker cannot rewrite it, and the
  # first such deploy failed: scripts/deploy.sh builds from a worktree made under umask 077,
  # the release carried its runtime.exs and migrations owner-only, and the ryker user could
  # not read them. The image makes the release readable whatever the builder's umask was.
  test "the root-owned release is readable by the user that runs it" do
    dockerfile = read("Dockerfile")
    [build | _runtime_stages] = String.split(dockerfile, ~r/^FROM .* AS ffmpeg$/m)

    assert build =~ ~r/mix release ryker \\\n && chmod -R u=rwX,go=rX _build\/prod\/rel\/ryker$/m
    assert dockerfile =~ "COPY --from=build /build/_build/prod/rel/ryker ./"
    refute dockerfile =~ "--chown=ryker"
    assert dockerfile =~ ~r/^USER ryker$/m
  end

  # Every deploy downloaded the build packages and compiled every dependency
  # again: sixteen minutes on 2026-10-01, where a warm cache takes about one.
  # The version was named before them, and a changed value starts the cache
  # over from there.
  test "the release version is named only after the steps a deploy can reuse" do
    stages = String.split(read("Dockerfile"), ~r/^FROM /m, trim: true)

    for stage <- stages,
        {version_at, _length} <- [:binary.match(stage, "RYKER_VERSION")],
        reusable <- ["apt-get install", "mix deps.compile"],
        {reusable_at, _length} <- [:binary.match(stage, reusable)] do
      assert version_at > reusable_at,
             "RYKER_VERSION is named before #{reusable} in: FROM " <>
               hd(String.split(stage, "\n"))
    end
  end

  # A release-only rebuild invalidated every tool layer after the application.
  test "controller releases reuse all the installed runtime tools" do
    runtime = read("Dockerfile") |> String.split(~r/^FROM /m) |> List.last()

    [_base, after_release] =
      String.split(runtime, "COPY --from=build /build/_build/prod/rel/ryker ./")

    refute after_release =~ ~r/^(COPY|RUN) /m
  end

  # Removing the payload after packing left all the original binaries in
  # earlier layers of the VM image, alongside a second copy in the ISO.
  test "the worker VM ships the tools once as a mountable ISO" do
    runtime = read("deploy/worker-vm/Dockerfile") |> String.split(~r/^FROM /m) |> List.last()
    refute runtime =~ "payload/"
    assert runtime =~ ~r/^COPY --from=\S+ \S*tools\.iso /m
  end

  # A worker upgrade reuses the guest disk. A rejected journal must stop
  # the new build before it connects and starts accepting work.
  @tag :tmp_dir
  test "an incompatible worker store stops before the new worker connects", %{tmp_dir: dir} do
    File.write!(Path.join(dir, "identity.json"), "{}")
    File.write!(Path.join(dir, "worker-ca.pem"), "fixture")

    script =
      read("deploy/worker-vm/guest/connect.sh")
      |> String.replace("/var/lib/coop/sessions", dir)
      |> String.replace("/var/lib/coop", dir)

    for tool <- ~w(coop docker sha256sum) do
      file = Path.join(dir, tool)

      File.write!(file, """
      #!/bin/bash
      echo "$@" >> "$TRACE"
      if [[ "$1 $2" == 'sessions check' ]]; then exit 4; fi
      exit 0
      """)

      File.chmod!(file, 0o700)
    end

    trace = Path.join(dir, "calls")

    assert {_, 4} =
             System.cmd("bash", ["-c", script],
               env: [
                 {"PATH", dir <> ":/usr/bin:/bin"},
                 {"TRACE", trace},
                 {"COOP_BASE_IMAGE", "fixture"},
                 {"RYKER_WORKER_CONTROLLER", "https://controller.invalid"}
               ],
               stderr_to_stdout: true
             )

    assert File.read!(trace) == "sessions check --state #{dir}\n"
  end

  # Voice messages are transcribed inside the container (2026-09-27), by the
  # programs Ryker.Transcription.Local runs from fixed paths. The gate never
  # builds the image, so this holds the Dockerfile to those paths and to
  # sources it checks before it builds anything from them.
  test "the production image carries the transcriber where Ryker runs it, from checked sources" do
    dockerfile = read("Dockerfile")
    transcriber = read("lib/ryker/transcription/local.ex")

    for path <- ["/opt/whisper/bin/whisper-cli", "/opt/whisper/ggml-base.bin"] do
      assert transcriber =~ ~s("#{path}")
      assert dockerfile =~ path
    end

    assert dockerfile =~ "COPY --from=whisper /opt/whisper /opt/whisper"
    assert dockerfile =~ "COPY --from=ffmpeg /opt/ffmpeg/bin/ffmpeg /usr/local/bin/ffmpeg"
    assert dockerfile =~ "RUN sh /tmp/whisper-source.sh"

    assert read("deploy/compose/models/whisper-source.sh") =~
             ~S[test "$(git -C /src rev-parse HEAD)" = "$commit"]

    assert dockerfile =~
             ~S["$WHISPER_MODEL_URL" "$WHISPER_MODEL_SHA256" /opt/whisper/ggml-base.bin]

    assert dockerfile =~ "RUN sh /tmp/download-whisper-model.sh"

    assert read("deploy/compose/models/download-whisper-model.sh") =~
             ~S[sha256sum -c -]

    assert dockerfile =~ ~S[echo "$FFMPEG_SHA256  /ffmpeg.tar.xz" | sha256sum -c -]
  end

  # mix.exs reads release-assets.txt when it loads, and the image ran its
  # first mix command with only mix.exs and mix.lock copied in, so the
  # 2026-09-26 deploy failed at `mix deps.get` and replaced nothing. The gate
  # never builds the image, so this reads the Dockerfile instead.
  test "every file mix.exs reads when it loads is in the image before mix first runs" do
    loaded =
      ~r/@\w+ Path\.expand\("([^"]+)", __DIR__\)/
      |> Regex.scan(read("mix.exs"), capture: :all_but_first)
      |> List.flatten()

    assert "release-assets.txt" in loaded

    [before_mix, _rest] = String.split(read("Dockerfile"), ~r/^RUN mix /m, parts: 2)

    copied =
      ~r/^COPY ([^\n]+)$/m
      |> Regex.scan(before_mix, capture: :all_but_first)
      |> Enum.flat_map(fn [arguments] -> arguments |> String.split() |> Enum.drop(-1) end)

    for file <- ["mix.exs", "mix.lock" | loaded] do
      assert file in copied, "#{file} reaches the image only after mix first runs"
    end
  end

  # emisar's draft-PR reviews, 2026-10-01: its review stack (PostgreSQL) never started, and once
  # Coop starts a review's declared stack, it does so with `docker compose`, which the worker
  # image's Docker did not include ("'compose' is not a docker command"). The plugin is a pinned
  # release whose checksum is checked for each architecture.
  test "the worker can start a review's services with a verified Docker Compose" do
    worker_image = read("deploy/compose/coop/Dockerfile")

    assert worker_image =~ "ARG COMPOSE_VERSION=v5.8.1"
    assert worker_image =~ "docker-compose-linux-$arch"
    assert worker_image =~ "e169103deb35aa6633a78eca0a2a0658275d573dd689a33c839c71badfa00cce"
    assert worker_image =~ "cf2713394ca63900da5d00e0be12045634cea93a504e1ab2f2ae24eed7f2d359"
    assert worker_image =~ "sha256sum -c -"
    assert worker_image =~ "docker compose version"
  end

  # 2026-10-04 review: volume-init re-owned all of the worker's state on every start, about 13 GB
  # of Coop caches it walked and rewrote while Ryker waited. It changes only what the runtime
  # user does not already own (the command was run against a scratch tree in alpine: owned files
  # are left alone, the rest, symlinks included, are re-owned).
  test "volume-init re-owns only what the runtime user does not already own" do
    services = YamlElixir.read_from_string!(read("compose.yml"))["services"]
    ["sh", "-c", command] = services["volume-init"]["command"]

    refute command =~ "chown -R"
    assert command =~ ~S"\( ! -user 1000 -o ! -group 1000 \) -exec chown -h 1000:1000 {} +"

    for volume <- ~w(/var/lib/ryker /var/lib/coop /var/lib/ryker-coop),
        do: assert(command =~ volume)
  end

  # emisar's draft-PR reviews, 2026-10-02, once the worker had Docker Compose: Coop still refused
  # to start the review stack ("restricted networking requires an absolute local unix:// Docker
  # endpoint"), because the worker reached its Docker daemon over TCP. It now reaches the daemon
  # through a socket the two containers share, and the daemon no longer listens on the network,
  # where any container on Ryker's network could drive it.
  test "the worker reaches its Docker daemon through a shared local socket, never over the network" do
    services = YamlElixir.read_from_string!(read("compose.yml"))["services"]
    daemon = services["ryker-coop-docker"]
    worker = services["ryker-coop"]
    socket = "/run/ryker-coop-docker/docker.sock"

    assert worker["environment"]["DOCKER_HOST"] == "unix://" <> socket
    assert ("--host=unix://" <> socket) in daemon["command"]
    refute Enum.any?(daemon["command"], &String.contains?(&1, "tcp://"))

    # The docker:dind entrypoint puts its own --host=tcp://0.0.0.0:2375 in front of a command
    # that starts with a flag, so the first live check after this change still found the port
    # open. Naming dockerd first runs exactly these arguments.
    assert hd(daemon["command"]) == "dockerd"

    shared = "ryker-coop-docker-socket:" <> Path.dirname(socket)
    assert shared in daemon["volumes"]
    assert shared in worker["volumes"]

    # The worker runs as the coop user, so the socket belongs to that user's group.
    [gid] =
      Regex.run(~r/groupadd --gid (\d+) coop/, read("deploy/compose/coop/Dockerfile"),
        capture: :all_but_first
      )

    assert ("--group=" <> gid) in daemon["command"]
  end

  # Docker 29 defaults fresh daemons to containerd storage outside /var/lib/docker.
  # Recreating a daemon must not strand a job's images in its disposable container layer.
  test "both worker daemons keep image storage inside their persistent Docker volume" do
    for file <- ["compose.yml", "deploy/worker-pool/compose.yml"] do
      daemon = YamlElixir.read_from_string!(read(file))["services"]["ryker-coop-docker"]

      assert "--storage-driver=overlay2" in daemon["command"]
      assert Enum.any?(daemon["volumes"], &String.ends_with?(&1, ":/var/lib/docker"))
    end
  end

  # Repository knowledge moved to filtered networking (2026-10-08), which this worker could not
  # run: Debian's Docker CLI 20.10 never hands `docker build` to Buildx, which Coop builds the
  # network images with, and Coop's session API takes a filtered job only on a daemon
  # `coop net setup` qualified (Coop 4f32cb88, 2026-10-07). The worker copies the CLI and Buildx
  # the daemon's own image ships, by the same digest, and qualifies the daemon before it
  # connects. Coop reads the qualification from the worker's state, which the daemon shares.
  test "the worker runs filtered jobs with its daemon's own Docker CLI, on a daemon qualified first" do
    services = YamlElixir.read_from_string!(read("compose.yml"))["services"]
    worker_image = read("deploy/compose/coop/Dockerfile")
    entrypoint = read("deploy/compose/coop/entrypoint.sh")

    assert worker_image =~ "FROM #{services["ryker-coop-docker"]["image"]} AS docker\n"
    assert worker_image =~ "COPY --from=docker /usr/local/bin/docker /usr/local/bin/docker"

    assert worker_image =~
             "COPY --from=docker /usr/local/libexec/docker/cli-plugins/docker-buildx"

    assert worker_image =~ "docker buildx version"
    refute worker_image =~ "docker.io"

    assert {setup, _length} = :binary.match(entrypoint, "if ! coop net setup; then")
    assert {connect, _length} = :binary.match(entrypoint, "coop sessions connect")
    assert setup < connect
  end

  # Ryker ran Erlang/OTP 28.4.1 for two weeks after 28.5.0.7 fixed
  # CVE-2026-89422, a TLS 1.3 client that finished a handshake without checking
  # the server's certificate (2026-10-08). A runtime bump moves the local
  # toolchain, the release's builder and the Debian snapshot that builder was
  # made on together; `scripts/runtime-releases.sh` says each day when one is due.
  # The models moved from launch agents on the Mac into Compose (2026-10-13). The worker's boxes
  # run code from the repositories Ryker works on, so the models answer only Ryker: they sit on
  # an internal network no other service joins. Ryker works without them and starts without
  # waiting for one, and each model file is fetched at a fixed revision and checked by digest.
  test "the models run beside Ryker, reachable only from it, from files pinned by digest" do
    compose = YamlElixir.read_from_string!(read("compose.yml"))
    services = compose["services"]
    models = ~w(whisper whisper-detect embeddings)

    assert compose["networks"]["models"]["internal"] == true

    for {name, service} <- services do
      joined? =
        case service["networks"] do
          %{} = networks -> Map.has_key?(networks, "models")
          networks -> "models" in List.wrap(networks)
        end

      assert joined? == name in ["ryker" | models], "#{name} on the models network"
    end

    for name <- models do
      args = services[name]["build"]["args"]
      assert args["MODEL_URL"] =~ ~r"\Ahttps://huggingface\.co/[^/]+/[^/]+/resolve/[0-9a-f]{40}/"
      assert args["MODEL_SHA256"] =~ ~r/\A[0-9a-f]{64}\z/
      refute Map.has_key?(services[name], "ports")
    end

    refute Enum.any?(Map.keys(services["ryker"]["depends_on"]), &(&1 in models))
    refute Map.has_key?(services, "routing-model")

    assert services["whisper-detect"]["command"] == ["-dl"]
    assert services["whisper-detect"]["build"]["args"]["MODEL_URL"] =~ "/ggml-small.bin"
    assert services["whisper"]["build"]["args"]["MODEL_URL"] =~ "/ggml-large-v3-turbo.bin"

    assert services["ryker"]["environment"]["RYKER_EMBEDDINGS_URL"] ==
             "${RYKER_EMBEDDINGS_URL:-http://embeddings:8080}"

    assert read("deploy/compose/models/whisper.Dockerfile") =~
             ~S[RUN sh /tmp/download-whisper-model.sh "$MODEL_URL" "$MODEL_SHA256" /opt/whisper/model.bin]

    assert read("deploy/compose/models/whisper.Dockerfile") =~
             "RUN sh /tmp/whisper-source.sh"

    assert read("deploy/compose/models/llama.Dockerfile") =~
             "ADD --chmod=0644 --checksum=sha256:${MODEL_SHA256} ${MODEL_URL}"
  end

  test "the release builds on the .tool-versions runtime and that runtime's Debian snapshot" do
    versions =
      for line <- String.split(read(".tool-versions"), "\n", trim: true), into: %{} do
        [tool, version] = String.split(line)
        {tool, version}
      end

    [elixir, otp_major] =
      Regex.run(~r/^(.+)-otp-(\d+)$/, versions["elixir"], capture: :all_but_first)

    assert String.starts_with?(versions["erlang"], otp_major <> ".")

    dockerfile = read("Dockerfile")

    [snapshot] =
      Regex.run(
        ~r/^ARG ELIXIR_IMAGE=hexpm\/elixir:#{Regex.escape(elixir)}-erlang-#{Regex.escape(versions["erlang"])}-debian-bookworm-(\d{8})-slim@sha256:[0-9a-f]{64}$/m,
        dockerfile,
        capture: :all_but_first
      )

    debian =
      Regex.scan(~r/^FROM debian:(\S+)@sha256:[0-9a-f]{64}/m, dockerfile, capture: :all_but_first)

    assert debian != []
    assert Enum.uniq(debian) == [["bookworm-#{snapshot}-slim"], ["trixie-#{snapshot}-slim"]]
  end

  # An upgrade fetches only the images an install lacks and builds on the base images it has:
  # the tenant install's upgrade stopped on 2026-10-17 when Docker Hub's TLS handshake timed out
  # while it checked a database image the install already had. That holds only while each image
  # names its digest, so the one an install has is the one it would fetch.
  test "every image an install pulls or builds on names its digest" do
    for path <- ["Dockerfile", "deploy/compose/coop/Dockerfile"] do
      dockerfile = read(path)

      args =
        Map.new(
          Regex.scan(~r/^ARG (\w+)=(\S+)$/m, dockerfile, capture: :all_but_first),
          &List.to_tuple/1
        )

      stages =
        List.flatten(Regex.scan(~r/^FROM \S+ AS (\S+)$/m, dockerfile, capture: :all_but_first))

      for [from] <- Regex.scan(~r/^FROM (\S+)/m, dockerfile, capture: :all_but_first) do
        image =
          case Regex.run(~r/^\$\{(\w+)\}$/, from, capture: :all_but_first) do
            [arg] -> Map.fetch!(args, arg)
            nil -> from
          end

        # Docker supplies scratch internally. It has no remote manifest.
        assert image == "scratch" or image in stages or image =~ ~r/@sha256:[0-9a-f]{64}$/,
               "#{path}: FROM #{from}"
      end
    end

    for {name, service} <- YamlElixir.read_from_string!(read("compose.yml"))["services"],
        is_binary(service["image"]) and not Map.has_key?(service, "build") do
      assert service["image"] =~ ~r/@sha256:[0-9a-f]{64}$/, "#{name}: #{service["image"]}"
    end
  end

  # One worker could not reconnect after the box moved to Trixie. Bookworm's
  # PostgreSQL needed libicu72 and libldap-2.5-0, neither available in Trixie.
  @tag :tmp_dir
  test "PostgreSQL packages match the running box distribution", %{tmp_dir: dir} do
    box = read("deploy/compose/coop/Box.Dockerfile")

    [source] =
      Regex.run(
        ~r/sha256sum -c - \\\n(.*?)> \/etc\/apt\/sources\.list\.d\/pgdg\.list/s,
        box,
        capture: :all_but_first
      )

    command = "true " <> String.replace(source, "/etc/os-release", "./os-release")

    for suite <- ~w(trixie bookworm) do
      File.write!(Path.join(dir, "os-release"), "VERSION_CODENAME=#{suite}\n")
      {line, 0} = System.cmd("sh", ["-c", command], cd: dir)
      assert line =~ "https://apt.postgresql.org/pub/repos/apt #{suite}-pgdg main\n"
    end
  end

  # Ryker's draft-PR reviews of its own repository run `make dev-check` in the
  # trusted box, which gets no Docker and no sidecar. On 2026-10-02 that box had
  # neither Elixir nor a PostgreSQL server, so every such review failed its gate.
  test "the trusted box builds and tests Ryker with the release's Elixir and its own PostgreSQL" do
    box = read("deploy/compose/coop/Box.Dockerfile")

    [elixir_image] =
      Regex.run(~r/^ARG ELIXIR_IMAGE=(\S+)$/m, read("Dockerfile"), capture: :all_but_first)

    [postgres_major] =
      Regex.run(~r/image: postgres:(\d+)\./, read("compose.test.yml"), capture: :all_but_first)

    assert box =~ "ARG ELIXIR_IMAGE=#{elixir_image}\n"
    assert box =~ "COPY --from=elixir /usr/local/lib/erlang /usr/local/lib/erlang"
    assert box =~ "apt-get install -y --no-install-recommends postgresql-#{postgres_major} \\"
    assert box =~ "/usr/lib/postgresql/#{postgres_major}/bin/pg_ctl /usr/local/bin/"
  end

  # mac-server, 2026-10-01, the first fresh install in weeks, stopped three times. `coop build`
  # from the worker container's "/" was refused ("coop's network records must live outside every
  # directory an agent can reach"); from /tmp it failed on the fresh volume's missing temporary
  # directory; and once the worker ran, it could not reach Ryker's gateway, because the settings
  # the installer saves from a one-off process reach the running Ryker only when it starts. This
  # Mac's install predates all three, so nothing here had noticed.
  test "a fresh install builds the box from /tmp and restarts Ryker onto the settings it saved" do
    dir = Path.join(System.tmp_dir!(), "ryker-install-#{System.unique_integer([:positive])}")
    on_exit(fn -> File.rm_rf!(dir) end)
    bin = Path.join(dir, "bin")
    File.mkdir_p!(bin)
    log = Path.join(dir, "docker.log")

    # A fresh host: no other checkout's database volume.
    fake!(bin, "docker", """
    printf '%s\\n' "$*" >>"$FAKE_LOG"
    case "$*" in
      "volume inspect "*) exit 1 ;;
      *"config --services") printf 'database\\nryker\\nwhisper\\nwhisper-detect\\nembeddings\\n' ;;
      *"config --images "*) printf 'model:test\\n' ;;
      *"Ryker.ModelBuilds.print_plan!"*)
        cat >/dev/null
        for model in whisper whisper-detect embeddings; do printf 'reuse\\t%s\\t%064d\\n' "$model" 0; done ;;

    esac
    """)

    # A ready console, as the readiness probe asks it: the status on stdout and the
    # headers in the file it names.
    fake!(bin, "curl", """
    while [ "$#" -gt 0 ]; do
      case $1 in
        --dump-header)
          printf 'HTTP/1.1 200 OK\\r\\nx-ryker-version: 0.1.0-install-test\\r\\n' >"$2"
          shift
          ;;
      esac
      shift
    done
    printf 200
    """)

    {output, status} =
      System.cmd("sh", [Path.join(@root, "scripts/compose.sh"), "install"],
        env: [
          {"PATH", bin <> ":/usr/bin:/bin"},
          {"FAKE_LOG", log},
          {"HOME", dir},
          {"RYKER_INSTALL_STATE", Path.join(dir, "state")},
          {"RYKER_VERSION", "0.1.0-install-test"}
        ],
        stderr_to_stdout: true
      )

    assert status == 0, output
    calls = log |> File.read!() |> String.split("\n", trim: true)

    prepared = index!(calls, "prepare_bundled_coop")
    restarted = index!(calls, "restart ryker")
    built = index!(calls, "coop build")
    worker = index!(calls, "--wait ryker-coop")

    assert prepared < restarted and restarted < worker
    assert built < worker

    # The models start last, built from this checkout; Ryker does not wait for them.
    models =
      for name <- ~w(whisper whisper-detect embeddings) do
        index!(calls, "up --detach --no-build --no-deps --wait --wait-timeout 180 #{name}")
      end

    assert Enum.all?(models, &(&1 > worker))

    # Nobody uses the console without signing in (2026-10-13), so the install ends with a link
    # that signs its owner in and opens setup.
    assert index!(calls, ~s|Ryker.Release.sign_in_link(return_to: "/setup")|) > Enum.max(models)
    assert output =~ "Open this link to sign in and finish setting up Ryker"

    assert Enum.at(calls, built) =~
             ~s(run --rm --no-deps -w /tmp --entrypoint /bin/sh ryker-coop -c umask 077; mkdir -p "$TMPDIR"; coop build)
  end

  # Compose would replace a healthy 18 server before the 19 entrypoint could
  # report its incompatible data directory, taking the controller offline.
  test "start keeps the running database available until its major upgrade" do
    dir = Path.join(System.tmp_dir!(), "ryker-pg-upgrade-#{System.unique_integer([:positive])}")
    on_exit(fn -> File.rm_rf!(dir) end)
    bin = Path.join(dir, "bin")
    File.mkdir_p!(bin)
    File.write!(Path.join(dir, "compose.env"), "RYKER_VERSION=0.6.5\n")

    fake!(bin, "docker", """
    case "$*" in
      *"exec -T database "*) echo 18 ;;
      *"config --images database") echo 'postgres:19.0-bookworm@sha256:fixture' ;;
      *" up "*) touch "$FAKE_UP"; exit 1 ;;
      *) exit 1 ;;
    esac
    """)

    up = Path.join(dir, "up")

    {output, status} =
      System.cmd("sh", ["scripts/compose.sh", "start"],
        cd: @root,
        env: [
          {"PATH", bin <> ":" <> System.fetch_env!("PATH")},
          {"RYKER_INSTALL_STATE", dir},
          {"FAKE_UP", up}
        ],
        stderr_to_stdout: true
      )

    assert status != 0
    refute File.exists?(up)
    assert output =~ "PostgreSQL 18"
    assert output =~ "docs/operations.md"
  end

  defp fake!(bin, name, body) do
    path = Path.join(bin, name)
    File.write!(path, "#!/bin/sh\n" <> body)
    File.chmod!(path, 0o755)
  end

  defp index!(calls, fragment) do
    Enum.find_index(calls, &String.contains?(&1, fragment)) ||
      flunk("the installer never ran #{inspect(fragment)}:\n" <> Enum.join(calls, "\n"))
  end

  defp read(relative), do: File.read!(Path.join(@root, relative))
end
