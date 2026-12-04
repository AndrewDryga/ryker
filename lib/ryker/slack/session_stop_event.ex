defmodule Ryker.Slack.SessionStopEvent do
  @moduledoc false
  alias Ryker.Reference
  alias Ryker.Slack.{ID, Timestamp}

  @enforce_keys [:workspace_ref, :channel_ref, :thread_ref, :actor_ref, :event_ref, :occurred_at]
  defstruct @enforce_keys

  @type t :: %__MODULE__{}

  @spec from_socket(term(), term()) :: {:ok, t()} | :ignore
  def from_socket(
        %{
          "type" => "events_api",
          "payload" => %{
            "type" => "event_callback",
            "team_id" => workspace_ref,
            "event_id" => event_ref,
            "event" => %{
              "type" => "agent_session_stopped",
              "channel" => channel,
              "thread_ts" => thread,
              "user" => actor,
              "event_ts" => timestamp
            }
          }
        },
        %{workspace_ref: workspace_ref}
      ) do
    with true <- ID.valid?(workspace_ref) and ID.valid?(channel) and ID.valid?(actor),
         true <- Reference.valid?(event_ref, 128),
         {:ok, _thread_started_at} <- Timestamp.to_datetime(thread),
         {:ok, occurred_at} <- Timestamp.to_datetime(timestamp) do
      {:ok,
       %__MODULE__{
         workspace_ref: workspace_ref,
         channel_ref: channel,
         thread_ref: thread,
         actor_ref: actor,
         event_ref: event_ref,
         occurred_at: occurred_at
       }}
    else
      _invalid -> :ignore
    end
  end

  def from_socket(_envelope, _identity), do: :ignore
end
