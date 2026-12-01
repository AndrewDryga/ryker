defmodule Ryker.ControlPlane.GitHubNames do
  @moduledoc """
  GitHub names in the console. Current views read the last observed login
  for each account. Historical views use the login from their own evidence.
  """
  alias Ryker.Ingress
  alias Ryker.Repo

  @doc "Resolves the requested accounts together using Ryker's retained sender metadata."
  def read(refs) do
    accounts = refs |> Enum.map(&account_ref/1) |> Enum.reject(&is_nil/1) |> Enum.uniq()

    case accounts do
      [] ->
        %{}

      accounts ->
        accounts |> Ingress.Inbox.Entry.Query.github_actor_logins() |> Repo.all() |> Map.new()
    end
  end

  @doc "The numeric account reference used by GitHub ingress, also kept inside person references."
  def account_ref("github:user:github-user:" <> id), do: "github-user:" <> id
  def account_ref("github:bot:github-user:" <> id), do: "github-user:" <> id
  def account_ref("github-user:" <> _id = ref), do: ref
  def account_ref(_ref), do: nil

  @doc "A visible username, or a readable label for an account with no recorded login."
  def label(_ref, login) when is_binary(login), do: "@" <> login
  def label(ref, nil), do: if(account_ref(ref), do: "GitHub user", else: ref)
end
