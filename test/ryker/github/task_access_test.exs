defmodule Ryker.GitHub.TaskAccessTest do
  use Ryker.DataCase, async: false
  alias Ryker.Fixtures.{Corrections, TaskOffer}
  alias Ryker.GitHub.{Binding, Client, Input, TaskAccess}
  alias Ryker.Ingress
  alias Ryker.Records
  alias Ryker.Settings
  alias Ryker.StateTools
  alias Ryker.TestSupport.RecordedGitHub
  alias Ryker.Work

  setup do
    {:ok, settings} = Settings.initialize("control-plane:local")

    {:ok, settings} =
      Settings.save_github(
        %{enabled: true, app_id: 12_345, app_slug: "ryker-test"},
        settings.installation.revision,
        "control-plane:local"
      )

    {:ok, binding} =
      Binding.new(
        name: "widget",
        repository_full_name: "acme/widget",
        repository_id: 99,
        installation_id: 41,
        ryker_actor_id: 4321
      )

    payload = %{
      "action" => "edited",
      "installation" => %{"id" => 41},
      "repository" => %{"id" => 99, "full_name" => "acme/widget"},
      "sender" => %{"id" => 7, "login" => "writer", "type" => "User"},
      "comment" => %{"body" => "Make a new PR to fix that"}
    }

    entry = %Ingress.Inbox.Entry{
      execution_mode: :live,
      source_kind: "github",
      source_ref: "widget",
      destination_transport: "github",
      actor_kind: :user,
      actor_ref: "github-user:7",
      content: %{"event_name" => "pull_request_review_comment", "payload" => payload}
    }

    policy = %{
      name: "widget-contributor",
      digest: String.duplicate("a", 64),
      repository_ref: "widget"
    }

    options = %{
      configuration: TaskAccess.authority_configuration(settings),
      bindings: %{"widget" => %{binding: binding, repository: "widget", policy: policy}},
      repository_access: fn ^binding, ^payload -> :ok end
    }

    %{entry: entry, options: options, policy: policy}
  end

  # A real authenticated review reply asked for a new PR; Work reached Prepare
  # a task three times, but runtime authorized only Slack and Chat (2026-11-06).
  test "a current human GitHub instruction can start its repository task", %{
    entry: entry,
    options: options,
    policy: policy
  } do
    assert TaskAccess.authorize(entry, "widget", options) == {:ok, policy}
  end

  test "removed write access and provider failures cannot start a task", %{
    entry: entry,
    options: options
  } do
    for reason <- [:actor_not_authorized, {:github_repository_access_unavailable, :timeout}] do
      changed = %{options | repository_access: fn _, _ -> {:error, reason} end}
      assert TaskAccess.authorize(entry, "widget", changed) == {:error, reason}
    end
  end

  test "another repository, actor or installation cannot inherit the request", %{
    entry: entry,
    options: options
  } do
    assert TaskAccess.authorize(entry, "other", options) ==
             {:error, :task_instruction_not_authorized}

    for changed <- [
          %{entry | actor_kind: :bot},
          %{entry | actor_ref: "github-user:8"},
          %{entry | execution_mode: :evaluation},
          put_in(entry.content["payload"]["installation"]["id"], 42)
        ] do
      assert TaskAccess.authorize(changed, "widget", options) ==
               {:error, :task_instruction_not_authorized}
    end
  end

  test "changed repository authority refuses the old runtime grant", %{
    entry: entry,
    options: options
  } do
    {:ok, _settings} =
      Settings.put_repository(
        %{ref: "new", github_repository: "acme/new"},
        Settings.fetch!().installation.revision,
        "control-plane:local"
      )

    assert TaskAccess.authorize(entry, "widget", options) ==
             {:error, :task_instruction_not_authorized}
  end

  describe "a new task from a comment on Ryker's PR" do
    setup %{entry: entry, options: options} do
      # The signed top-level request in RouterTest has no head or branch.
      author = %{"id" => 4321, "type" => "Bot"}
      issue = %{"number" => 42, "state" => "open", "user" => author, "pull_request" => %{}}

      payload =
        Map.merge(entry.content["payload"], %{
          "action" => "created",
          "issue" => issue,
          "comment" => %{
            "id" => 9102,
            "body" => "Rebase it",
            "created_at" => "2026-08-28T12:00:00Z"
          }
        })

      event = %{
        event_name: "issue_comment",
        payload: payload,
        event_ref: "published-pull-comment-9102",
        delivery_ref: "published-pull-comment-9102"
      }

      {:ok, input} = Input.normalize(event, options.bindings["widget"].binding)
      source = Corrections.correction!(input: input, text: payload["comment"]["body"])
      {:ok, client} = Client.new(http: self(), requester: RecordedGitHub)

      options =
        update_in(
          options.bindings["widget"],
          &Map.merge(&1, %{read_client: client, base_branch: "refs/heads/main"})
        )

      options = %{options | repository_access: fn _, _ -> :ok end}

      pull = %{
        "number" => 42,
        "user" => author,
        "state" => "open",
        "merged" => false,
        "head" => %{
          "ref" => "ryker/fix",
          "repo" => %{"id" => 99},
          "sha" => String.duplicate("a", 40)
        },
        "base" => %{"ref" => "main", "repo" => %{"id" => 99}}
      }

      %{source: source, options: options, pull: pull}
    end

    # A task started after its previous publication was discarded opened a second PR.
    test "the task starts on the original PR head even when the model selects another source",
         %{source: source, options: options, pull: pull} do
      RecordedGitHub.reply([
        {:get, "/repos/acme/widget/pulls/42", {:ok, %{status: 200, body: pull}}}
      ])

      authorize = fn
        {:policy, entry}, repository -> TaskAccess.policy(entry, repository, options)
        entry, repository -> TaskAccess.authorize(entry, repository, options)
      end

      arguments =
        TaskOffer.payload(%{
          "repository" => "widget",
          "repository_source" => %{"kind" => "pull_request", "number" => 43},
          "instruction_ref" => source.arguments["source_event_ref"],
          "start" => true
        })

      assert {:ok, started} =
               StateTools.FixedTools.call("request_task", arguments,
                 binding: source.binding,
                 task_authorizer: authorize
               )

      record = Repo.get_by!(Records.Record, ref: started["record_ref"])
      session = Repo.get_by!(Work.Session, episode_id: record.confirmed_episode_id)
      head = pull["head"]["sha"]

      assert %{
               "kind" => "existing_pull_request",
               "number" => 42,
               "head_commit" => ^head,
               "head_ref" => "refs/heads/ryker/fix",
               "base_ref" => "refs/heads/main",
               "findings" => [],
               "authorization" => %{"kind" => "github_user", "id" => 7}
             } = session.publication_target

      assert session.publication_target["source_input_id"] == source.entry.id
      assert session.repository_source == %{"kind" => "commit", "sha" => head}
      assert RecordedGitHub.unanswered() == []
    end

    test "a closed, forked, mismatched or unavailable PR cannot fall back to a new draft",
         %{source: source, options: options, pull: pull} do
      for changed <- [
            put_in(pull["state"], "closed"),
            put_in(pull["merged"], true),
            put_in(pull["head"]["sha"], nil),
            put_in(pull["head"]["repo"]["id"], 100),
            put_in(pull["base"]["repo"]["id"], 100),
            put_in(pull["base"]["ref"], "release"),
            put_in(pull["user"]["id"], 123),
            put_in(pull["user"]["type"], "User"),
            put_in(pull["head"]["ref"], "main"),
            put_in(pull["number"], 43)
          ] do
        RecordedGitHub.reply([
          {:get, "/repos/acme/widget/pulls/42", {:ok, %{status: 200, body: changed}}}
        ])

        assert TaskAccess.authorize(source.entry, "widget", options) ==
                 {:error, :task_instruction_not_authorized}

        assert RecordedGitHub.unanswered() == []
      end

      RecordedGitHub.reply([{:get, "/repos/acme/widget/pulls/42", {:error, :timeout}}])

      assert TaskAccess.authorize(source.entry, "widget", options) ==
               {:error, {:github_repository_access_unavailable, :timeout}}
    end

    # Losing the target on a new task sent the cleanup to a second PR.
    # A request in a submitted review can start a task just like an inline reply.
    test "a submitted review keeps the original PR and refuses a moved head",
         %{source: source, options: options, pull: pull} do
      payload =
        source.entry.content["payload"]
        |> Map.drop(["issue", "comment"])
        |> Map.merge(%{
          "action" => "submitted",
          "pull_request" => pull,
          "review" => %{
            "body" => "Rebase it",
            "id" => 7001,
            "state" => "commented",
            "submitted_at" => "2026-08-28T12:00:00Z",
            "user" => source.entry.content["payload"]["sender"]
          }
        })

      entry = %{
        source.entry
        | content: %{"event_name" => "pull_request_review", "payload" => payload}
      }

      moved = put_in(pull["head"]["sha"], String.duplicate("b", 40))

      RecordedGitHub.reply([
        {:get, "/repos/acme/widget/pulls/42", {:ok, %{status: 200, body: pull}}},
        {:get, "/repos/acme/widget/pulls/42", {:ok, %{status: 200, body: moved}}}
      ])

      assert {:ok, %{publication_pull: verified}} = TaskAccess.authorize(entry, "widget", options)
      head = pull["head"]["sha"]

      assert {:ok,
              %{"number" => 42, "head_commit" => ^head, "head_ref" => "refs/heads/ryker/fix"}} =
               Work.PublicationTarget.from_input(entry, "widget", verified)

      assert TaskAccess.authorize(entry, "widget", options) ==
               {:error, :task_instruction_not_authorized}

      assert RecordedGitHub.unanswered() == []
    end

    test "inline feedback is tied to its signed head and only this App's PR",
         %{source: source, options: options, policy: policy, pull: pull} do
      payload =
        source.entry.content["payload"]
        |> Map.delete("issue")
        |> Map.put("pull_request", pull)

      entry = %{
        source.entry
        | content: %{"event_name" => "pull_request_review_comment", "payload" => payload}
      }

      human =
        put_in(entry.content["payload"]["pull_request"]["user"], %{"id" => 8, "type" => "User"})

      other = put_in(entry.content["payload"]["pull_request"]["user"]["id"], 123)
      assert TaskAccess.authorize(human, "widget", options) == {:ok, policy}
      assert TaskAccess.authorize(other, "widget", options) == {:ok, policy}

      reply = {:get, "/repos/acme/widget/pulls/42", {:ok, %{status: 200, body: pull}}}
      RecordedGitHub.reply([reply, reply])

      missing = put_in(entry.content["payload"]["pull_request"]["head"], nil)

      assert TaskAccess.authorize(missing, "widget", options) ==
               {:error, :task_instruction_not_authorized}

      stale =
        put_in(entry.content["payload"]["pull_request"]["head"]["sha"], String.duplicate("b", 40))

      assert TaskAccess.authorize(stale, "widget", options) ==
               {:error, :task_instruction_not_authorized}

      assert {:ok, %{publication_pull: %{"number" => 42}}} =
               TaskAccess.authorize(entry, "widget", options)

      assert RecordedGitHub.unanswered() == []
    end
  end
end
