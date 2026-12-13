defmodule Ssm.Certs.Access do
  @moduledoc """
  The rules that tie an access row (`Ssm.Authorizations.Authorization`) to
  the kind of its SSH user, checked on every write of a row:

    * a certificate authority's row carries at least one principal, each
      from the catalog (`Ssm.Certs.Principal`) when the row is new or its
      principals change;
    * a person's row carries none.

  `validate_role/2` adds the web UI's rule: only an admin writes principals.
  """

  import Ecto.Changeset
  import Ecto.Query

  alias Ssm.Certs.Principal
  alias Ssm.Repo
  alias Ssm.Users.User

  @doc "Check `changeset`'s principals against the kind of its SSH user."
  @spec validate(Ecto.Changeset.t()) :: Ecto.Changeset.t()
  def validate(%Ecto.Changeset{} = changeset) do
    principals = get_field(changeset, :principals) || []

    case user_kind(get_field(changeset, :user_id)) do
      "ca" -> validate_ca(changeset, principals)
      nil -> changeset
      _person -> validate_person(changeset, principals)
    end
  end

  defp user_kind(nil), do: nil
  defp user_kind(id), do: Repo.one(from u in User, where: u.id == ^id, select: u.kind)

  defp validate_ca(changeset, []),
    do: add_error(changeset, :principals, "choose at least one principal")

  defp validate_ca(changeset, principals) do
    if new_or_changed?(changeset, [:principals, :user_id]),
      do: in_catalog(changeset, principals),
      else: changeset
  end

  defp in_catalog(changeset, principals) do
    known = Repo.all(from p in Principal, where: p.name in ^principals, select: p.name)

    case principals -- known do
      [] ->
        changeset

      unknown ->
        add_error(changeset, :principals, "not in the catalog: #{Enum.join(unknown, ", ")}")
    end
  end

  defp validate_person(changeset, []), do: changeset

  defp validate_person(changeset, _principals),
    do: add_error(changeset, :principals, "only a certificate authority takes principals")

  @doc """
  Only `"admin"` writes a row with principals: a new one, changed
  principals, or a move (host, user, login). Editing the comment or adding
  a restriction stays possible; without a role the check fails closed.
  """
  @spec validate_role(Ecto.Changeset.t(), String.t() | nil) :: Ecto.Changeset.t()
  def validate_role(changeset, "admin"), do: changeset

  def validate_role(changeset, _role) do
    touched? = new_or_changed?(changeset, [:principals, :host_id, :user_id, :login])
    principals = get_field(changeset, :principals) || changeset.data.principals || []

    if touched? and principals != [],
      do: add_error(changeset, :principals, "certificate access may be set by an admin only"),
      else: changeset
  end

  defp new_or_changed?(%Ecto.Changeset{data: data, changes: changes}, fields),
    do: is_nil(Map.get(data, :id)) or Enum.any?(fields, &Map.has_key?(changes, &1))
end
