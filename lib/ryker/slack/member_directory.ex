defmodule Ryker.Slack.MemberDirectory do
  @moduledoc false

  @callback user_allowed(term(), String.t(), String.t()) ::
              {:ok, boolean()} | {:error, term()}

  @callback user_group_members(term(), String.t(), String.t()) ::
              {:ok, [String.t()]} | {:error, term()}

  @callback workspace_admin(term(), String.t(), String.t()) ::
              {:ok, boolean()} | {:error, term()}

  @optional_callbacks user_group_members: 3, workspace_admin: 3

  @doc "Whether this Slack directory entry is an active person in the workspace."
  @spec active_human?(map()) :: boolean()
  def active_human?(%{"id" => id, "deleted" => false, "is_bot" => false} = user)
      when is_binary(id) and id != "USLACKBOT" do
    Map.get(user, "is_app_user", false) == false and Map.get(user, "is_stranger", false) == false
  end

  def active_human?(_user), do: false

  @doc "Whether Slack identifies this person as a single- or multi-channel guest."
  @spec guest?(map()) :: boolean()
  def guest?(user), do: user["is_restricted"] == true or user["is_ultra_restricted"] == true
end
