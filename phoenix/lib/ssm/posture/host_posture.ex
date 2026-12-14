defmodule Ssm.Posture.HostPosture do
  @moduledoc """
  The last login posture read of a host (table `host_postures`, one row per
  host, deleted with the host).

    * `report` – the JSON of `script.sh get_login_posture` (rated by
      `Ssm.Posture.Rating` when shown, so a new rule needs no new read);
      `read_at` – when it was read. Both stay when a later read fails.
    * `error` / `error_at` – the last failed read (a fixed sentence,
      `Ssm.Ssh.ErrorCode`), cleared by a successful one
  """

  use Ecto.Schema

  @type t :: %__MODULE__{}

  @primary_key {:host_id, :id, autogenerate: false}
  schema "host_postures" do
    field :report, :map
    field :read_at, :utc_datetime
    field :error, :string
    field :error_at, :utc_datetime
  end
end
