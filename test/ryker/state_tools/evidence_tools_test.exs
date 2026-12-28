defmodule Ryker.StateTools.EvidenceToolsTest do
  @moduledoc """
  Evidence is cited from where it was seen, and a URL is where most of it is.
  `cite_source` took only bare refs (`^[A-Za-z0-9_.:-]+$`) for its source, and
  refused these four well-formed citations on 2026-09-27/28 as
  invalid_arguments: the Timeline showed "Record evidence — Failed" and the
  observation was lost. Each source here is the one the model sent.
  """
  use Ryker.DataCase, async: true
  alias Ryker.Episodes
  alias Ryker.Fixtures.Episodes, as: Fixtures
  alias Ryker.Fixtures.WorkSessions
  alias Ryker.Records
  alias Ryker.Records.Record
  alias Ryker.StateTools.Tools
  alias Ryker.Work.Custody

  @sources [
    "https://emisar.dev/app/emisar/runs/01a0e652-c772-7926-9999-18094648cab3",
    "https://registry.emisar.dev/v1/catalog.json",
    "https://github.com/AndrewDryga/ryker/blob/67d5ee3dff091c293b20a209c648915807f0f2e7/scripts/deploy.sh",
    "hcp-terraform@0.8.9/sha256:7d808108fe995fbb94f0c44396a2df00f6bae257b1cccef204193063660d59c6"
  ]

  test "evidence cites a URL, a file on GitHub or a pinned pack as where it was seen" do
    options = bound_options!()

    for source <- @sources do
      assert {:ok, %{"record_ref" => ref}} =
               Tools.call("cite_source", citation(source), options),
             source

      assert Repo.get_by!(Record, ref: ref).payload["source_name"] == source
    end
  end

  test "a source is still one reference: blank or spaced text is refused" do
    options = bound_options!()

    assert Tools.call("cite_source", citation(""), options) ==
             {:error,
              "invalid_arguments: 1 issue. /source_ref (min_length): needs at least 1 character. Nothing was changed; correct these fields and call again."}

    for source <- ["an emisar run", "https://emisar.dev/app runs"] do
      assert Tools.call("cite_source", citation(source), options) ==
               {:error,
                "invalid_arguments: 1 issue. /source_ref (pattern): does not match its pattern. Nothing was changed; correct these fields and call again."},
             inspect(source)
    end
  end

  test "a citation preserves its source measurement time separately from its title and recording time" do
    # The tool always replaced the measurement with nil, even when the source
    # supplied one, leaving every displayed measurement unavailable.
    options = bound_options!()
    arguments = Map.put(citation(hd(@sources)), "observed_at", "2026-10-27T15:00:00Z")

    assert {:ok, %{"record_ref" => ref}} = Tools.call("cite_source", arguments, options)
    record = Repo.get_by!(Record, ref: ref)
    assert record.payload["observed_at"] == "2026-10-27T15:00:00Z"
    assert record.payload["target"] == arguments["subject"]
    refute DateTime.to_iso8601(record.inserted_at) == record.payload["observed_at"]
  end

  test "an unavailable measurement is never inferred from a citation title" do
    options = bound_options!()

    arguments =
      citation(hd(@sources))
      |> Map.put("subject", "Infrastructure health October 27 around 15:00 UTC")
      |> Map.put("observed_at", nil)

    assert {:ok, %{"record_ref" => ref}} = Tools.call("cite_source", arguments, options)
    assert Repo.get_by!(Record, ref: ref).payload["observed_at"] == nil
  end

  test "an invalid measurement time refuses the citation without recording it" do
    options = bound_options!()
    arguments = Map.put(citation(hd(@sources)), "observed_at", "2026-02-30T15:00:00Z")
    count = Repo.aggregate(Record, :count, :id)
    assert {:error, reason} = Tools.call("cite_source", arguments, options)
    assert reason =~ "observed_at"
    assert Repo.aggregate(Record, :count, :id) == count
  end

  test "only native inspected bytes on the citing turn can corroborate a readable observation" do
    first = bound_options!()
    other = bound_options!()
    text = "+  if matches_selected_revision?(check, image), do: send_image(image)"

    docs = %{
      "repository" => "example/media",
      "section" => "files",
      "subject" => %{"number" => 17},
      "items" => [%{"filename" => "lib/image.ex", "patch" => text}]
    }

    files = Ryker.StateTools.DiagnosticSources.annotate_files(docs)
    [file] = files["items"]
    key = file["source_ref"]

    args =
      citation(key)
      |> Map.merge(%{
        "observation" => "The diff checks the selected image revision.",
        "source_excerpt" => text
      })

    # A report or arbitrary custom tool can repeat a genuine patch pointer and its
    # contents verbatim; neither is the provider's files result on this turn.
    for tool <- ["read_slack_source", "custom_file_reader"] do
      Ryker.StateTools.CallLog.record(first.binding, tool, %{}, {:ok, files}, Repo.now!())
    end

    assert {:ok, %{"record_ref" => before_ref}} = Tools.call("cite_source", args, first)
    refute Repo.get_by!(Record, ref: before_ref).directly_observed

    Ryker.StateTools.CallLog.record(
      first.binding,
      "read_github_pull_request",
      %{"section" => "files"},
      {:ok, files},
      Repo.now!()
    )

    assert {:ok, %{"record_ref" => observed}} =
             Tools.call("cite_source", %{args | "subject" => "Inspect the actual diff"}, first)

    assert Repo.get_by!(Record, ref: observed).directly_observed
    refute Repo.get_by!(Record, ref: before_ref).directly_observed
    assert {:ok, %{"record_ref" => cross}} = Tools.call("cite_source", args, other)
    refute Repo.get_by!(Record, ref: cross).directly_observed

    for mismatch <- [
          %{args | "source_excerpt" => "+  upload_without_check!(image)"},
          %{args | "source_ref" => "another-file"}
        ] do
      {:ok, %{"record_ref" => id}} =
        Tools.call("cite_source", %{mismatch | "subject" => "Different source bytes"}, first)

      refute Repo.get_by!(Record, ref: id).directly_observed
    end
  end

  test "a failed job's log can corroborate its citation after 32 jobs without logs" do
    options = bound_options!()
    # CI returns up to 100 jobs but reads at most three logs. Empty jobs
    # spent the source budget and left a later failure looking unverified.
    base = "https://github.com/example/media/actions/runs/7/job/"
    earlier = for id <- 1..32, do: %{"url" => base <> to_string(id)}
    job = base <> "33"
    line = "Replica apply failed: insufficient log space"
    logged = %{"url" => job, "log" => %{"state" => "available", "text" => line}}

    Ryker.StateTools.CallLog.record(
      options.binding,
      "read_github_ci",
      %{"run_id" => 7},
      {:ok, %{"jobs" => earlier ++ [logged]}},
      Repo.now!()
    )

    assert {:ok, %{"source_basis" => "inspected"}} =
             Tools.call("cite_source", Map.put(citation(job), "source_excerpt", line), options)

    assert {:ok, %{"source_basis" => "reported"}} =
             Tools.call(
               "cite_source",
               Map.put(citation(base <> "1"), "source_excerpt", line),
               options
             )
  end

  test "an inspection excerpt never becomes another raw log in memory or tool telemetry" do
    options = bound_options!()
    quoted = "DEPLOY_LANE=private-testing RYKER_CHECKPOINT_KEY=" <> String.duplicate("q", 32)
    source = Ryker.Fixtures.Cases.read_log!(options.binding.turn, quoted)
    args = citation(source) |> Map.put("source_excerpt", quoted)
    {:ok, %{"record_ref" => ref} = reply} = Tools.call("cite_source", args, options)
    assert Tools.call("cite_source", args, options) == {:ok, reply}
    row = Repo.get_by!(Record, ref: ref)
    assert row.directly_observed
    assert row.payload["source_excerpt_digest"] == Ryker.Crypto.sha256_hex(quoted)
    refute Map.has_key?(row.payload, "source_excerpt")
    refute Jason.encode!(row.payload) =~ "private-testing"

    Ryker.StateTools.CallLog.record(
      options.binding,
      "cite_source",
      args,
      {:ok, reply},
      Repo.now!()
    )

    logged = List.last(Ryker.StateTools.CallLog.list_for_episode(row.episode_id))
    refute Jason.encode!(logged.arguments) =~ "private-testing"
    mirror = %{"display" => %{"arguments" => Jason.encode!(args)}}
    refute Jason.encode!(Ryker.Work.Activity.sanitize_evidence(mirror)) =~ "private-testing"
  end

  defp citation(source) do
    %{
      "subject" => "Live Emisar monitoring coverage",
      "relation" => "supports",
      "source_ref" => source,
      "observation" => "Read-only alert policy inspection succeeded.",
      "supersedes" => []
    }
  end

  defp bound_options! do
    suffix = Ecto.UUID.generate()

    assert {:ok, transition} =
             Episodes.apply(
               Fixtures.admit_input(%{
                 episode_id: Ecto.UUID.generate(),
                 episode_key: "evidence-source:#{suffix}",
                 native_input_id: "source:#{suffix}",
                 turn_ref: "turn:#{suffix}",
                 execution_mode: :shadow
               })
             )

    assert {:ok, _} =
             WorkSessions.pin_episode(
               transition.episode.id,
               "test-policy",
               String.duplicate("a", 64),
               repository_ref: "ryker"
             )

    assert {:ok, claim} = Custody.claim_next("worker:#{suffix}", 60)

    %{
      binding: %{
        episode: claim.episode,
        session: claim.session,
        turn: claim.turn,
        state_token: Records.token(claim.turn)
      }
    }
  end
end
