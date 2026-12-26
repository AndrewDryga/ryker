defmodule Ryker.ControlPlane.EpisodeTrace.CaseFile do
  @moduledoc """
  The conversation the episode is about, as a reader sees it: the messages
  that came in with their retained bodies and provenance, the replies that
  went out, and the heading the whole page carries.
  """
  alias Ryker.ControlPlane.{ConsolePeople, EpisodeTrace, GitHubNames, Paths, ProviderMessage}
  alias Ryker.ControlPlane.EpisodeTrace.Attachments
  alias Ryker.ControlPlane.{SlackMarkdown, SourceText}
  alias Ryker.Delivery
  alias Ryker.Episodes
  alias Ryker.GitHub
  alias Ryker.Ingress
  alias Ryker.InspectionRedactor
  alias Ryker.Repo
  alias Ryker.Slack
  alias Ryker.Text
  alias Ryker.Work

  @message_limit 20

  @doc """
  The case file: the latest messages and replies in display order, the
  page's title and repository, and whether a reply is still owed.
  """
  def build(%Episodes.Episode{id: episode_id} = episode, turns, sessions, disclosed) do
    options = [
      secrets: InspectionRedactor.configured_secrets(),
      max_bytes: 12_000,
      disclosed: disclosed
    ]

    base = EpisodeTrace.Query.messages(episode_id)

    messages =
      base
      |> EpisodeTrace.Query.ordered_by_occurred_at_desc()
      |> EpisodeTrace.Query.limit_to(@message_limit)
      |> Repo.all()
      |> Enum.reverse()
      |> Enum.map(&case_message(&1, options))

    first =
      if length(messages) < @message_limit do
        List.first(messages)
      else
        oldest =
          base
          |> EpisodeTrace.Query.ordered_by_occurred_at()
          |> EpisodeTrace.Query.limit_to(1)
          |> Repo.peek()

        if oldest, do: case_message(oldest, options)
      end

    # The timeline shows each revision where it happened: the message as it was
    # sent, and an edit or deletion at the time it was made. The case file above
    # still reads as the conversation does now.
    revisions = episode_id |> revisions() |> Enum.map(&revision_message(&1, options))

    attachments = Attachments.by_turn(episode, turns)

    replies =
      ((turns |> Enum.flat_map(&case_reply(&1, options, attachments))) ++
         case_questions(episode_id, options))
      |> Enum.sort_by(& &1.at, DateTime)
      |> Enum.take(-20)

    updates = case_updates(episode_id, options)
    latest_reply = List.last(replies)
    current_turn = List.last(turns)

    task_session = task_session(current_turn, sessions)

    # The name Work gave the episode says what it became; a task's own title
    # and the first message are what is left before any turn has named it.
    {title_kind, title} =
      cond do
        title = episode_title(episode_id) -> {:episode, title}
        title = task_title(task_session) -> {:task, title}
        true -> {:request, input_title(first)}
      end

    %{
      title: title,
      title_kind: title_kind,
      expired_at: Enum.find_value(messages, & &1.expired_at),
      messages: messages,
      repository: case_repository(task_session, first),
      reply: latest_reply && latest_reply.text,
      reply_status: latest_reply && latest_reply.status,
      reply_request_id: latest_reply && latest_reply.id,
      awaiting_reply: awaiting_reply?(episode, latest_reply, current_turn),
      conversation:
        Enum.sort_by(
          revisions ++ Enum.filter(replies, & &1.delivered) ++ updates,
          & &1.at,
          DateTime
        )
    }
  end

  defp awaiting_reply?(%{owner_ref: "routing-question:" <> _}, reply, _turn),
    do: is_nil(reply) or not reply.delivered

  defp awaiting_reply?(_episode, _reply, turn), do: is_nil(turn) or is_nil(turn.delivery_document)

  defp case_questions(episode_id, options) do
    episode_id
    |> Delivery.RoutingResponse.Query.clarifications_of_episode()
    |> Repo.all()
    |> Enum.map(fn response ->
      artifact = InspectionRedactor.artifact(response.document["message"], options)

      %{
        id: response.id,
        owner: {:input, response.input_id},
        at: Delivery.RoutingResponse.timeline_at(response),
        actor: "Ryker",
        title: "Clarification",
        delivery_ref: response.delivery_ref,
        delivered: response.status == :delivered,
        status:
          case response.status do
            :pending -> "Sending question"
            :blocked -> "Question delivery unconfirmed"
            :delivered -> "Question sent"
            :cancelled -> "Question cancelled"
            :superseded -> "Question superseded"
          end,
        text: artifact.text,
        available: artifact.state == :retained,
        attachments: [],
        href: "#request-#{response.input_id}"
      }
    end)
  end

  @doc """
  The case file with the messages no inbox row holds (`Ryker.ControlPlane.EpisodeTrace.Input.admitted/2`)
  in its conversation, where they came.
  """
  def with_admitted(case_file, []), do: case_file

  def with_admitted(case_file, messages),
    do: %{
      case_file
      | conversation: Enum.sort_by(case_file.conversation ++ messages, & &1.at, DateTime)
    }

  # The updates the Work model posted while it worked, where they reached the
  # conversation: before the answer of their turn, which is accepted only once
  # every update is delivered.
  defp case_updates(episode_id, options) do
    episode_id
    |> Delivery.PlatformAction.Query.by_episode_id()
    |> Delivery.PlatformAction.Query.by_tool(:post_slack_update)
    |> Delivery.PlatformAction.Query.by_status(:delivered)
    |> Delivery.PlatformAction.Query.delivered()
    |> Delivery.PlatformAction.Query.ordered_by_delivered_at_desc()
    |> Delivery.PlatformAction.Query.limit_to(20)
    |> Repo.all()
    |> Enum.reverse()
    |> Enum.map(fn action ->
      artifact = InspectionRedactor.artifact(action.document["message"], options)

      %{
        id: action.id,
        owner: {:turn, action.turn_id},
        at: action.delivered_at,
        actor: "Ryker",
        title: "Message sent to #{EpisodeTrace.Step.platform(action.transport)}",
        update: true,
        delivery_ref: action.action_ref,
        delivered: true,
        status: "Posted",
        text: artifact.text,
        available: artifact.state == :retained
      }
    end)
  end

  # Every revision this episode admitted, newest twenty, each beside the
  # current revision of its message, which may have arrived anywhere.
  defp revisions(episode_id) do
    episode_id
    |> EpisodeTrace.Query.revisions(20)
    |> Repo.all()
    |> Enum.reverse()
  end

  defp revision_message({entry, current}, options) do
    message = case_message(entry, options)

    case current do
      {id, _kind} when id == entry.id -> message
      {_id, :delete} -> Map.put(message, :status, "Deleted later")
      {_id, _kind} -> Map.put(message, :status, "Replaced by an edit")
    end
  end

  defp task_session(%Work.Turn{operational_pruned_at: nil, session_id: id}, sessions),
    do: Enum.find(sessions, &(&1.id == id and is_map(&1.workspace_task)))

  defp task_session(_, _), do: nil

  defp episode_title(episode_id) do
    case Episodes.RoutingDigests.titles([episode_id]) do
      %{^episode_id => title} -> InspectionRedactor.artifact(title, max_bytes: 240).text
      _untitled -> nil
    end
  end

  defp task_title(%Work.Session{workspace_task: %{"title" => title}}) when is_binary(title),
    do: InspectionRedactor.artifact(title, max_bytes: 240).text

  defp task_title(_), do: nil

  defp input_title(%{available: true, text: text} = first),
    do: first_line(text, first[:workspace])

  defp input_title(_), do: "Untitled request"

  @doc """
  One message as the case file shows it, for a page about that message alone:
  who sent it and when, its retained words and their provenance. `disclosed`
  names the bodies the reader opened.
  """
  @spec input_message(Ingress.Inbox.Entry.t(), MapSet.t()) :: map()
  def input_message(%Ingress.Inbox.Entry{} = input, disclosed) do
    case_message(input,
      secrets: InspectionRedactor.configured_secrets(),
      max_bytes: 12_000,
      disclosed: disclosed
    )
  end

  @doc """
  A message's heading as people read it: its first line, the people and
  channels it mentions named from the Slack directory, never their raw ids.
  """
  @spec message_heading(map()) :: String.t()
  def message_heading(%{available: true, text: text} = message)
      when is_binary(text) and text != "",
      do: first_line(text, message[:workspace])

  def message_heading(_message), do: "Message text no longer available"

  defp first_line(text, workspace) do
    text
    |> String.trim_leading()
    |> String.split("\n", parts: 2)
    |> hd()
    |> SlackMarkdown.plain(workspace)
    |> Text.shorten(120)
  end

  defp case_repository(%Work.Session{repository_ref: ref}, _) when is_binary(ref), do: ref
  defp case_repository(_, first), do: first && first.repository

  @doc "The proposal, approval and failed start of a task that never ran, for a collapsed page."
  def task_start(episode, turn) do
    offer = Repo.peek(EpisodeTrace.Query.task_offer(episode))

    %{
      confirmed: not is_nil(offer) and not is_nil(offer.confirmed_at),
      events:
        Enum.reject(
          [
            offer &&
              %{
                label: "Task proposed",
                at: offer.inserted_at,
                href: Paths.request(offer.episode_id)
              },
            offer && offer.confirmed_at &&
              %{label: "Task approved", at: offer.confirmed_at, href: nil},
            %{
              label: "Couldn't start: code-editing setup needs attention",
              at: turn.cancelled_at || turn.updated_at,
              href: nil
            }
          ],
          &is_nil/1
        )
    }
  end

  defp case_reply(
         %{operational_pruned_at: nil, delivery_document: %{"message" => text}} = turn,
         options,
         attachments
       )
       when is_binary(text) do
    artifact = InspectionRedactor.artifact(text, options)

    [
      %{
        id: turn.id,
        owner: {:turn, turn.id},
        at: turn.delivered_at || turn.accepted_at || turn.inserted_at,
        actor: "Ryker",
        delivery_ref: turn.delivery_ref,
        delivered: not is_nil(turn.delivered_at),
        status: case_reply_status(turn),
        text: artifact.text,
        available: artifact.state == :retained,
        attachments: Map.get(attachments, turn.id, []),
        href: "#request-#{turn.id}"
      }
    ]
  end

  defp case_reply(_, _, _), do: []

  defp github_notice(%{operational_pruned_at: nil, source_kind: "github", content: content}) do
    GitHub.Input.timeline_notice(content)
  end

  defp github_notice(_input), do: nil

  defp case_message(input, options) do
    expired = not is_nil(input.operational_pruned_at)

    notice = github_notice(input)

    text =
      cond do
        expired -> nil
        notice -> GitHub.Input.notice_summary(notice)
        input.event_kind == :delete -> "Message deleted"
        true -> SourceText.from_content(input.content)
      end

    redaction = Keyword.put(options, :expired, expired)
    artifact = InspectionRedactor.artifact(text, redaction)

    %{
      id: input.id,
      owner: {:input, input.id},
      at: input.occurred_at,
      transport: input.destination_transport,
      github_notice: notice && GitHub.Input.notice_title(notice),
      # "User" told a reader nothing they could act on. Slack writes a person as
      # @name, so the page does too, linked to their Slack profile and never as
      # a raw ID; an app or a bot there is named by Slack as well.
      actor: actor_label(input),
      person: slack_person(input),
      # People mentioned in the text are named while the card is drawn; the
      # names known then are part of the card, so a later one redraws it.
      names: Slack.Names.revision(),
      display_actor: slack_actor(input, options),
      actor_ref: input.actor_ref,
      workspace: if(input.source_kind == "slack", do: input.source_ref),
      text: artifact.text,
      available: artifact.state == :retained,
      repository: input.repository_ref,
      expired_at: input.operational_pruned_at,
      href: Paths.request(input.id),
      event_kind: input.event_kind,
      answer: button_answer?(input.content),
      provider:
        if(is_nil(input.operational_pruned_at),
          do: ProviderMessage.recognize(input.source_kind, input.content)
        ),
      details: input_details(input, options)
    }
  end

  defp slack_person(%{actor_kind: :user, source_kind: "slack"} = input),
    do: Slack.Names.person(input.source_ref, input.actor_ref)

  defp slack_person(_input), do: nil

  # App IDs cannot be resolved by the people/channel directory. Slack already
  # names the sender in its retained event; use that revision, never a later
  # message's identity or a guessed name derived from its notification text.
  defp slack_actor(
         %{source_kind: "slack", actor_kind: kind, operational_pruned_at: nil} = input,
         options
       )
       when kind in [:app, :bot] do
    name = slack_sender_name(input.source_envelope)
    redaction_options = Keyword.put(options, :max_bytes, 160)
    artifact = InspectionRedactor.artifact(name, redaction_options)

    case artifact do
      %{state: :retained, text: text} when is_binary(text) and text != "" ->
        # Never wait for directory I/O while rendering. The cache checks this
        # atomically, so historical metadata cannot replace a current name.
        Slack.Names.remember_unresolved([{input.source_ref, input.actor_ref, text}])

        text

      _unavailable ->
        actor_label(input)
    end
  end

  defp slack_actor(%{source_kind: "slack", actor_kind: kind} = input, _options)
       when kind in [:app, :bot],
       do: actor_label(input)

  defp slack_actor(_input, _options), do: nil

  defp slack_sender_name(%{"subtype" => "message_changed", "message" => message}),
    do: slack_sender_name(message)

  defp slack_sender_name(%{} = envelope) do
    profile = envelope["bot_profile"]
    profile_name = if is_map(profile), do: profile["name"]

    [envelope["username"], profile_name]
    |> Enum.find(&(is_binary(&1) and String.trim(&1) != ""))
  end

  defp slack_sender_name(_envelope), do: nil

  defp actor_label(%{source_kind: "github", actor_ref: "github-user:" <> _id = ref} = input),
    do: GitHubNames.label(ref, input.github_actor_login)

  defp actor_label(%{actor_kind: :user, source_kind: "slack"}), do: "Slack user"

  # A message sent in Chat names its person, as their sign-in named them.
  defp actor_label(%{actor_kind: :user, source_kind: "control_plane", actor_ref: actor}) do
    case ConsolePeople.person(actor) do
      %{name: name} -> name
      nil -> "User"
    end
  end

  defp actor_label(%{actor_kind: :user}), do: "User"
  defp actor_label(%{source_kind: "slack", actor_kind: :app}), do: "Slack app"
  defp actor_label(%{source_kind: "slack", actor_kind: :bot}), do: "Slack bot"
  defp actor_label(_input), do: "Source event"

  # Input records, in the approved order: the raw source envelope, normalized
  # input and original message as independent bodies. Raw is the adapter's
  # payload; normalized is what Ryker made of it. Their names stay distinct.
  defp input_details(input, options) do
    expired = not is_nil(input.operational_pruned_at)
    disclosed = Keyword.get(options, :disclosed, MapSet.new())
    raw_id = "input-#{input.id}-raw"
    normalized_id = "input-#{input.id}-normalized"
    normalized = unless(expired, do: input.content)

    normalized_options =
      Keyword.merge(options,
        expired: expired,
        max_bytes: 64 * 1_024,
        disclosed: MapSet.member?(disclosed, normalized_id)
      )

    %{
      raw: %{
        absent: raw_absent(input),
        artifact_id: raw_id,
        artifact: raw_envelope(input, expired, MapSet.member?(disclosed, raw_id), options)
      },
      normalized: %{
        artifact_id: normalized_id,
        artifact: InspectionRedactor.artifact(normalized, normalized_options)
      }
    }
  end

  # A control-plane input is typed into Ryker itself, so no adapter stands
  # between the person and the record. Reporting that one failed to hand over a
  # payload blamed a hand-over that never happens for this source.
  defp raw_absent(%{source_kind: "control_plane"}),
    do: "This input was submitted directly in the control plane, so no adapter payload exists."

  defp raw_absent(_input) do
    "The adapter did not hand over its source payload for this input, so there is no raw " <>
      "record; the normalized input below is not a substitute."
  end

  defp raw_envelope(_input, true, _disclosed?, _options),
    do: %{state: :expired, text: nil, sha256: nil, bytes: nil, redacted: false, truncated: false}

  defp raw_envelope(%{source_envelope: nil}, _expired, _disclosed?, _options),
    do: %{
      state: :not_recorded,
      text: nil,
      sha256: nil,
      bytes: nil,
      redacted: false,
      truncated: false
    }

  defp raw_envelope(%{source_envelope: %{"omitted" => reason} = marker}, _expired, _d, _options)
       when map_size(marker) <= 3 do
    %{
      state: :omitted,
      reason: reason,
      omitted_bytes: marker["bytes"],
      text: nil,
      sha256: nil,
      bytes: nil,
      redacted: false,
      truncated: false
    }
  end

  defp raw_envelope(%{source_envelope: envelope}, _expired, disclosed?, options) do
    options = Keyword.merge(options, max_bytes: 64 * 1_024, disclosed: disclosed?)
    InspectionRedactor.artifact(envelope, options)
  end

  defp case_reply_status(%{
         delivered_at: %DateTime{},
         external_receipt: %{"message_ref" => "eval-message:" <> _}
       }),
       do: "Response captured in private replay"

  defp case_reply_status(%{delivered_at: %DateTime{}}), do: "Response sent"
  defp case_reply_status(%{accepted_at: %DateTime{}}), do: "Accepted · delivery not confirmed"
  defp case_reply_status(_turn), do: nil

  # A person's click on a question's button, recorded as their answer.
  defp button_answer?(%{"input_request_ref" => _ref, "interaction_kind" => "button"}), do: true
  defp button_answer?(_content), do: false
end
