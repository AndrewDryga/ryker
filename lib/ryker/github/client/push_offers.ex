defmodule Ryker.GitHub.Client.PushOffers do
  @moduledoc "Read the offer exactly as the maintainer saw it and the humans who reacted to it."
  alias Ryker.GitHub
  alias Ryker.GitHub.Client.{CIRepair, Transport}
  alias Ryker.GitHub.{InertText, Publisher}

  def current_head(configured, offer) do
    with {:ok, pull} <-
           CIRepair.identity(
             configured.read,
             configured.repository_full_name,
             offer.repository_id,
             offer.number
           ) do
      if pull["state"] == "open" and pull["head"] == offer.expected_head and
           pull["head_repository_id"] == offer.repository_id and
           "refs/heads/" <> pull["branch"] == offer.target["head_ref"] and
           "refs/heads/" <> pull["base_branch"] == offer.target["base_ref"],
         do: :ok,
         else: {:error, :offer_stale}
    end
  end

  def posted(configured, offer, comment_id) do
    path = "/repos/#{configured.repository_full_name}/issues/comments/#{comment_id}"

    expected =
      InertText.inert(offer.question) <>
        "\n\n" <> Publisher.marker("github-push-offer:#{offer.id}:question")

    actor = configured.binding.ryker_actor_id

    with {:ok, response} <- Transport.request(configured.read, :get, path, nil) do
      case response do
        %{
          status: 200,
          body: %{
            "id" => ^comment_id,
            "body" => ^expected,
            "user" => %{"id" => ^actor, "type" => "Bot"},
            "created_at" => timestamp
          }
        } ->
          comment_time(timestamp)

        %{status: code} when code in [200, 404, 410] ->
          {:error, :offer_stale}

        other ->
          Transport.error(other)
      end
    end
  end

  defp comment_time(timestamp) do
    case DateTime.from_iso8601(timestamp) do
      {:ok, at, _offset} -> {:ok, at}
      _invalid -> {:error, :offer_stale}
    end
  end

  def approver(configured, offer) do
    page = offer.reaction_page

    path =
      "/repos/#{configured.repository_full_name}/issues/comments/#{offer.comment_id}/reactions?content=%2B1&per_page=10&page=#{page}"

    with {:ok, response} <- Transport.request(configured.read, :get, path, nil) do
      case response do
        %{status: 200, body: reactions} when is_list(reactions) ->
          continue_reactions(authorize_reactions(configured, reactions), length(reactions), page)

        %{status: code} when code in [404, 410] ->
          {:error, :offer_stale}

        other ->
          Transport.error(other)
      end
    end
  end

  defp continue_reactions(:none, 10, page), do: {:next_page, page + 1}
  defp continue_reactions(result, _count, _page), do: result

  defp authorize_reactions(configured, reactions) do
    Enum.reduce_while(reactions, :none, fn
      %{"content" => "+1", "user" => %{"type" => "User", "id" => id, "login" => login} = user},
      _acc
      when is_integer(id) and id > 0 and is_binary(login) ->
        case GitHub.RepositoryAccess.authorize(
               configured.binding,
               %{"sender" => user},
               configured.access_http,
               minimum_role: :maintain,
               requester: configured.read.requester
             ) do
          :ok -> {:halt, {:ok, %{id: id, login: login}}}
          {:error, :actor_not_authorized} -> {:cont, :none}
          {:error, reason} -> {:halt, {:error, reason}}
        end

      _other, _acc ->
        {:cont, :none}
    end)
  end
end
