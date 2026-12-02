defmodule Ryker.Settings.Slack.Changeset do
  @moduledoc "Changes to the Slack connection (`Ryker.Settings.Slack`)."
  @behaviour Ryker.Settings.Section.Changeset
  use Ryker, :changeset
  alias Ryker.Settings
  alias Ryker.Settings.Validation
  alias Ryker.Slack

  @fields ~w(enabled workspace_ref workspace_url workspace_name bot_ref bot_user_ref bot_name channel_prefix incident_private default_participation allowed_guests operators workspace_admins_manage)a

  @impl true
  def fields, do: @fields

  @impl true
  def update(%Settings.Slack{} = slack, attributes, _snapshot) do
    slack
    |> cast(attributes, @fields)
    |> bind_guests_to_workspace()
    |> validate_required([
      :allowed_guests,
      :enabled,
      :channel_prefix,
      :incident_private,
      :default_participation,
      :workspace_admins_manage
    ])
    |> validate_format(:workspace_ref, Slack.ID.pattern())
    # The workspace origin is the only part of a Slack message link the host
    # cannot derive. It is an origin, never a path, so a card can build a link
    # from it without ever trusting a stored URL shape.
    |> validate_format(:workspace_url, Slack.Permalink.origin_pattern())
    |> validate_length(:workspace_url, max: 256, count: :codepoints)
    # Both names are varchar(255) columns, which count code points.
    |> validate_length(:workspace_name, min: 1, max: 255, count: :codepoints)
    |> validate_format(:bot_ref, Slack.ID.pattern())
    |> validate_format(:bot_user_ref, Slack.ID.pattern())
    |> validate_length(:bot_name, min: 1, max: 255, count: :codepoints)
    |> validate_format(:channel_prefix, ~r/\A[a-z0-9_-]{1,20}\z/)
    |> Validation.validate_slack_ids(:operators)
    |> validate_length(:operators, max: 256)
    |> Validation.validate_slack_ids(:allowed_guests)
    |> validate_length(:allowed_guests, max: 256)
    |> validate_enabled()
  end

  defp bind_guests_to_workspace(changeset) do
    cond do
      changed?(changeset, :workspace_ref) and not is_nil(changeset.data.workspace_ref) ->
        put_change(changeset, :allowed_guests, [])

      get_field(changeset, :allowed_guests) not in [nil, []] ->
        validate_required(changeset, :workspace_ref)

      true ->
        changeset
    end
  end

  defp validate_enabled(changeset) do
    if get_field(changeset, :enabled) do
      Enum.reduce(
        [:workspace_ref, :bot_ref, :bot_user_ref],
        changeset,
        &require_to_enable/2
      )
    else
      changeset
    end
  end

  defp require_to_enable(field, changeset) do
    if is_nil(get_field(changeset, field)) do
      add_error(changeset, field, "is required to enable Slack", validation: :required_to_enable)
    else
      changeset
    end
  end
end
