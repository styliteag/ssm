defmodule Ssm.Repo.Migrations.CreatePostureAcks do
  @moduledoc """
  Acknowledged login security findings (`Ssm.Posture.Ack`): host, login,
  check (`ssh|su|sudo`), the finding's text the acknowledgement covers, a
  comment, who and when; one per host, login and check.

  A new table only, so fresh and adopted Diesel-/Alembic-era databases
  behave the same. Rows follow their host (`ON DELETE CASCADE`); `down`
  drops the table.
  """

  use Ecto.Migration

  def up do
    create table(:posture_acks) do
      add :host_id, references(:host, on_delete: :delete_all), null: false
      add :login, :text, null: false
      add :check, :text, null: false
      add :finding, :text, null: false
      add :comment, :text, null: false
      add :created_by, :text, null: false
      add :inserted_at, :utc_datetime, null: false
    end

    create unique_index(:posture_acks, [:host_id, :login, :check])
  end

  def down do
    drop table(:posture_acks)
  end
end
