defmodule Ryker.Work.Final do
  @moduledoc """
  The small universal result contract for one episode turn.

  Human prose stays in `message`. Durable questions, waits, evidence, memory,
  tasks, and artifacts are referenced by their host-issued record IDs rather
  than copied into a large result envelope.

  `title` names the episode in one line, or is null to keep its current name.
  The schema requires the property so strict providers always answer it; the
  parser also accepts a recorded answer without it, which keeps the name.
  A bound implementation can also provide a pull request body outside delivery.
  """
  alias Ryker.JSONSchema
  alias Ryker.Maps
  alias Ryker.Reference

  @deliveries [:reply, :none]
  @states [:complete, :waiting_for_input, :waiting_for_event, :blocked]
  @fields ~w(decision_reason delivery message outcome)
  @title_length 80
  @pull_request_body_bytes 8_000
  @title_pattern "^[^\\n\\r\\x00]*[^\\s\\x00][^\\n\\r\\x00]*$"
  @outcome_fields ~w(artifact_refs record_refs state)
  @reference_pattern "^[A-Za-z0-9_.:-]{1,256}$"

  @enforce_keys [:artifact_refs, :decision_reason, :delivery, :message, :record_refs, :state]
  defstruct @enforce_keys ++ [title: nil, settled_inputs: [], pull_request_body: nil]

  @type t :: %__MODULE__{
          artifact_refs: [String.t()],
          decision_reason: String.t() | nil,
          delivery: :reply | :none,
          message: String.t() | nil,
          pull_request_body: String.t() | nil,
          record_refs: [String.t()],
          state: :complete | :waiting_for_input | :waiting_for_event | :blocked,
          settled_inputs: [map()],
          title: String.t() | nil
        }

  @spec parse(map()) :: {:ok, t()} | {:error, term()}
  def parse(%{} = document) do
    {settled, core} =
      Map.pop(Map.drop(document, ["title", "pull_request_body"]), "settled_inputs", [])

    with :ok <- exact_fields(core, @fields, :fields),
         {:ok, delivery} <- enum(document["delivery"], @deliveries, :delivery),
         :ok <- delivery_shape(delivery, document["message"], document["decision_reason"]),
         {:ok, outcome} <- outcome(document["outcome"]),
         :ok <- state_delivery(delivery, outcome),
         :ok <- settlements(settled, delivery, outcome),
         :ok <- pull_request_body(document["pull_request_body"]),
         :ok <- title(document["title"]) do
      {:ok,
       %__MODULE__{
         artifact_refs: outcome.artifact_refs,
         decision_reason: document["decision_reason"],
         delivery: delivery,
         message: document["message"],
         pull_request_body: document["pull_request_body"],
         record_refs: outcome.record_refs,
         state: outcome.state,
         settled_inputs: settled,
         title: document["title"]
       }}
    end
  end

  def parse(_document), do: {:error, {:invalid_work_final, :type}}

  @doc """
  What delivery sends: the message and its outcome. The title names the
  episode and is saved with the accepted answer; it is never delivered.
  """
  @spec delivery_document(t()) :: map()
  def delivery_document(%__MODULE__{} = final) do
    %{
      "decision_reason" => final.decision_reason,
      "delivery" => Atom.to_string(final.delivery),
      "message" => final.message,
      "outcome" => %{
        "artifact_refs" => final.artifact_refs,
        "record_refs" => final.record_refs,
        "state" => Atom.to_string(final.state)
      }
    }
  end

  @spec json_schema() :: map()
  def json_schema, do: json_schema(:live)

  @spec json_schema(:live | :shadow) :: map()
  def json_schema(:live) do
    %{
      "$schema" => "https://json-schema.org/draft/2020-12/schema",
      "additionalProperties" => false,
      "oneOf" => [
        %{
          "properties" => %{
            "decision_reason" => %{"type" => "null"},
            "delivery" => %{"const" => "reply"},
            "message" => JSONSchema.text(20_000)
          }
        },
        %{
          "properties" => %{
            "decision_reason" => JSONSchema.text(240),
            "delivery" => %{"const" => "none"},
            "message" => %{"type" => "null"}
          }
        }
      ],
      "properties" => %{
        "decision_reason" => JSONSchema.nullable(JSONSchema.text(240)),
        "delivery" => %{"enum" => Enum.map(@deliveries, &Atom.to_string/1)},
        "message" => JSONSchema.nullable(JSONSchema.text(20_000)),
        "outcome" => %{
          "additionalProperties" => false,
          "properties" => %{
            "artifact_refs" => reference_array_schema(5),
            "record_refs" => reference_array_schema(64),
            "state" => %{"enum" => Enum.map(@states, &Atom.to_string/1)}
          },
          "required" => @outcome_fields,
          "type" => "object"
        },
        "title" => title_schema()
      },
      "required" => @fields ++ ["title"],
      "title" => "Ryker episode result",
      "type" => "object"
    }
  end

  def json_schema(:shadow) do
    %{
      "$schema" => "https://json-schema.org/draft/2020-12/schema",
      "additionalProperties" => false,
      "properties" => %{
        "decision_reason" => JSONSchema.text(240),
        "delivery" => %{"const" => "none"},
        "message" => %{"type" => "null"},
        "outcome" => %{
          "additionalProperties" => false,
          "properties" => %{
            "artifact_refs" => reference_array_schema(0),
            "record_refs" => reference_array_schema(64),
            "state" => %{"const" => "complete"}
          },
          "required" => @outcome_fields,
          "type" => "object"
        },
        "title" => title_schema()
      },
      "required" => @fields ++ ["title"],
      "title" => "Ryker observe-only evaluation result",
      "type" => "object"
    }
  end

  defp settlements([], _, _), do: :ok

  defp settlements(items, :none, %{state: :complete, record_refs: [], artifact_refs: []})
       when is_list(items) and length(items) <= 8 do
    valid =
      Enum.all?(items, fn
        %{"source_event_id" => source, "update_id" => update} = item ->
          map_size(item) == 2 and Reference.uuid?(source) and Reference.uuid?(update)

        _ ->
          false
      end)

    if valid and Enum.uniq_by(items, & &1["source_event_id"]) == items,
      do: :ok,
      else: {:error, {:invalid_work_final, :settled_inputs}}
  end

  defp settlements(_, _, _), do: {:error, {:invalid_work_final, :settled_inputs}}

  @doc "Add the silent-settlement choice to a live Slack thread's own frozen contract."
  def for_slack_thread(contract, %{} = _receipt) when contract.mode == :live do
    ref = %{"type" => "string", "format" => "uuid"}

    settled = %{
      "type" => "array",
      "maxItems" => 8,
      "items" => %{
        "type" => "object",
        "additionalProperties" => false,
        "required" => ["source_event_id", "update_id"],
        "properties" => %{"source_event_id" => ref, "update_id" => ref}
      }
    }

    %{
      contract
      | contract_version: "work-final-live-v5",
        output_schema: put_in(contract.output_schema, ["properties", "settled_inputs"], settled)
    }
  end

  def for_slack_thread(contract, _receipt), do: contract

  @doc "Give live repository implementation work a separate description for publication."
  def for_publication(
        %{mode: :live} = contract,
        %{repository_ref: repository, workspace_task: %{"offer_ref" => offer} = task}
      )
      when is_binary(repository) and is_binary(offer) do
    if task["purpose"] == "verification" do
      contract
    else
      schema = contract.output_schema
      body = JSONSchema.nullable(JSONSchema.text(@pull_request_body_bytes))

      %{
        contract
        | contract_version: "work-final-live-v6",
          output_schema:
            schema
            |> put_in(["properties", "pull_request_body"], body)
            |> Map.update!("required", &(&1 ++ ["pull_request_body"]))
      }
    end
  end

  def for_publication(contract, _session), do: contract

  defp pull_request_body(nil), do: :ok

  defp pull_request_body(value) do
    if Reference.text?(value, @pull_request_body_bytes, @pull_request_body_bytes),
      do: :ok,
      else: {:error, {:invalid_work_final, :pull_request_body}}
  end

  defp title_schema,
    do: %{
      "anyOf" => [
        %{
          "maxLength" => @title_length,
          "minLength" => 1,
          "pattern" => @title_pattern,
          "type" => "string"
        },
        %{"type" => "null"}
      ]
    }

  defp title(nil), do: :ok

  defp title(value) do
    if Reference.text?(value, @title_length) and not String.contains?(value, ["\n", "\r"]),
      do: :ok,
      else: {:error, {:invalid_work_final, :title}}
  end

  defp outcome(%{} = value) do
    with :ok <- exact_fields(value, @outcome_fields, :outcome),
         {:ok, state} <- enum(value["state"], @states, :state),
         :ok <- references(value["record_refs"], 64, :record_refs),
         :ok <- references(value["artifact_refs"], 5, :artifact_refs) do
      {:ok,
       %{
         artifact_refs: value["artifact_refs"],
         record_refs: value["record_refs"],
         state: state
       }}
    end
  end

  defp outcome(_value), do: {:error, {:invalid_work_final, :outcome}}

  defp delivery_shape(:reply, message, nil) do
    if Reference.text?(message, 20_000),
      do: :ok,
      else: {:error, {:invalid_work_final, :message}}
  end

  defp delivery_shape(:none, nil, reason) do
    if Reference.text?(reason, 240),
      do: :ok,
      else: {:error, {:invalid_work_final, :decision_reason}}
  end

  defp delivery_shape(_delivery, _message, _reason),
    do: {:error, {:invalid_work_final, :delivery_shape}}

  defp state_delivery(:none, %{state: :complete}), do: :ok

  defp state_delivery(:none, %{state: :waiting_for_event, record_refs: [_ | _]}), do: :ok

  defp state_delivery(:none, %{state: :waiting_for_input, record_refs: [_ | _]}), do: :ok

  defp state_delivery(:none, %{state: :blocked}),
    do: {:error, {:invalid_work_final, :blocked_requires_visible_reply}}

  defp state_delivery(:none, _outcome),
    do: {:error, {:invalid_work_final, :state_requires_visible_reply}}

  defp state_delivery(:reply, %{state: :complete}), do: :ok

  defp state_delivery(:reply, %{state: :blocked, record_refs: []}),
    do: {:error, {:invalid_work_final, :blocked_goal_required}}

  defp state_delivery(:reply, %{record_refs: [_first | _rest]}), do: :ok

  defp state_delivery(:reply, _outcome),
    do: {:error, {:invalid_work_final, :waiting_state_requires_record}}

  defp references(value, maximum, field)
       when is_list(value) and length(value) <= maximum do
    if Enum.uniq(value) == value and Enum.all?(value, &Reference.token?/1),
      do: :ok,
      else: {:error, {:invalid_work_final, field}}
  end

  defp references(_value, _maximum, field),
    do: {:error, {:invalid_work_final, field}}

  defp enum(value, allowed, field) when is_binary(value) do
    case Enum.find(allowed, &(Atom.to_string(&1) == value)) do
      nil -> {:error, {:invalid_work_final, field}}
      parsed -> {:ok, parsed}
    end
  end

  defp enum(_value, _allowed, field), do: {:error, {:invalid_work_final, field}}

  defp exact_fields(value, fields, field) do
    if Maps.exact_keys?(value, fields),
      do: :ok,
      else: {:error, {:invalid_work_final, field}}
  end

  defp reference_array_schema(maximum) do
    %{
      "items" => %{
        "maxLength" => 256,
        "minLength" => 1,
        "pattern" => @reference_pattern,
        "type" => "string"
      },
      "maxItems" => maximum,
      "type" => "array",
      "uniqueItems" => true
    }
  end
end
