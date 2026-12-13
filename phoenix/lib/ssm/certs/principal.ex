defmodule Ssm.Certs.Principal do
  @moduledoc """
  One entry of the certificate principal catalog (table `cert_principals`):
  a name an access row of a certificate authority may carry, with an
  optional description. The name is immutable (rows store it).
  """

  use Ecto.Schema
  import Ecto.Changeset

  alias Ssm.Certs.Principals
  alias Ssm.ControlChars

  @type t :: %__MODULE__{}

  schema "cert_principals" do
    field :name, :string
    field :description, :string

    timestamps(type: :utc_datetime)
  end

  @doc "A new catalog entry."
  def changeset(principal, attrs) do
    principal
    |> cast(attrs, [:name, :description])
    |> update_change(:name, &String.trim/1)
    |> validate_required([:name])
    |> validate_change(:name, fn :name, name ->
      if Principals.valid_name?(name),
        do: [],
        else: [name: "must be lower-case letters, digits, . _ or -, at most 64 characters"]
    end)
    |> description()
    |> unique_constraint(:name)
  end

  @doc "An edit: the description only."
  def edit_changeset(principal, attrs),
    do: principal |> cast(attrs, [:description]) |> description()

  defp description(changeset) do
    changeset
    |> validate_length(:description, max: 255)
    |> ControlChars.validate([:description])
  end
end
