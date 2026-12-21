defmodule Ryker.CoopFleet.ModelContractsTest do
  use ExUnit.Case, async: true
  alias Ryker.CoopFleet.{ModelContracts, ModelRequest}

  @models "/backend-api/codex/models"
  @plugins "/backend-api/ps/plugins/suggested/codex"

  # The proxy still expected Codex 0.171.0 after the worker moved to 0.177.3.
  # That refused the catalog request the worker makes to discover GPT-6.3 Astra.
  test "ChatGPT model discovery requires the exact query from the pinned Codex client" do
    query = "client_version=0.177.3"

    assert {:ok, %{"AccountHeader" => "Chatgpt-Account-Id", "CredentialFree" => false}} =
             catalog_route(@models, query)

    for refused <- [
          "",
          "client_version=0.171.0",
          "client_version=0.178.0",
          query <> "&extra=1",
          query <> "&" <> query
        ] do
      assert catalog_route(@models, refused) == {:error, :model_route_refused}
    end

    assert ModelContracts.route("codex", "apikey", "GET", "chatgpt.com", @models, query) ==
             {:error, :model_route_refused}

    assert ModelContracts.route("codex", "chatgpt", "POST", "chatgpt.com", @models, query) ==
             {:error, :model_route_refused}
  end

  test "plugin suggestions accept only the two catalog queries from the worker" do
    assert {:ok, _} = catalog_route(@plugins, "scope=GLOBAL")
    assert {:ok, _} = catalog_route(@plugins, "scope=GLOBAL&includeInstalled=false")

    for refused <- [
          "scope=GLOBAL&includeInstalled=true",
          "scope=WORKSPACE&includeInstalled=false",
          "scope=GLOBAL&includeInstalled=false&extra=1"
        ] do
      assert catalog_route(@plugins, refused) == {:error, :model_route_refused}
    end
  end

  test "provider requests can only use lead and role models on their assigned accounts" do
    job = %{
      "targets" => ["codex:gpt-6.3-astra/persistent+fast@work"],
      "preset" => %{
        "roles" => [
          %{"targets" => ["codex:gpt-6.2-sol/ultra@work"]},
          %{"targets" => ["claude:claude-fable-5-2/max@review"]}
        ]
      }
    }

    assert ModelContracts.models(job, "codex", "work") == ["gpt-6.3-astra", "gpt-6.2-sol"]
    assert ModelContracts.models(job, "claude", "review") == ["claude-fable-5-2"]

    for model <- ["gpt-6.3-astra", "gpt-6.2-sol"] do
      body = Jason.encode!(%{"type" => "response.create", "model" => model})
      assert {:ok, %{kind: :create}} = ModelRequest.websocket(job, "codex", "work", body)

      assert ModelRequest.websocket(job, "codex", "review", body) ==
               {:error, :model_target_refused}
    end

    fable = Jason.encode!(%{"model" => "claude-fable-5-2"})
    assert ModelRequest.validate(job, "claude", "review", "/v1/messages", fable) == :ok

    for {provider, account, path, model} <- [
          {"codex", "work", "/v1/responses", "gpt-6.2-astra"},
          {"codex", "review", "/v1/responses", "claude-fable-5-2"},
          {"claude", "work", "/v1/messages", "claude-fable-5-2"},
          {"claude", "review", "/v1/messages", "claude-fable-5-1"}
        ] do
      body = Jason.encode!(%{"model" => model})

      assert ModelRequest.validate(job, provider, account, path, body) ==
               {:error, :model_target_refused}
    end
  end

  defp catalog_route(path, query),
    do: ModelContracts.route("codex", "chatgpt", "GET", "chatgpt.com", path, query)
end
