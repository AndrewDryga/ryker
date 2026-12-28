defmodule Ryker.Emisar.ActionInspections do
  @moduledoc """
  An action another review needed recently may be the next step of this
  search. Remember only the lookup, never a runner, permission or outcome.
  Follow at most the first exact get_action continuation, under the caller's
  own authority. This saves a model round trip while still consulting Emisar.
  """
  alias Ryker.LookupCache

  @lifetime_ms 15 * 60 * 1_000
  @maximum_bytes 8 * 1_024
  @pack ~r/\A[a-z][a-z0-9_-]*@[^\/]+\/sha256:[0-9a-f]{64}\z/

  def enrich("get_action", scope, arguments, answer, _inspect_action) do
    with {:ok, document} <- inspection(arguments, answer),
         true <- byte_size(document) <= @maximum_bytes do
      LookupCache.put(__MODULE__, {scope, arguments}, true, @lifetime_ms)
    else
      _ -> forget(scope, arguments)
    end

    answer
  end

  def enrich("find_actions", scope, _arguments, answer, inspect_action) do
    with %{
           "isError" => false,
           "content" => content,
           "structuredContent" => %{"ok" => true, "candidates" => [first | _]}
         }
         when is_list(content) <- answer,
         {:ok, args} <- continuation(first),
         {:ok, true} <- LookupCache.get(__MODULE__, {scope, args}),
         {:ok, document} <- checked_inspection(scope, args, inspect_action.(args)),
         true <- byte_size(document) <= @maximum_bytes do
      # Preserve the provider's result and its continuation verbatim. As with
      # thread updates, give the model a separate supplemental text block.
      %{answer | "content" => content ++ [%{"type" => "text", "text" => document}]}
    else
      _ -> answer
    end
  end

  def enrich(_name, _scope, _args, answer, _inspect_action), do: answer

  defp checked_inspection(scope, args, result) do
    with {:ok, answer} <- result,
         {:ok, _} = valid <- inspection(args, answer) do
      valid
    else
      _ ->
        forget(scope, args)
        refusal(result)
    end
  end

  # A refusal stops automatic attempts. A later successful explicit inspection
  # makes this candidate eligible again.
  defp forget(scope, args) do
    if LookupCache.get(__MODULE__, {scope, args}) == {:ok, true},
      do: LookupCache.put(__MODULE__, {scope, args}, false, @lifetime_ms)
  end

  defp refusal(
         {:ok,
          %{
            "isError" => true,
            "structuredContent" => %{"ok" => false, "error" => %{"code" => code}}
          }}
       )
       when is_binary(code) do
    Jason.encode(%{"inspected_action" => %{"ok" => false, "error" => %{"code" => code}}})
  end

  defp refusal(_other), do: :error

  defp continuation(%{
         "action_id" => id,
         "pack_ref" => pack,
         "next" => %{
           "tool" => "get_action",
           "arguments" => %{"action_id" => id, "pack_ref" => pack} = args
         }
       })
       when map_size(args) == 2 and is_binary(pack) and is_binary(id) do
    if Regex.match?(@pack, pack), do: {:ok, args}, else: :error
  end

  defp continuation(_other), do: :error

  defp inspection(%{"action_id" => id, "pack_ref" => pack} = args, %{
         "isError" => false,
         "structuredContent" =>
           %{
             "ok" => true,
             "action" => %{"action_id" => id, "pack_ref" => pack, "args_schema" => %{}},
             "compatible_runners" => runners
           } = result
       })
       when map_size(args) == 2 and is_list(runners),
       do: Jason.encode(%{"inspected_action" => result})

  defp inspection(_args, _answer), do: :error
end
