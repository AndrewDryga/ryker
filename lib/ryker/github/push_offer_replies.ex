defmodule Ryker.GitHub.PushOfferReplies do
  @moduledoc """
  Binds a conversational answer to the exact push question a maintainer saw.

  The model interprets the words. Only a new authenticated human PR comment can
  supply them, and only the host selects the commit, the PR and the actor.
  """
  alias Ryker.CanonicalJSON
  alias Ryker.Episodes
  alias Ryker.GitHub.{Binding, Client, Engagement, PushOffers, RepositoryAccess}
  alias Ryker.Ingress
  alias Ryker.Maps
  alias Ryker.Publication
  alias Ryker.Records
  alias Ryker.Repo
  alias Ryker.StateTools

  @doc "Attaches the actual question and intervening discussion to a signed, current comment."
  def attach(
        %Ingress.Input{actor: %{kind: :user, ref: ref}, event_kind: :message, content: content} =
          input,
        binding,
        lookup,
        history
      ) do
    with {:ok, reply} <- comment(content, ref),
         {:ok, offer} <-
           lookup.(binding.name, binding.repository_id, reply.number, reply.at, reply.id),
         {:ok, discussion} <- history.(offer, reply) do
      question = %{
        "id" => offer.id,
        "comment_id" => offer.comment_id,
        "question" => offer.question,
        "intervening_comments" => discussion
      }

      # Leave room for the offered question even when the PR description alone filled
      # the inbound payload. Keep the human comment intact; never decide on a truncation.
      compact =
        put_in(
          content,
          ["payload", "issue"],
          Map.take(content["payload"]["issue"], ~w(number state pull_request))
        )

      compact = put_in(compact, ["payload", "issue", "pull_request"], %{})
      enriched = Map.put(compact, "push_offer", question)

      case CanonicalJSON.validate(enriched, max_bytes: 49_152) do
        :ok -> {:ok, %{input | content: enriched}}
        {:error, _too_large} -> :none
      end
    else
      :none -> :none
      {:error, reason} when reason in [:offer_unavailable, :reply_changed] -> :none
      {:error, reason} -> {:error, reason}
    end
  end

  def attach(_input, _binding, _lookup, _history), do: :none

  @doc "Apply the model's interpretation to this turn's exact authenticated input."
  def answer(arguments, work, configured) do
    with true <- Maps.exact_keys?(arguments, ~w(instruction_ref decision)),
         decision when decision in ~w(approve keep_trying clarify unrelated) <-
           arguments["decision"],
         {:ok, {entry, _event}} <-
           Records.TaskInstruction.fetch_source(work, arguments["instruction_ref"]),
         %{trusted_binding: %Binding{} = bound, access_http: http} when not is_nil(http) <-
           configured,
         {:ok, offer, reply} <- pending(entry, bound) do
      respond(decision, offer, reply, %{
        work: work,
        instruction: arguments["instruction_ref"],
        entry: entry,
        binding: bound,
        configured: configured
      })
    else
      false -> {:error, :invalid_arguments}
      _ -> {:error, :push_reply_unavailable}
    end
  end

  defp respond("clarify", _offer, _reply, _context),
    do: {:ok, %{"status" => "ask_for_clarification"}}

  defp respond("unrelated", _offer, _reply, _context),
    do: {:ok, %{"status" => "no_push_requested"}}

  defp respond(decision, offer, reply, context) do
    github = %{
      read: context.configured.client,
      binding: context.binding,
      repository_full_name: context.binding.repository_full_name
    }

    with {:ok, _posted_at} <- Client.PushOffers.posted(github, offer, offer.comment_id),
         :ok <- Client.PushOffers.current_head(github, offer),
         {:ok, discussion} <-
           Client.PushReplyDiscussion.read(
             context.configured.client,
             context.binding.repository_full_name,
             offer,
             reply
           ),
         true <- discussion == context.entry.content["push_offer"]["intervening_comments"],
         :ok <-
           RepositoryAccess.authorize(
             context.binding,
             context.entry.content["payload"],
             context.configured.access_http,
             minimum_role: :maintain,
             requester: context.configured.client.requester,
             expected_actor_id: reply.actor.id
           ) do
      Repo.transaction(fn -> decide_current!(offer, decision, reply, context) end)
    else
      {:error, :actor_not_authorized} -> {:error, :push_maintainer_required}
      {:error, reason} -> {:error, reason}
      false -> {:error, :push_reply_unavailable}
    end
  end

  defp decide_current!(offer, decision, reply, context) do
    with :ok <- Records.TaskInstruction.lock_source(context.entry),
         :ok <- lock_conversations(offer, context.work.episode),
         {:ok, current} <-
           StateTools.Binding.fetch_and_lock_current_with_episode(context.work),
         {:ok, {entry, _event}} <-
           Records.TaskInstruction.fetch_source(current, context.instruction),
         true <- Records.TaskInstruction.same_source?(entry, context.entry),
         {:ok, latest, ^reply} <- pending(entry, context.binding),
         true <- latest.id == offer.id,
         :ok <- decide(offer, decision, reply) do
      %{"status" => if(decision == "approve", do: "push_requested", else: "repair_requested")}
    else
      _ -> Repo.rollback(:push_reply_unavailable)
    end
  end

  # Publication acceptance takes the conversation lock before its Episode. A
  # GitHub answer can come from another episode than the original Slack task.
  defp lock_conversations(offer, reply_episode) do
    with {:ok, publication} <-
           Repo.fetch(Publication.Publication.Query.by_id(offer.publication_id)),
         {:ok, task} <- Repo.fetch(Episodes.Episode.Query.by_id(publication.episode_id)) do
      Episodes.ConversationLock.lock_many([
        Publication.Completion.episode_destination(task),
        Publication.Completion.episode_destination(reply_episode)
      ])
    end
  end

  defp decide(offer, "approve", reply), do: PushOffers.decide(offer, :approve, reply.actor)

  defp decide(offer, "keep_trying", reply),
    do: PushOffers.decide(offer, :keep_trying, Map.put(reply.actor, :instruction, reply.text))

  defp pending(
         %Ingress.Inbox.Entry{
           source_kind: "github",
           source_ref: name,
           actor_kind: :user,
           event_kind: :message,
           actor_ref: actor,
           content: %{"push_offer" => %{"id" => id}, "payload" => payload} = content
         } = entry,
         %Binding{name: name} = bound
       ) do
    with :ok <- Binding.authorize_payload(bound, payload),
         {:ok, reply} <- comment(content, actor),
         true <- entry.destination_thread_ref == "github:#{name}:pull:#{reply.number}",
         {:ok, %{id: ^id} = offer} <-
           PushOffers.fetch_open(name, bound.repository_id, reply.number, reply.at, reply.id) do
      {:ok, offer, reply}
    else
      _ -> {:error, :push_reply_unavailable}
    end
  end

  defp pending(_entry, _binding), do: {:error, :push_reply_unavailable}

  defp comment(
         %{
           "event_name" => "issue_comment",
           "payload" => %{
             "action" => "created",
             "issue" => %{"state" => "open", "pull_request" => %{}, "number" => number},
             "sender" => %{"id" => id, "type" => "User", "login" => login},
             "comment" => %{
               "id" => comment_id,
               "created_at" => created,
               "updated_at" => created,
               "body" => text,
               "user" => %{"id" => id, "type" => "User"}
             }
           }
         },
         actor
       )
       when is_integer(comment_id) and comment_id > 0 and is_binary(text) and
              byte_size(text) in 1..8_000 do
    with true <- actor == "github-user:#{id}",
         true <- String.trim(Engagement.strip_quoted_and_code(text)) != "",
         {:ok, at, 0} <- DateTime.from_iso8601(created) do
      {:ok,
       %{
         id: comment_id,
         number: number,
         actor: %{id: id, login: login},
         created: created,
         at: at,
         text: text
       }}
    else
      _ -> :none
    end
  end

  defp comment(_content, _actor), do: :none
end
