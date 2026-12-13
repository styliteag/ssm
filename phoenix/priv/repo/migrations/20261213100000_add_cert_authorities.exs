defmodule Ssm.Repo.Migrations.AddCertAuthorities do
  @moduledoc """
  SSH certificate authorities (`Ssm.Certs`).

  `user.kind` marks an SSH user as a person (default, every existing row) or
  as a certificate authority (`ca`). `authorization.principals` is a JSON
  list of certificate principals (NULL for a person's row), and
  `cert_principals` is the catalog those names are picked from.

  Additive only, so a fresh database and an adopted Diesel-/Alembic-era one
  migrate the same way. `down` drops the columns (SQLite 3.35+) and the
  table.
  """

  use Ecto.Migration

  def up do
    alter table(:user) do
      add :kind, :text, null: false, default: "person"
    end

    alter table(:authorization) do
      add :principals, :text
    end

    create table(:cert_principals) do
      add :name, :text, null: false
      add :description, :text

      timestamps(type: :utc_datetime)
    end

    create unique_index(:cert_principals, [:name])
  end

  def down do
    drop table(:cert_principals)

    alter table(:authorization) do
      remove :principals
    end

    alter table(:user) do
      remove :kind
    end
  end
end
