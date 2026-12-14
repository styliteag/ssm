defmodule Ssm.Repo.Migrations.CreateHostPostures do
  @moduledoc """
  The last login posture read of each host (`Ssm.Posture`): how someone gets
  in and on to root (password login over SSH, su, sudo/doas), as the JSON
  that `script.sh get_login_posture` printed (password classes, never a
  hash), when it was read, and the last error with its time.

  A new table only, so fresh and adopted Diesel-/Alembic-era databases
  behave the same. The row follows its host (`ON DELETE CASCADE`); `down`
  drops the table.
  """

  use Ecto.Migration

  def up do
    create table(:host_postures, primary_key: false) do
      add :host_id, references(:host, on_delete: :delete_all), primary_key: true
      add :report, :text
      add :read_at, :utc_datetime
      add :error, :text
      add :error_at, :utc_datetime
    end
  end

  def down do
    drop table(:host_postures)
  end
end
