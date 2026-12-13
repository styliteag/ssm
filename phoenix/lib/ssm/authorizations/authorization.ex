defmodule Ssm.Authorizations.Authorization do
  @moduledoc """
  Grants one managed user access to one host under a remote `login`, with
  optional authorized_keys `options` (e.g. `no-pty,from="10.0.0.0/8"`,
  allow-listed by `Ssm.Authorizations.Options`). Login and comment refuse
  control characters; a new or changed login must be a POSIX-style user
  name (`Ssm.Authorizations.Login`).
  Unique per (user, host, login).

  `grant_id` is set on rows expanded from a grant (`Ssm.Grants.Expansion`,
  ADR-0012 §5): such rows are read-only and follow the grant; nil marks a
  manual row. Never cast from user input.

  `principals` (sorted list, `Ssm.Certs.Principals`) is set on the rows of
  a certificate authority only; whether a row needs or may carry them is
  the context's check (`Ssm.Certs.Access`).
  """

  use Ecto.Schema
  import Ecto.Changeset

  alias Ssm.Authorizations.{Login, Options}
  alias Ssm.Certs.Principals
  alias Ssm.ControlChars

  @type t :: %__MODULE__{}

  schema "authorization" do
    field :login, :string
    field :options, :string
    field :comment, :string
    field :principals, {:array, :string}

    belongs_to :host, Ssm.Hosts.Host
    belongs_to :user, Ssm.Users.User
    belongs_to :grant, Ssm.Grants.Grant
  end

  def changeset(authorization, attrs) do
    authorization
    |> base_changeset(attrs)
    |> Login.validate()
    |> Options.validate_changeset()
  end

  @doc """
  For copies of grants that are already stored (user split/merge): the
  options (and the login) are copied as they are, without today's
  validation, so a legacy option or login never blocks a merge. The sync treats such options as
  invalid stored options (keeps the host's line of the key).
  """
  def copy_changeset(authorization, attrs), do: base_changeset(authorization, attrs)

  defp base_changeset(authorization, attrs) do
    authorization
    |> cast(attrs, [:host_id, :user_id, :login, :options, :comment, :principals])
    |> update_change(:principals, &Principals.normalize/1)
    |> validate_change(:principals, fn :principals, names ->
      case Principals.validate(names) do
        :ok -> []
        {:error, message} -> [principals: message]
      end
    end)
    |> validate_required([:host_id, :user_id, :login])
    |> validate_length(:login, min: 1, max: 255)
    |> ControlChars.validate([:login, :comment])
    # ecto_sqlite3 derives the name as <table>_<cols>_index (see Ssm.Hosts.Host).
    |> unique_constraint([:user_id, :host_id, :login])
    |> foreign_key_constraint(:host_id)
    |> foreign_key_constraint(:user_id)
  end
end
