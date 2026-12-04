defmodule Ryker.Slack.SessionStopNotice do
  @moduledoc false
  use Ryker, :schema

  schema "slack_session_stop_notices" do
    field(:workspace_ref, :string)
    field(:channel_ref, :string)
    field(:thread_ref, :string)
    field(:ref, :string)
    field(:actor, Ryker.CanonicalJSON.Type)
    field(:next_attempt_at, :utc_datetime_usec)
    field(:delivered_at, :utc_datetime_usec)

    timestamps(updated_at: false)
  end

  @type t :: %__MODULE__{}
end
