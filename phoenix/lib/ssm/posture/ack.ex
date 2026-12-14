defmodule Ssm.Posture.Ack do
  @moduledoc """
  An acknowledged login security finding (table `posture_acks`): someone
  decided that `check` (`ssh`, `su` or `sudo`) of `login` on the host is
  accepted as it is, with a comment. `finding` is the finding's text at
  that moment (`Ssm.Posture.Rating` cell text, e.g. "ALL, no password"):
  the acknowledgement covers only that finding — when the host's answer
  changes, it no longer applies and the finding counts again.
  """

  use Ecto.Schema

  import Ecto.Changeset

  @checks ~w(ssh su sudo)

  @type t :: %__MODULE__{}

  schema "posture_acks" do
    field :host_id, :id
    field :login, :string
    field :check, :string
    field :finding, :string
    field :comment, :string
    field :created_by, :string
    field :inserted_at, :utc_datetime
  end

  def checks, do: @checks

  @doc "Host, login, check, finding and author are set by `Ssm.Posture`; only the comment is input."
  def changeset(%__MODULE__{} = ack, attrs) do
    ack
    |> cast(attrs, [:comment])
    |> update_change(:comment, &String.trim/1)
    |> validate_required([:comment], message: "say why this is accepted")
    |> validate_length(:comment, max: 500)
    |> validate_inclusion(:check, @checks)
    |> unique_constraint([:host_id, :login, :check])
  end
end
