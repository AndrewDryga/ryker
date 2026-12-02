Code.require_file("worker-pool.exs", __DIR__)
ExUnit.start()

defmodule Ryker.WorkerPoolTest do
  use ExUnit.Case, async: true
  alias Ryker.WorkerPool, as: Pool

  @old "2836a6252cd9deba76d699f58cc03b9a94c9c973924e95eec709de73189dd485"
  @current "ff80a085543eaca2b235e788b2bfe502c0ac381b23f9039d057098dd6e392713"
  @image "ryker-coop:11111111-aaaaaaaa"
  @replacement "ryker-coop:22222222-bbbbbbbb"
  @instant "2026-11-03T10:00:00Z"

  defp open(raw \\ "", digest \\ @current),
    do:
      Pool.command(nil, "open", [
        raw,
        "/checkout",
        "selected",
        "ssh://docker-host",
        "engine",
        digest
      ])
      |> elem(0)

  defp step(state, op, args \\ []), do: Pool.command(state, op, args) |> elem(0)
  defp get(state, op, args \\ []), do: Pool.command(state, op, args) |> elem(1)

  defp heartbeat do
    %{
      "state" => "eligible",
      "workspace" => "ryker-compose",
      "age" => 1,
      "protocol" => "2",
      "admission_stopped_by" => "operator:worker-pool",
      "admission_stopped_at" => @instant,
      "capacity" => %{
        "state" => "eligible",
        "session_slots_free" => 1,
        "turn_slots_free" => 1,
        "workspace_slots_free" => 1
      },
      "capabilities" =>
        for(name <- ~w(controller-tools model-proxy), do: %{"name" => name, "version" => "1"})
    }
  end

  test "a version-3 Mac or remote pool keeps its endpoint, image history, receipt and owner" do
    original =
      open("", @old)
      |> Map.merge(%{
        "phase" => "activating",
        "activation_hold" => @instant,
        "previous_image" => @image,
        "upgrade_image" => @replacement,
        "previous_audit" => ["retained"]
      })

    assert open(JSON.encode!(original)) == Map.put(original, "configuration", @current)
    assert_raise RuntimeError, fn -> open(JSON.encode!(original), "another-recipe") end

    for {key, value} <- [
          {"version", 2},
          {"context", nil},
          {"controller_context", "foreign"},
          {"repository", "/other"},
          {"daemon", "other"},
          {"worker", "other"},
          {"workspace", "other"}
        ] do
      assert_raise RuntimeError, fn -> open(JSON.encode!(Map.put(original, key, value))) end
    end
  end

  test "only the exact set of the pool's labelled local volumes may be used or adopted" do
    state = open()
    names = ~w(ryker-worker_state ryker-worker_docker)

    records =
      for name <- names,
          do: %{
            "Name" => name,
            "Driver" => "local",
            "Options" => nil,
            "Labels" => %{"io.ryker.worker-pool.owner" => state["owner"]}
          }

    assert get(state, "volumes", [JSON.encode!(records) | names]) == ""

    for bad <- [
          tl(records),
          records ++ records,
          [Map.put(hd(records), "Labels", %{}) | tl(records)],
          [Map.put(hd(records), "Options", %{"device" => "/another"}) | tl(records)],
          [Map.put(hd(records), "Driver", "network") | tl(records)]
        ] do
      assert_raise RuntimeError, fn -> get(state, "volumes", [JSON.encode!(bad) | names]) end
    end
  end

  test "admission requires fresh capacity, the two worker capabilities and all configured model accounts" do
    state = open()
    worker = heartbeat()
    assert get(state, "eligible", [JSON.encode!(worker), "held"]) == "yes"

    for {key, value} <- [
          {"age", nil},
          {"age", 60},
          {"age", -1},
          {"state", "revoked"},
          {"workspace", "another"},
          {"protocol", "1"},
          {"drain_requested_at", @instant},
          {"capabilities", []},
          {"admission_stopped_at", nil},
          {"capacity", Map.put(worker["capacity"], "turn_slots_free", 0)}
        ] do
      assert get(state, "eligible", [JSON.encode!(Map.put(worker, key, value)), "held"]) == "no"
    end

    accounts = ~s({"codex@default":{"state":"configured"},"claude@paid":{"state":"missing"}})
    assert get(state, "accounts", [accounts]) == "claude@paid"
    assert_raise RuntimeError, fn -> get(state, "accounts", ["{}"]) end
    assert_raise RuntimeError, fn -> get(state, "accounts", [~s({"not an account":{}})]) end
  end

  test "controller timestamps and JSON columns decode to the same UTC receipts across retries" do
    raw =
      heartbeat()
      |> Map.put("admission_stopped_at", "2026-11-03T10:00:00")
      |> Map.update!("capacity", &JSON.encode!/1)
      |> Map.update!("capabilities", &JSON.encode!/1)

    assert get(open(), "worker", [JSON.encode!(raw)]) |> JSON.decode!() == heartbeat()
    assert get(open(), "worker", [""]) == "null"

    assert_raise RuntimeError, fn ->
      get(open(), "worker", [JSON.encode!(Map.put(raw, "capacity", "[]"))])
    end
  end

  test "enrollment reuses an unexpired token and preserves the operator's admission after activation" do
    state = open()
    assert get(state, "enroll") == "held"
    expires = DateTime.utc_now() |> DateTime.add(120, :second) |> DateTime.to_iso8601()
    state = step(state, "token-issued", [expires])
    assert get(state, "enroll") == "reuse"
    assert get(step(state, "enrolled"), "enroll") == "held"
    assert get(%{state | "phase" => "active", "token_expires_at" => 0}, "enroll") == "active"
    refute get(state, "state") =~ "enrollment-token"
  end

  test "activation persists intent before releasing the exact hold and survives interrupted retention" do
    state = step(open(), "qualified")
    worker = heartbeat()

    assert_raise RuntimeError, fn ->
      step(state, "activate-intent", [
        JSON.encode!(Map.put(worker, "admission_stopped_by", "other"))
      ])
    end

    activating = step(state, "activate-intent", [JSON.encode!(worker)])
    assert activating["phase"] == "activating" and activating["activation_hold"] == @instant
    assert get(activating, "activation-release", [JSON.encode!(worker)]) == @instant

    assert get(activating, "activation-release", [
             JSON.encode!(Map.delete(worker, "admission_stopped_at"))
           ]) == ""

    assert_raise RuntimeError, fn ->
      get(activating, "activation-release", [
        JSON.encode!(Map.put(worker, "admission_stopped_at", "2026-11-03T10:00:01Z"))
      ])
    end

    active = step(activating, "activated")
    assert get(active, "activation-release", [JSON.encode!(worker)]) == ""
    refute active["retained_admission_stopped"]
    assert step(active, "retained")["retained_admission_stopped"]
  end

  test "a lost drain acknowledgement can release only the exact receipt saved for this upgrade" do
    state = step(open(), "drain-intent")
    owner = state["upgrade_drain"]["actor"]
    assert get(state, "drain-request", [JSON.encode!(heartbeat())]) == owner

    held =
      Map.merge(heartbeat(), %{"drain_requested_by" => owner, "drain_requested_at" => @instant})

    assert get(state, "drain-request", [JSON.encode!(held)]) == ""

    assert_raise RuntimeError, fn ->
      step(state, "drained", ["{}", ~s({"status":"duplicate"})])
    end

    recorded = step(state, "drained", [JSON.encode!(held), ""])
    assert recorded["upgrade_drain"]["at"] == @instant
    # PostgreSQL and the release can spell one instant differently.
    assert get(recorded, "drain-release", [
             JSON.encode!(Map.put(held, "drain_requested_at", "2026-11-03T10:00:00+00:00"))
           ]) ==
             owner <> "\t" <> @instant

    for {key, value} <- [
          {"drain_requested_by", "operator:someone"},
          {"drain_requested_at", "2026-11-03T10:00:01Z"}
        ] do
      assert_raise RuntimeError, fn ->
        get(recorded, "drain-release", [JSON.encode!(Map.put(held, key, value))])
      end
    end

    assert get(recorded, "drain-release", [JSON.encode!(heartbeat())]) == ""
    refute step(recorded, "resumed")["upgrade_drain"]
  end

  test "current, rollback and interrupted replacements remain protected until the replacement qualifies" do
    state = step(open(), "initial-image", [@image]) |> step("replacement", [@replacement])
    assert get(state, "pins") |> String.split() == [@image, @replacement]
    pinned = step(state, "pin", [@replacement, @image])
    assert pinned["previous_image"] == @image
    refute pinned["upgrade_image"]
    assert step(pinned, "pin", [@replacement, @replacement])["previous_image"] == @image
    assert_raise RuntimeError, fn -> step(state, "replacement", ["unrelated:latest"]) end
    assert_raise RuntimeError, fn -> get(open(), "pins") end
  end

  test "maintenance still reports an unavailable active worker" do
    state = Map.put(open(), "phase", "active")
    assert get(state, "maintained", ["null"]) =~ "not reporting fresh eligible capacity"
    assert get(state, "maintained", [JSON.encode!(heartbeat())]) == ""
  end
end
