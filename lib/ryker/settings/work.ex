defmodule Ryker.Settings.Work do
  @moduledoc """
  Where Work runs and on which models.

  The workspace names an enrolled worker workspace; a browser never invents
  one. Each kind of work the bundled worker runs has its own ordered list of
  models: routing, conversation, standard, deep, initial PR reviews, contributor work,
  schedules, incident rooms and learning. The first is used; each later one is
  fallback Coop moves to when the one before it hits a usage limit. Invalid
  sign-ins require repair rather than fallback. A model is `provider:model/effort@account`, one
  account each, and Coop takes at most four.

  `presets` holds the Coop recipes an owner built on the Models page, each
  under its name as `coop presets NAME --export-job` writes one; code reviews
  (`code_review_preset`) and code changes (`contributor_preset`) may run one.

  `model_accounts` lists the controller-managed accounts, as `provider@name`.
  A model may only name a listed account. Ryker keeps provider credentials and
  authorizes temporary worker proxy access for the immutable job's target ladder.
  `ready_routing_sessions` is how
  many routing sessions Ryker starts ahead of time (`Ryker.Admission.ReadyPool`);
  0 turns that off. `ready_work_sessions` is for how many kinds of new
  conversation Ryker keeps a Work session started (`Ryker.Work.ReadyPool`); 0
  turns that off.

  The operator supplies a comparison server at `local_routing_endpoint` and a model named
  `local_routing_model`. At `local_routing_mode` `:shadow` it is asked each
  routing prompt after the provider has decided (`Ryker.LocalRouting`); it
  never decides anything. Comparing needs both an endpoint and a model, and
  the endpoint follows `Ryker.LocalRouting.Endpoint`.
  """
  use Ryker, :schema

  @primary_key {:id, :string, autogenerate: false}
  @providers ~w(codex claude)
  # The model/effort pairs in the pinned worker's ACP session/new catalogs.
  # Keep the original four choices for a custom price until the client
  # advertises more. A new model in a family need not have the same options.
  @standard ~w(low medium high xhigh)
  @maximum @standard ++ ["max"]
  @ultra @maximum ++ ["ultra"]
  @ultra_models ~w(codex:gpt-6.2-sol codex:gpt-6.2-astra codex:gpt-6.1-terra
                   codex:gpt-6.1-sol codex:gpt-6-astra codex:gpt-6-sol
                   codex:gpt-5.6-sol codex:gpt-5.6-terra)
  @max_models ~w(codex:gpt-6-luna codex:gpt-5.6-luna
                 claude:claude-fable-5-1 claude:claude-fable-5-2 claude:claude-opus-5-5
                 claude:claude-sonnet-5-5 claude:claude-haiku-5-5
                 claude:fable claude:opus claude:sonnet claude:haiku)
  @account ~r/\A(codex|claude)@[a-z0-9][a-z0-9_-]{0,63}\z/
  @target ~r/\A((?:codex|claude):[a-z0-9][a-z0-9._-]{0,63})\/([a-z]+)(?:\+fast)?@[a-z0-9][a-z0-9_-]{0,63}\z/
  @most_models 4
  @most_accounts 16
  @most_presets 16
  @models [
    routing_models: ["codex:gpt-6.2-sol/medium@default"],
    conversation_models: ["codex:gpt-6.1-terra/medium@default"],
    standard_models: ["codex:gpt-6.2-sol/medium@default"],
    deep_models: ["codex:gpt-6.2-sol/xhigh@default"],
    code_review_models: ["codex:gpt-6.3-astra/high@default"],
    contributor_models: ["codex:gpt-6.2-sol/medium@default"],
    schedule_models: ["codex:gpt-6.2-sol/medium@default"],
    incident_models: ["codex:gpt-6.2-sol/medium@default"],
    learning_models: ["codex:gpt-6.2-sol/medium@default"]
  ]
  @model_fields Keyword.keys(@models)
  @maximum_ready_routing_sessions 5
  @maximum_ready_work_sessions 5
  # A model as a local server lists it: qwen2.5:3b, llama3.2:3b-instruct-q4_K_M
  # or hf.co/bartowski/Qwen2.5-3B-Instruct-GGUF:Q4_K_M.
  @local_model ~r/\A[A-Za-z0-9][A-Za-z0-9._:\/@+-]{0,199}\z/

  schema "work_settings" do
    field(:installed_skills, :map, default: %{})
    field(:enabled_skills, {:array, :string}, default: [])
    field(:workspace_ref, :string)
    field(:ready_routing_sessions, :integer, default: 1)
    field(:ready_work_sessions, :integer, default: 2)
    field(:model_accounts, {:array, :string}, default: ["codex@default"])

    for {name, default} <- @models do
      field(name, {:array, :string}, default: default)
    end

    field(:contributor_preset, :string)
    field(:code_review_preset, :string)
    field(:presets, :map, default: %{})

    field(:local_routing_mode, Ecto.Enum, values: [:off, :shadow], default: :off)
    field(:local_routing_endpoint, :string)
    field(:local_routing_model, :string)
  end

  @type t :: %__MODULE__{}

  def model_fields, do: @model_fields
  def providers, do: @providers
  @doc "The reasoning efforts offered for a provider:model choice."
  @spec efforts(String.t() | nil) :: [String.t()]
  def efforts("codex:gpt-6.3-astra"), do: @ultra ++ ["persistent"]
  def efforts(model) when model in @ultra_models, do: @ultra
  def efforts(model) when model in @max_models, do: @maximum
  def efforts(_model), do: @standard

  def most_models, do: @most_models
  def most_accounts, do: @most_accounts
  def most_presets, do: @most_presets
  def maximum_ready_routing_sessions, do: @maximum_ready_routing_sessions
  def maximum_ready_work_sessions, do: @maximum_ready_work_sessions

  @doc "Whether `value` names a model the way a local server lists one."
  @spec local_model?(term()) :: boolean()
  def local_model?(value), do: is_binary(value) and Regex.match?(@local_model, value)

  @doc """
  Whether `value` is a model with every part chosen, as a kind of work or a
  preset saves it: `provider:model/effort@account`, with `+fast` after the
  effort for the provider's fast mode.
  """
  @spec target?(term()) :: boolean()
  def target?(value) when is_binary(value) do
    case Regex.run(@target, value, capture: :all_but_first) do
      [model, effort] -> effort in efforts(model)
      nil -> false
    end
  end

  def target?(_value), do: false

  @doc "Whether `value` is an account as Model accounts lists it: `provider@name`."
  @spec account?(term()) :: boolean()
  def account?(value), do: is_binary(value) and Regex.match?(@account, value)

  @doc """
  Whether typing more could still make `value` an account, so a form can say
  what is wrong with one as it is typed without refusing it half-written.
  """
  @spec account_start?(String.t()) :: boolean()
  def account_start?(value) when is_binary(value) do
    account?(value) or account?(value <> "x") or
      Enum.any?(@providers, &String.starts_with?(&1 <> "@", value))
  end

  @doc "The account a model runs on, as `provider@name`."
  @spec account(String.t()) :: String.t() | nil
  def account(target) when is_binary(target) do
    case String.split(target, "@", parts: 2) do
      [head, name] -> (head |> String.split(":", parts: 2) |> hd()) <> "@" <> name
      [_no_account] -> nil
    end
  end

  def account(_target), do: nil
end
