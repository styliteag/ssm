defmodule Ssm.Users.User do
  @moduledoc """
  A managed SSH key owner — NOT a web login account (web auth is the htpasswd
  file). Table name is singular (`user`), Diesel parity.

  `kind` is `"person"` or `"ca"`: a certificate authority (`Ssm.Certs`)
  holds one key that is written as a `cert-authority` line. The kind is set
  at creation (`ca_changeset/2`) and never cast from user input.
  """

  use Ecto.Schema
  import Ecto.Changeset

  alias Ssm.ControlChars

  @type t :: %__MODULE__{}

  schema "user" do
    field :username, :string
    field :enabled, :boolean, default: true
    field :comment, :string
    field :kind, :string, default: "person"

    has_many :keys, Ssm.Users.UserKey
    has_many :authorizations, Ssm.Authorizations.Authorization
  end

  def changeset(user, attrs) do
    user
    |> cast(attrs, [:username, :enabled, :comment])
    |> validate_required([:username])
    |> validate_length(:username, min: 1, max: 255)
    |> ControlChars.validate([:username, :comment])
    # ecto_sqlite3 derives the name as <table>_<col>_index (see Ssm.Hosts.Host).
    |> unique_constraint(:username)
  end

  @doc "A new certificate authority: a short name that is also the line's comment."
  def ca_changeset(user, attrs) do
    user
    |> changeset(attrs)
    |> validate_format(:username, ~r/\A[A-Za-z0-9][A-Za-z0-9._@-]{0,63}\z/,
      message: "must be 1 to 64 letters, digits, . _ @ or -"
    )
    |> put_change(:kind, "ca")
  end

  @doc "Is this SSH user a certificate authority?"
  @spec ca?(t() | nil) :: boolean()
  def ca?(%__MODULE__{kind: "ca"}), do: true
  def ca?(_user), do: false
end
