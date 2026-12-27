defmodule Ryker.StateTools.FixedTools do
  @moduledoc false
  alias Ryker.BrowserTests
  alias Ryker.Episodes
  alias Ryker.Records
  alias Ryker.StateTools.{AutomationTools, Capabilities, Catalog, ChartTools}
  alias Ryker.StateTools.{ErrorCode, EvidenceTools}
  alias Ryker.StateTools.{MemoryTools, RecordWriter, SchemaCheck, TaskTools, WorkStateTools}
  alias Ryker.Work
  require Logger

  @confirmation_tools ~w(propose_automation propose_memory propose_preference request_task)
  @names ~w(
    get_work_state
    read_skill
    cite_source
    record_finding
    render_chart
    record_browser_test
    request_input
    wait_for
    list_automations
    get_automation
    propose_automation
    plan_goal
    update_goal
    request_task
    search_memory
    propose_memory
    propose_preference
    remember_answer
    remember_correction
    record_guidance_result
    update_conversation_summary
    record_feedback
  )

  @spec names() :: [String.t()]
  def names, do: @names

  defdelegate written_by?(record, turn, tool, arguments), to: RecordWriter

  @spec list(keyword() | map()) :: [map()]
  def list(options \\ %{}) do
    mode = execution_mode(options)

    options
    |> capabilities()
    |> Catalog.tools()
    |> Enum.reject(fn tool ->
      not Work.Recheck.fixed_tool?(options[:binding], mode, tool["name"]) or
        (tool["name"] == "render_chart" and not chart_surface?(options)) or
        (tool["name"] == "record_browser_test" and not browser_surface?(options)) or
        (tool["name"] in @confirmation_tools and not confirmation_surface?(options))
    end)
  end

  @spec call(String.t(), map(), keyword() | map()) :: {:ok, map()} | {:error, String.t()}
  def call(name, arguments, options) when name in @names and is_map(arguments) do
    options = Map.new(options)

    with :ok <- contract_capability_available(name, options),
         :ok <- capability_available(name, arguments, options),
         {:ok, binding} <- tool_binding(options),
         :ok <- SchemaCheck.exact_schema(name, arguments, list(options)) do
      binding =
        Map.merge(binding, %{
          capabilities: capabilities(options),
          cursor_secret: options[:cursor_secret] && Ryker.Secret.reveal(options[:cursor_secret]),
          answer_authorizer: options[:answer_authorizer],
          task_authorizer: options[:task_authorizer],
          source_tools: Enum.map(options[:additional_tools] || [], & &1["name"])
        })

      case dispatch(name, arguments, binding) do
        {:ok, value} -> {:ok, value}
        {:error, reason} -> {:error, error_code(name, reason)}
      end
    else
      {:error, reason} -> {:error, error_code(name, reason)}
    end
  end

  def call(_name, _arguments, _options), do: {:error, "unknown_tool"}

  # A reason the table does not know reaches the model as a retry; the log
  # keeps what it was, which the Timeline's "Error" disclosure cannot.
  defp error_code(name, reason) do
    code = ErrorCode.code(reason)

    if code == "temporarily_unavailable",
      do: Logger.warning("state tool #{name} failed: #{inspect(reason, limit: 8)}")

    code
  end

  defp contract_capability_available(name, options) do
    if Work.Recheck.fixed_tool?(options[:binding], execution_mode(options), name),
      do: :ok,
      else: {:error, :unknown_tool}
  end

  defp dispatch("get_work_state", arguments, binding),
    do: WorkStateTools.get_work_state(arguments, binding)

  defp dispatch("read_skill", %{"name" => name}, %{turn: turn}) do
    case get_in(turn.submission, ["skill_documents", name]) do
      nil ->
        {:error, :skill_unavailable}

      document ->
        {:ok,
         %{"name" => name, "document" => document, "sha256" => Ryker.Crypto.sha256_hex(document)}}
    end
  end

  defp dispatch("cite_source", arguments, binding),
    do: EvidenceTools.cite_source(arguments, binding)

  defp dispatch("request_input", arguments, binding),
    do: EvidenceTools.request_input(arguments, binding)

  defp dispatch("record_finding", arguments, binding),
    do: EvidenceTools.record_finding(arguments, binding)

  defp dispatch("record_browser_test", arguments, binding),
    do: BrowserTests.record(arguments, binding)

  defp dispatch("render_chart", arguments, binding),
    do: ChartTools.render_chart(arguments, binding)

  defp dispatch("wait_for", arguments, binding), do: EvidenceTools.wait_for(arguments, binding)

  defp dispatch("list_automations", arguments, binding),
    do: AutomationTools.list_automations(arguments, binding)

  defp dispatch("get_automation", arguments, binding),
    do: AutomationTools.get_automation(arguments, binding)

  defp dispatch("propose_automation", arguments, binding),
    do: AutomationTools.propose_automation(arguments, binding)

  defp dispatch("request_task", arguments, binding),
    do: TaskTools.request_task(arguments, binding)

  defp dispatch("plan_goal", arguments, binding), do: TaskTools.plan_goal(arguments, binding)

  defp dispatch("update_goal", arguments, binding),
    do: TaskTools.update_goal(arguments, binding)

  defp dispatch("search_memory", arguments, binding),
    do: MemoryTools.search_memory(arguments, binding)

  defp dispatch("propose_memory", arguments, binding),
    do: MemoryTools.propose_memory(arguments, binding)

  defp dispatch("propose_preference", arguments, binding),
    do: MemoryTools.propose_preference(arguments, binding)

  defp dispatch("remember_answer", arguments, binding),
    do: MemoryTools.remember_answer(arguments, binding)

  defp dispatch("record_guidance_result", arguments, binding) do
    RecordWriter.create_record(
      binding,
      "record_guidance_result",
      arguments,
      "guidance_result",
      arguments
    )
  end

  defp dispatch("remember_correction", arguments, binding),
    do: MemoryTools.remember_correction(arguments, binding)

  defp dispatch("update_conversation_summary", arguments, binding),
    do: MemoryTools.update_conversation_summary(arguments, binding)

  defp dispatch("record_feedback", arguments, binding),
    do: EvidenceTools.record_feedback(arguments, binding)

  defp tool_binding(options) when is_list(options), do: options |> Map.new() |> tool_binding()

  defp tool_binding(%{
         binding: %{episode: episode, session: session, state_token: token, turn: turn}
       })
       when is_binary(token),
       do: {:ok, %{episode: episode, session: session, state_token: token, turn: turn}}

  defp tool_binding(_options), do: {:error, :unauthorized}

  defp capability_available(name, _arguments, options) when name in @confirmation_tools do
    if confirmation_surface?(options), do: :ok, else: {:error, :unknown_tool}
  end

  # A question parks the episode until a person answers it, so an episode no
  # person has ever spoken in cannot ask one: the wait would sit open until
  # somebody happened to read the channel. Production had three such questions,
  # every one still open, against seven answered where a person was present.
  defp capability_available("request_input", arguments, options) do
    case tool_binding(options) do
      {:ok, %{episode: %{id: episode_id}} = binding} ->
        operation = RecordWriter.operation_id(binding, "request_input", arguments)

        cond do
          not Episodes.Origins.person_participated?(episode_id) -> {:error, :no_addressee}
          Records.question_open?(episode_id, operation) -> {:error, :question_already_open}
          Records.pending_timed_wait?(episode_id) -> {:error, :question_beside_timer}
          true -> :ok
        end

      _unbound ->
        :ok
    end
  end

  # A question holds its task's wait until a person answers it, and a timer, or
  # a watch that times out, fires only while it holds the wait: after
  # 2026-10-08's fixes the pair was the one set of open waits left with no valid
  # answer. Whichever of the two comes second is refused.
  defp capability_available("wait_for", arguments, options) do
    cond do
      :event_waits not in capabilities(options) -> {:error, :not_configured}
      is_nil(arguments["deadline"]) -> :ok
      question_open?(options) -> {:error, :timer_beside_question}
      true -> :ok
    end
  end

  defp capability_available(_name, _arguments, _options), do: :ok

  defp question_open?(options) do
    case tool_binding(options) do
      {:ok, %{episode: %{id: episode_id}}} -> Records.question_open?(episode_id)
      _unbound -> false
    end
  end

  defp confirmation_surface?(options) when is_list(options) do
    if Keyword.keyword?(options), do: confirmation_surface?(Map.new(options)), else: true
  end

  defp confirmation_surface?(%{
         binding: %{
           episode: %{destination_transport: transport, execution_mode: execution_mode}
         }
       }),
       do: transport in ["slack", "control_plane", "github"] and execution_mode == :live

  defp confirmation_surface?(_options), do: true

  defp browser_surface?(options) when is_list(options), do: browser_surface?(Map.new(options))
  defp browser_surface?(%{binding: %{session: %{repository_ref: ref}}}), do: is_binary(ref)
  defp browser_surface?(%{binding: _binding}), do: false
  defp browser_surface?(_options), do: true

  defp chart_surface?(options) when is_list(options), do: chart_surface?(Map.new(options))

  defp chart_surface?(%{binding: %{episode: %Episodes.Episode{} = episode}}),
    do: Ryker.Artifacts.Outputs.delivery_supported?(episode)

  defp chart_surface?(_options), do: true

  defp capabilities(options) when is_list(options) do
    if Keyword.keyword?(options),
      do: Keyword.get(options, :capabilities, Capabilities.default()),
      else: []
  end

  defp capabilities(%{} = options),
    do: Map.get(options, :capabilities, Capabilities.default())

  defp capabilities(_options), do: []

  @doc false
  # Whether the bound turn is live work or an evaluation run, which only observes.
  def execution_mode(options) when is_list(options) do
    if Keyword.keyword?(options), do: options |> Map.new() |> execution_mode(), else: :live
  end

  def execution_mode(%{binding: %{episode: %{execution_mode: mode}} = binding})
      when mode in [:live, :shadow],
      do: Work.Recheck.tool_mode(binding, mode)

  def execution_mode(_options), do: :live
end
