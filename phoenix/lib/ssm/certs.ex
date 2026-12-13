defmodule Ssm.Certs do
  @moduledoc """
  SSH user certificate authorities and the principal catalog.

  A certificate authority is an SSH user of kind `"ca"` with exactly one,
  immutable key (`create_ca/1`). Granting it access to a login writes
  `cert-authority,principals="…" <key> <name>` there
  (`Ssm.Diffs.KeyLine`): everyone who holds a certificate of that authority
  with one of the principals may log in. Disabling or deleting the SSH user
  (`Ssm.Users`) takes the line away at the next sync.

  The catalog (`Ssm.Certs.Principal`) holds the names an access row may
  carry; an entry in use cannot be deleted.
  """

  import Ecto.Query

  alias Ssm.Authorizations.Authorization
  alias Ssm.Certs.Principal
  alias Ssm.Repo
  alias Ssm.Users.{KeyParser, User, UserKey}

  @type ca :: %{
          user: User.t(),
          key: UserKey.t() | nil,
          fingerprint: String.t() | nil,
          rows: non_neg_integer()
        }

  ## Certificate authorities

  @doc "Every certificate authority with its key, fingerprint and number of access rows."
  @spec list_cas() :: [ca()]
  def list_cas do
    users = Repo.all(from u in User, where: u.kind == "ca", order_by: u.username, preload: :keys)
    ids = Enum.map(users, & &1.id)

    rows =
      from(a in Authorization,
        where: a.user_id in ^ids,
        group_by: a.user_id,
        select: {a.user_id, count(a.id)}
      )
      |> Repo.all()
      |> Map.new()

    Enum.map(users, fn user ->
      key = List.first(user.keys)

      %{
        user: user,
        key: key,
        fingerprint: key && Ssm.People.fingerprint(key.key_base64),
        rows: Map.get(rows, user.id, 0)
      }
    end)
  end

  @doc "The ids of all certificate authorities."
  @spec ca_ids() :: MapSet.t(integer())
  def ca_ids,
    do: from(u in User, where: u.kind == "ca", select: u.id) |> Repo.all() |> MapSet.new()

  @doc """
  Read a pasted public key or whole `cert-authority …` line:
  `{:ok, %{key_type, key_base64, name, fingerprint}}` or `{:error, message}`.
  """
  @spec parse_key(String.t()) :: {:ok, map()} | {:error, String.t()}
  def parse_key(line) when is_binary(line) do
    with {:ok, parsed} <- KeyParser.parse_authorized_line(line),
         do: {:ok, Map.put(parsed, :fingerprint, Ssm.People.fingerprint(parsed.key_base64))}
  end

  @doc """
  Create a certificate authority from `name`, `key_line` (see `parse_key/1`)
  and an optional `comment`: the SSH user and its key, in one transaction.
  `{:error, {field, message}}` with field `:name` or `:key_line`.
  """
  @spec create_ca(map()) :: {:ok, User.t()} | {:error, {atom(), String.t()}}
  def create_ca(%{name: name, key_line: key_line} = attrs) do
    with {:ok, parsed} <- parse_key(key_line) |> tag(:key_line) do
      Repo.transaction(fn ->
        with {:ok, user} <- insert_ca_user(name, Map.get(attrs, :comment)),
             {:ok, _key} <- insert_ca_key(user, parsed) do
          user
        else
          {:error, reason} -> Repo.rollback(reason)
        end
      end)
    end
  end

  defp tag({:ok, value}, _field), do: {:ok, value}
  defp tag({:error, message}, field), do: {:error, {field, message}}

  defp insert_ca_user(name, comment) do
    %User{}
    |> User.ca_changeset(%{username: String.trim(name || ""), comment: comment})
    |> Repo.insert()
    |> changeset_error(:username, :name)
  end

  defp insert_ca_key(user, parsed) do
    %UserKey{}
    |> UserKey.changeset(%{
      user_id: user.id,
      key_type: parsed.key_type,
      key_base64: parsed.key_base64,
      name: user.username
    })
    |> Repo.insert()
    |> changeset_error(:key_base64, :key_line)
  end

  defp changeset_error({:ok, value}, _field, _as), do: {:ok, value}

  defp changeset_error({:error, changeset}, field, as) do
    message =
      case changeset.errors do
        [{^field, {text, _}} | _] -> text
        [{other, {text, _}} | _] -> "#{other} #{text}"
      end

    {:error, {as, message}}
  end

  ## Principal catalog

  @doc "The catalog, sorted by name."
  @spec list_principals() :: [Principal.t()]
  def list_principals, do: Repo.all(from p in Principal, order_by: p.name)

  @doc "The catalog's names, sorted."
  @spec principal_names() :: [String.t()]
  def principal_names, do: Repo.all(from p in Principal, order_by: p.name, select: p.name)

  @doc "How many access rows carry each principal: `%{name => count}`."
  @spec principal_usage() :: %{String.t() => pos_integer()}
  def principal_usage do
    from(a in Authorization, where: not is_nil(a.principals), select: a.principals)
    |> Repo.all()
    |> List.flatten()
    |> Enum.frequencies()
  end

  @spec get_principal(integer()) :: Principal.t() | nil
  def get_principal(id), do: Repo.get(Principal, id)

  @spec create_principal(map()) :: {:ok, Principal.t()} | {:error, Ecto.Changeset.t()}
  def create_principal(attrs), do: %Principal{} |> Principal.changeset(attrs) |> Repo.insert()

  @spec update_principal(Principal.t(), map()) ::
          {:ok, Principal.t()} | {:error, Ecto.Changeset.t()}
  def update_principal(%Principal{} = principal, attrs),
    do: principal |> Principal.edit_changeset(attrs) |> Repo.update()

  @doc "Delete a catalog entry; `{:error, :in_use}` while an access row carries it."
  @spec delete_principal(Principal.t()) ::
          {:ok, Principal.t()} | {:error, :in_use | Ecto.Changeset.t()}
  def delete_principal(%Principal{} = principal) do
    Ssm.Grants.transaction(fn ->
      if Map.has_key?(principal_usage(), principal.name) do
        Repo.rollback(:in_use)
      else
        case Repo.delete(principal) do
          {:ok, deleted} -> deleted
          {:error, changeset} -> Repo.rollback(changeset)
        end
      end
    end)
  end

  @spec change_principal(Principal.t(), map()) :: Ecto.Changeset.t()
  def change_principal(%Principal{} = principal, attrs \\ %{}),
    do: Principal.changeset(principal, attrs)
end
