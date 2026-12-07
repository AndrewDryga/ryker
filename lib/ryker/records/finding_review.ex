defmodule Ryker.Records.FindingReview do
  @moduledoc "Who filed, restored, grouped or ungrouped an original investigation record."
  use Ryker, :schema

  schema "finding_reviews" do
    belongs_to(:finding, Ryker.Records.Record)
    field(:target_id, :binary_id)
    field(:action, :string)
    field(:actor_ref, :string)
    field(:source_revision, :string)
    timestamps(updated_at: false)
  end
end
