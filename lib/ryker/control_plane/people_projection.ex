defmodule Ryker.ControlPlane.PeopleProjection do
  @moduledoc """
  Memory › People (`Ryker.ControlPlane.PeoplePage`): everyone Ryker learned
  something about from what they said about themselves (`Ryker.People`),
  and, for one person, what it learned and where they said it.
  """
  alias Ryker.CanonicalJSON
  alias Ryker.ControlPlane.{ConsolePeople, GitHubNames, Paths}
  alias Ryker.ConversationRef
  alias Ryker.People
  alias Ryker.Slack

  @doc "Everyone Ryker knows something about, most recently heard first."
  @spec list() :: %{people: [map()]}
  def list do
    people = People.people()
    github_names = GitHubNames.read(Enum.map(people, & &1.person_ref))

    %{
      people:
        Enum.map(people, fn person ->
          %{
            person_ref: person.person_ref,
            name: name(person.person_ref, person.conversation_ref, github_names),
            facts: person.facts,
            last_said_at: person.last_said_at
          }
        end)
    }
  end

  @doc "What Ryker knows about one person, or :error when it knows nothing."
  @spec fetch(String.t()) :: {:ok, map()} | :error
  def fetch(person_ref) when is_binary(person_ref) do
    case People.facts(person_ref) do
      [] ->
        :error

      [first | _rest] = facts ->
        {:ok,
         %{
           person_ref: person_ref,
           name: name(person_ref, first.conversation_ref, GitHubNames.read([person_ref])),
           facts: Enum.map(facts, &fact/1),
           last_said_at: facts |> Enum.map(& &1.said_at) |> Enum.max(DateTime)
         }}
    end
  end

  def fetch(_person_ref), do: :error

  @doc """
  One thing Ryker knows, to forget on its own: what was said, whose it is, and
  whether they would have anything left.
  """
  @spec fetch_fact(String.t()) :: {:ok, map()} | :error
  def fetch_fact(fact_id) when is_binary(fact_id) do
    with {:ok, id} <- Ecto.UUID.cast(fact_id),
         {:ok, %{status: :kept} = fact} <- People.fetch_fact(id) do
      facts = People.facts(fact.person_ref)

      {:ok,
       %{
         id: fact.id,
         text: fact.fact,
         text_digest: CanonicalJSON.digest(fact.fact),
         name: name(fact.person_ref, fact.conversation_ref, GitHubNames.read([fact.person_ref])),
         person_ref: fact.person_ref,
         others: Enum.count(facts, &(&1.fact != fact.fact))
       }}
    else
      _unknown -> :error
    end
  end

  def fetch_fact(_fact_id), do: :error

  defp fact(fact) do
    %{
      id: fact.id,
      kind: fact.key,
      text: fact.fact,
      said_at: fact.said_at,
      where: where(fact.conversation_ref, fact.private),
      message_href: Paths.request(fact.source_input_id)
    }
  end

  # Where it was said, by the channel's name, and so where Ryker uses it: the
  # page said "Said in a channel everyone can read" under every fact.
  defp where("slack:" <> _rest = conversation_ref, private) do
    case ConversationRef.parse_slack(conversation_ref) do
      {:ok, _workspace, "D" <> _direct} ->
        "Said in a direct message, used only there"

      {:ok, workspace, channel} ->
        "Said in " <>
          Slack.Names.name(workspace, channel) <> if(private, do: ", used only there", else: "")

      _other ->
        if private, do: "Used only where it was said"
    end
  end

  defp where("control-plane:" <> _rest, private),
    do: "Said in Chat" <> if(private, do: ", used only there", else: "")

  defp where(_conversation_ref, true), do: "Used only where it was said"
  defp where(_conversation_ref, false), do: nil

  # A person the way every page names them: "@Name" once Slack said it.
  defp name("slack:user:" <> _id = person_ref, conversation_ref, _github_names) do
    case Slack.Names.workspace_from_destination(conversation_ref) do
      nil -> "Slack user"
      workspace -> Slack.Names.person(workspace, person_ref).name
    end
  end

  # Someone in Chat, by the name their sign-in gave them; the local console is "You".
  defp name("control_plane:user:" <> _id = person_ref, _conversation_ref, _github_names),
    do: (ConsolePeople.person(person_ref) || %{name: "Someone"}).name

  defp name("github:user:" <> _id = ref, _conversation_ref, github_names) do
    account = GitHubNames.account_ref(ref)
    if account, do: GitHubNames.label(account, github_names[account]), else: "GitHub user"
  end

  defp name(_person_ref, _conversation_ref, _github_names), do: "Someone"
end
