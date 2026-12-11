ExUnit.start()
Code.require_file("model-builds.exs", __DIR__)

defmodule Ryker.ModelBuildsTest do
  use ExUnit.Case, async: true
  alias Ryker.ModelBuilds

  @moduletag :tmp_dir
  @pin "deploy/compose/models/whisper-source.sh"
  @download "deploy/compose/models/download-whisper-model.sh"
  @service %{
    "image" => "model:test",
    "build" => %{"context" => ".", "args" => %{"MODEL_SHA256" => "one"}}
  }

  test "installed labels stay valid across checkout locations and runtime-only changes", %{
    tmp_dir: root
  } do
    for directory <- [root, Path.join(root, "second")] do
      File.mkdir_p!(directory)
      File.write!(Path.join(directory, "Dockerfile"), "FROM example@sha256:abc\n")
      service = Map.put(@service, "command", ["--threads", "4"])

      assert ModelBuilds.fingerprint!(service, directory) ==
               "0a80eed471ce00a7aa5bf084d45c2987c9a7130cf85fc79a0e4e90eb3e0e23bd"
    end
  end

  test "changes to build arguments, platform, ignore rules and copied pin require a build", %{
    tmp_dir: root
  } do
    File.write!(Path.join(root, "Dockerfile"), "COPY #{@pin} /tmp/whisper-source.sh\n")
    pin = Path.join(root, @pin)
    File.mkdir_p!(Path.dirname(pin))
    File.write!(pin, "first")
    old = ModelBuilds.fingerprint!(@service, root)

    refute old ==
             ModelBuilds.fingerprint!(
               put_in(@service, ["build", "args", "MODEL_SHA256"], "two"),
               root
             )

    refute old == ModelBuilds.fingerprint!(Map.put(@service, "platform", "linux/arm64"), root)
    File.write!(Path.join(root, ".dockerignore"), "cache\n")
    ignored = ModelBuilds.fingerprint!(@service, root)
    refute old == ignored
    File.write!(pin, "second")
    refute ignored == ModelBuilds.fingerprint!(@service, root)
  end

  test "unknown local or unpinned remote inputs cannot reuse or build a model", %{tmp_dir: root} do
    for instruction <- [
          "COPY weights /model",
          "aDd weights /model",
          "ADD https://example.invalid/model /model"
        ] do
      File.write!(Path.join(root, "Dockerfile"), instruction)
      assert_raise ArgumentError, fn -> ModelBuilds.fingerprint!(@service, root) end
    end
  end

  test "a change to the copied Whisper downloader requires a build", %{tmp_dir: root} do
    File.write!(
      Path.join(root, "Dockerfile"),
      "COPY #{@download} /tmp/download-whisper-model.sh\n"
    )

    download = Path.join(root, @download)
    File.mkdir_p!(Path.dirname(download))
    File.write!(download, "first")
    old = ModelBuilds.fingerprint!(@service, root)
    File.write!(download, "second")
    refute old == ModelBuilds.fingerprint!(@service, root)
  end

  test "both shipped recipes account for every model source" do
    for recipe <- ["llama", "whisper"] do
      build = %{
        "context" => ".",
        "dockerfile" => "deploy/compose/models/#{recipe}.Dockerfile",
        "args" => %{
          "MODEL_URL" => "https://example.invalid/file",
          "MODEL_SHA256" => String.duplicate("a", 64),
          "MODEL_FILE" => "model.bin"
        }
      }

      assert ModelBuilds.fingerprint!(%{"build" => build}, Path.expand("..", __DIR__)) =~
               ~r/\A[0-9a-f]{64}\z/
    end
  end
end
