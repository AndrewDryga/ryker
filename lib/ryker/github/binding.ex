defmodule Ryker.GitHub.Binding do
  @moduledoc """
  Trusted placement for one GitHub App installation and repository.

  Signed webhook payloads identify the item inside this binding. They cannot
  move work to another installation or repository.
  """
  alias Ryker.GitHub
  alias Ryker.Ingress

  # GitHub's own payloads, a pull request's description included, before
  # `Ryker.GitHub.Payload` cuts them to the input.
  @default_max_body_bytes 1_048_576

  @doc "The body limit a binding takes when it names none."
  @spec default_max_body_bytes() :: pos_integer()
  def default_max_body_bytes, do: @default_max_body_bytes

  @fields [
    :action_grants,
    :installation_id,
    :max_body_bytes,
    :name,
    :repository_full_name,
    :repository_id,
    :ryker_actor_id,
    :review_preset?,
    :review_work_profile,
    :work_profile
  ]
  @required_fields @fields --
                     [
                       :action_grants,
                       :max_body_bytes,
                       :review_preset?,
                       :review_work_profile,
                       :work_profile
                     ]
  @action_grants ~w(read review rerun_ci cancel_ci approve)
  @name_regex ~r/\A[a-z][a-z0-9_-]{0,63}\z/

  @enforce_keys @fields -- [:review_preset?, :review_work_profile]
  defstruct @fields

  @type t :: %__MODULE__{
          action_grants: [String.t()],
          installation_id: pos_integer(),
          max_body_bytes: pos_integer(),
          name: String.t(),
          repository_full_name: String.t(),
          repository_id: pos_integer(),
          ryker_actor_id: pos_integer(),
          review_preset?: boolean(),
          review_work_profile: Ingress.WorkProfile.t() | nil,
          work_profile: Ingress.WorkProfile.t() | nil
        }

  @spec new(keyword() | map()) :: {:ok, t()} | {:error, term()}
  def new(attributes) do
    with {:ok, attributes} <- normalize_attributes(attributes),
         {:ok, work_profile} <-
           Ingress.WorkProfile.prepare(Map.get(attributes, :work_profile)),
         {:ok, review_work_profile} <-
           Ingress.WorkProfile.prepare(Map.get(attributes, :review_work_profile)),
         attributes <-
           Map.merge(attributes, %{
             work_profile: work_profile,
             review_work_profile: review_work_profile
           }),
         binding <- struct!(__MODULE__, attributes),
         :ok <- validate(binding) do
      {:ok, binding}
    end
  end

  @doc false
  @spec authorize_payload(t(), map()) :: :ok | {:error, term()}
  def authorize_payload(
        %__MODULE__{
          installation_id: installation_id,
          repository_full_name: repository_name,
          repository_id: repository_id
        },
        %{
          "installation" => %{"id" => installation_id},
          "repository" => %{"full_name" => repository_name, "id" => repository_id}
        }
      ),
      do: :ok

  def authorize_payload(%__MODULE__{installation_id: expected}, %{
        "installation" => %{"id" => actual}
      })
      when actual != expected,
      do: {:error, {:invalid_github_input, :installation}}

  def authorize_payload(%__MODULE__{}, %{"installation" => %{"id" => _id}}),
    do: {:error, {:invalid_github_input, :repository}}

  def authorize_payload(%__MODULE__{}, _payload),
    do: {:error, {:invalid_github_input, :installation}}

  def authorize_payload(_binding, _payload),
    do: {:error, {:invalid_github_input, :binding}}

  defp normalize_attributes(attributes) when is_list(attributes) do
    if Keyword.keyword?(attributes) and
         Enum.uniq(Keyword.keys(attributes)) == Keyword.keys(attributes) do
      attributes |> Map.new() |> normalize_attributes()
    else
      {:error, {:invalid_github_binding, :fields}}
    end
  end

  defp normalize_attributes(%{} = attributes) do
    keys = Map.keys(attributes)

    if Enum.sort(keys -- @fields) == [] and Enum.all?(@required_fields, &(&1 in keys)) do
      {:ok,
       attributes
       |> Map.put_new(:action_grants, ~w(read review rerun_ci))
       |> Map.put_new(:max_body_bytes, @default_max_body_bytes)
       |> Map.put_new(:review_preset?, false)
       |> Map.put_new(:work_profile, nil)}
    else
      {:error, {:invalid_github_binding, :fields}}
    end
  end

  defp normalize_attributes(_attributes), do: {:error, {:invalid_github_binding, :fields}}

  defp validate(binding) do
    validations = [
      {is_boolean(binding.review_preset?), :review_preset?},
      {valid_action_grants?(binding.action_grants), :action_grants},
      {GitHub.id?(binding.installation_id), :installation_id},
      {is_integer(binding.max_body_bytes) and binding.max_body_bytes >= 1_024 and
         binding.max_body_bytes <= @default_max_body_bytes, :max_body_bytes},
      {is_binary(binding.name) and Regex.match?(@name_regex, binding.name), :name},
      {is_binary(binding.repository_full_name) and
         GitHub.repository_name?(binding.repository_full_name), :repository_full_name},
      {GitHub.id?(binding.repository_id), :repository_id},
      {GitHub.id?(binding.ryker_actor_id), :ryker_actor_id}
    ]

    Enum.reduce_while(validations, :ok, fn
      {true, _field}, :ok -> {:cont, :ok}
      {false, field}, :ok -> {:halt, {:error, {:invalid_github_binding, field}}}
    end)
  end

  defp valid_action_grants?(grants) do
    is_list(grants) and grants != [] and grants == Enum.uniq(grants) and
      Enum.all?(grants, &(&1 in @action_grants))
  end
end
