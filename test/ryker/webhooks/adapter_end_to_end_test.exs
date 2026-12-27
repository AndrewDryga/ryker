defmodule Ryker.Webhooks.AdapterEndToEndTest do
  use Ryker.DataCase, async: true
  import Plug.Conn
  import Plug.Test
  alias Ryker.Ingress.Inbox
  alias Ryker.Webhooks.{Route, Router}

  @now ~U[2026-09-04 08:00:00Z]
  @secret "a-secret-token-long-enough"
  @hmac_secret "a-webhook-hmac-secret-that-is-long-enough"

  test "one Grafana delivery atomically records every alert without Ryker event headers" do
    route = route!(%{kind: :grafana, group_by_labels: ["cluster", "service"]})

    body =
      Jason.encode!(%{
        "status" => "firing",
        "groupKey" => "group:api",
        "commonLabels" => %{"cluster" => "va1", "service" => "api"},
        "alerts" => [
          alert("HighErrors", "errors", "2026-09-04T07:55:00Z"),
          alert("Readiness", "ready", "2026-09-04T07:56:00Z")
        ]
      })

    first = request("grafana", route, body)
    assert first.status == 202
    response = Jason.decode!(first.resp_body)
    assert response["count"] == 2
    assert response["status"] == "recorded"
    assert length(response["input_refs"]) == 2

    entries =
      Enum.map(response["input_refs"], fn ref ->
        assert {:ok, entry} = Inbox.fetch(ref)
        entry
      end)

    assert Enum.map(entries, & &1.revision) == [1, 1]

    assert entries
           |> Enum.map(& &1.content["payload"]["correlation_key"])
           |> Enum.uniq()
           |> length() == 1

    retry = request("grafana", route, body)
    assert retry.status == 202
    assert Jason.decode!(retry.resp_body)["status"] == "duplicate"
  end

  # Past 40,000 bytes a delivery was refused for good, and a Grafana group of
  # about sixty alerts is that big: the alerts of the incident that mattered
  # most never arrived (2026-10-04 review).
  test "a Grafana burst of a hundred alerts is taken whole" do
    route = route!(%{kind: :grafana, group_by_labels: ["cluster"]})

    # Each alert as Grafana sends it, with its links and value.
    alerts =
      for index <- 1..100 do
        node = "node-#{index}.va1.internal:9100"

        "NodeDown"
        |> alert("node-#{index}", "2026-09-04T07:55:00Z")
        |> Map.merge(%{
          "dashboardURL" => "https://grafana.example/d/nodes?var-instance=#{node}",
          "endsAt" => "0001-01-01T00:00:00Z",
          "generatorURL" => "https://grafana.example/alerting/grafana/node-down/view",
          "panelURL" => "https://grafana.example/d/nodes?viewPanel=4&var-instance=#{node}",
          "silenceURL" =>
            "https://grafana.example/alerting/silence/new?matcher=instance%3D#{node}",
          "valueString" => "[ var='A' labels={instance=#{node}} value=0 ]"
        })
        |> update_in(
          ["labels"],
          &Map.merge(&1, %{"instance" => node, "job" => "node", "severity" => "critical"})
        )
        |> update_in(
          ["annotations"],
          &Map.merge(&1, %{
            "description" => "#{node} has not answered its scrape for five minutes.",
            "runbook_url" => "https://runbooks.example/node-down"
          })
        )
      end

    body =
      Jason.encode!(%{
        "status" => "firing",
        "groupKey" => "group:va1",
        "commonLabels" => %{"cluster" => "va1"},
        "alerts" => alerts
      })

    assert byte_size(body) > 40_000

    conn = request("grafana", route, body)
    assert conn.status == 202, conn.resp_body
    assert Jason.decode!(conn.resp_body)["count"] == 100
  end

  # A repeat with a changed group message rolled back new alerts alongside it.
  test "changing a group message when another alert fires cannot drop the second alert" do
    route = route!(%{kind: :grafana, group_by_labels: ["cluster", "service"]})
    a = alert("HighErrors", "errors", "2026-09-04T07:55:00Z")
    b = alert("Readiness", "ready", "2026-09-04T07:56:00Z")
    envelope = %{"status" => "firing", "groupKey" => "group:api"}
    first = Map.merge(envelope, %{"alerts" => [a], "message" => a["annotations"]["summary"]})

    second =
      Map.merge(envelope, %{
        "alerts" => [a, b],
        "message" => a["annotations"]["summary"] <> " " <> b["annotations"]["summary"]
      })

    first_ref = request("grafana", route, Jason.encode!(first)) |> response_ref()
    conn = request("grafana", route, Jason.encode!(second))
    assert conn.status == 202
    assert Repo.aggregate(Inbox.Entry, :count) == 2
    assert request("grafana", route, Jason.encode!(%{second | "alerts" => [b, a]})).status == 202
    assert Repo.aggregate(Inbox.Entry, :count) == 2
    assert request("grafana", route, Jason.encode!(first)).status == 202
    assert {:ok, original} = Inbox.fetch(first_ref)
    assert original.content["payload"]["summary"] == first["message"]

    changed = put_in(a, ["labels", "severity"], "critical")

    assert request("grafana", route, Jason.encode!(%{second | "alerts" => [b, changed]})).status ==
             409

    updated = put_in(a, ["annotations", "description"], "Readiness")

    assert request("grafana", route, Jason.encode!(%{second | "alerts" => [b, updated]})).status ==
             202

    assert Repo.aggregate(Inbox.Entry, :count) == 3
  end

  # A valid map whose normalized content exceeded the ingress budget raised in the adapter.
  test "a large normalized alert is refused cleanly before recording its siblings" do
    route = route!(%{kind: :grafana, group_by_labels: []})
    first = alert("HighErrors", "errors", "2026-09-04T07:55:00Z")
    labels = Map.new(1..60, &{"label-#{&1}", String.duplicate("a", 1_000)})
    second = alert("Readiness", "ready", "2026-09-04T07:56:00Z") |> Map.put("labels", labels)
    body = Jason.encode!(%{"status" => "firing", "alerts" => [first, second]})
    assert request("grafana", route, body).status == 400
    assert Repo.aggregate(Inbox.Entry, :count) == 0
  end

  test "Grafana firing and resolved deliveries retain one stable item with ordered revisions" do
    route = route!(%{kind: :grafana, group_by_labels: []})

    firing =
      Jason.encode!(%{
        "status" => "firing",
        "alerts" => [alert("DiskFull", "same", "2026-09-04T07:55:00Z")]
      })

    resolved =
      Jason.encode!(%{
        "status" => "resolved",
        "alerts" => [
          alert("DiskFull", "same", "2026-09-04T07:55:00Z")
          |> Map.put("status", "resolved")
          |> Map.put("endsAt", "2026-09-04T08:05:00Z")
        ]
      })

    first_ref = request("grafana", route, firing) |> response_ref()
    second_ref = request("grafana", route, resolved) |> response_ref()
    assert {:ok, first} = Inbox.fetch(first_ref)
    assert {:ok, second} = Inbox.fetch(second_ref)

    assert first.native_input_id == second.native_input_id
    assert first.revision == 1
    assert second.revision == 2
    assert second.content["payload"]["status"] == "resolved"
  end

  test "a repeated Grafana fingerprint with a new start time opens a distinct alert cycle" do
    route = route!(%{kind: :grafana, group_by_labels: []})

    first =
      Jason.encode!(%{
        "status" => "firing",
        "alerts" => [alert("DiskFull", "reused", "2026-09-04T07:55:00Z")]
      })

    second =
      Jason.encode!(%{
        "status" => "firing",
        "alerts" => [alert("DiskFull", "reused", "2026-09-04T08:10:00Z")]
      })

    first_ref = request("grafana", route, first) |> response_ref()
    second_ref = request("grafana", route, second) |> response_ref()
    assert {:ok, first_entry} = Inbox.fetch(first_ref)
    assert {:ok, second_entry} = Inbox.fetch(second_ref)

    refute first_entry.native_input_id == second_entry.native_input_id
    refute first_entry.event_ref == second_entry.event_ref
    assert first_entry.revision == 1
    assert second_entry.revision == 1
  end

  test "mapped JSON uses configured occurrence and item paths while retaining host routing" do
    route =
      route!(%{
        kind: :mapped_json,
        group_by_labels: ["service"],
        mapping: %{
          event_id: "event.id",
          incident_id: "incident.id",
          labels: "labels",
          status: "incident.state",
          summary: "message",
          title: "incident.title"
        }
      })

    body =
      Jason.encode!(%{
        "event" => %{"id" => "evt-1"},
        "incident" => %{
          "id" => "checkout-7",
          "state" => "triggered",
          "title" => "Checkout latency"
        },
        "labels" => %{"service" => "checkout"},
        "message" => "p99 exceeded",
        "destination" => "attacker-selected"
      })

    ref = request("mapped", route, body) |> response_ref()
    assert {:ok, entry} = Inbox.fetch(ref)
    assert entry.destination_conversation_ref == "slack:TD5D0E5FC8A18:C456"
    assert entry.content["payload"]["external_event_id"] == "evt-1"
    assert entry.content["payload"]["status"] == "firing"
    refute Map.has_key?(entry.content["payload"], "destination")
  end

  test "a provider-derived identity remains bound to the exact HMAC-authenticated body" do
    route =
      route!(
        %{kind: :grafana, group_by_labels: []},
        {:hmac_sha256, Ryker.Secret.new(@hmac_secret)}
      )

    body =
      Jason.encode!(%{
        "status" => "firing",
        "alerts" => [alert("HighErrors", "signed", "2026-09-04T07:55:00Z")]
      })

    signature = hmac_signature(route.name, body)
    assert hmac_request(route, body, signature).status == 202

    tampered = body <> " "
    assert hmac_request(route, tampered, signature).status == 401
  end

  defp request(_name, route, body) do
    conn(:post, "/v1/hooks/#{route.name}", body)
    |> put_req_header("content-type", "application/json")
    |> put_req_header("authorization", "Bearer #{@secret}")
    |> Router.call(Router.init(now: fn -> @now end, routes: %{route.name => route}))
  end

  defp response_ref(conn) do
    assert conn.status == 202
    Jason.decode!(conn.resp_body)["input_ref"]
  end

  defp alert(name, fingerprint, starts_at) do
    %{
      "annotations" => %{"summary" => name},
      "fingerprint" => fingerprint,
      "labels" => %{"alertname" => name},
      "startsAt" => starts_at,
      "status" => "firing"
    }
  end

  defp hmac_request(route, body, signature) do
    conn(:post, "/v1/hooks/#{route.name}", body)
    |> put_req_header("content-type", "application/json")
    |> put_req_header("x-responder-timestamp", Integer.to_string(DateTime.to_unix(@now)))
    |> put_req_header("x-responder-signature", signature)
    |> Router.call(Router.init(now: fn -> @now end, routes: %{route.name => route}))
  end

  defp hmac_signature(route_name, body) do
    timestamp = Integer.to_string(DateTime.to_unix(@now))
    signed = Enum.join([timestamp, "/v1/hooks/#{route_name}", "", "", "", "", "", body], "\n")
    digest = :crypto.mac(:hmac, :sha256, @hmac_secret, signed)
    "v1=" <> Base.encode16(digest, case: :lower)
  end

  defp route!(adapter, auth \\ {:bearer, Ryker.Secret.new(@secret)}) do
    assert {:ok, route} =
             Route.new(%{
               adapter: adapter,
               auth: auth,
               destination: %{
                 conversation_ref: "slack:TD5D0E5FC8A18:C456",
                 thread_ref: nil,
                 transport: "slack"
               },
               name: "monitoring"
             })

    route
  end
end
