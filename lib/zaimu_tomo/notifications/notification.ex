defmodule ZaimuTomo.Notifications.Notification do
  use Ecto.Schema
  import Ecto.Changeset

  schema "notifications" do
    field :user_id, :id
    field :review_year, :integer
    belongs_to :document, ZaimuTomo.Documents.Document
    field :kind, Ecto.Enum, values: [:failure, :news, :reminder]
    field :title, :string
    field :body, :string
    field :read, :boolean, default: false
    timestamps(type: :utc_datetime, updated_at: false)
  end

  def message(kind, attrs) do
    %__MODULE__{kind: kind}
    |> cast(attrs, [:title, :body])
    |> validate_required([:title, :body])
    |> validate_length(:title, max: 80)
    |> validate_length(:body, max: 500)
  end
end
