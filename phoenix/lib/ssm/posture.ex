defmodule Ssm.Posture do
  @moduledoc """
  Login posture of the hosts: can someone log in over SSH with a password
  from a remote address, become root with `su` and root's password, or run
  commands as root with sudo/doas? Read only: `script.sh get_login_posture`
  reports the host's settings (password classes, never a hash) and ssm
  rates them (`Ssm.Posture.Rating`). ssm changes nothing on the host.

  `check_host/2` reads one host (refused for a disabled host before any
  SSH, like every SSH path) and stores the report in `host_postures`;
  `Ssm.Diffs.HostChecks.sweep/1` runs it after each periodic key check and
  the host page's "Check login security" on demand. A failed read keeps the
  last report and records the error. Disabling a host forgets its row
  (`Ssm.Hosts.update_host/2`).
  """

  import Ecto.Query

  alias Ssm.Diffs
  alias Ssm.Hosts
  alias Ssm.Activity
  alias Ssm.Posture.{Ack, HostPosture, Rating}
  alias Ssm.Repo
  alias Ssm.Ssh.{ErrorCode, ScriptRunner}

  require Logger

  @doc """
  Read the login posture of a host and store it. Options: `:client`
  (default `Ssm.Ssh`), `:now`. `{:ok, %HostPosture{}}` (also when the read
  failed: the row then carries the error), `{:error, :disabled}` or
  `{:error, :not_found}`.
  """
  @spec check_host(integer(), keyword()) ::
          {:ok, HostPosture.t()} | {:error, :disabled | :not_found}
  def check_host(host_id, opts \\ []) do
    client = Keyword.get(opts, :client, Ssm.Ssh)
    now = Keyword.get_lazy(opts, :now, fn -> DateTime.utc_now() end) |> DateTime.truncate(:second)

    case Hosts.fetch_host(host_id) do
      {:ok, %{disabled: true}} ->
        forget(host_id)
        {:error, :disabled}

      {:ok, host} ->
        host
        |> Hosts.target_for()
        |> then(&ScriptRunner.get_login_posture(client, &1, Diffs.asked_logins(host_id)))
        |> store(host_id, now)

      {:error, _not_found} ->
        {:error, :not_found}
    end
  end

  defp store({:ok, report}, host_id, now),
    do: upsert(host_id, %{report: report, read_at: now, error: nil, error_at: nil})

  defp store({:error, reason}, host_id, now) do
    {_code, sentence} = ErrorCode.classify(reason)
    Logger.info("login posture of host #{host_id} not read: #{sentence}")
    upsert(host_id, %{error: sentence, error_at: now})
  end

  defp upsert(host_id, fields) do
    row = Repo.get(HostPosture, host_id) || %HostPosture{host_id: host_id}

    row
    |> Ecto.Changeset.change(fields)
    |> Repo.insert_or_update()
    |> case do
      {:ok, row} -> {:ok, row}
      {:error, _changeset} -> {:error, :not_found}
    end
  rescue
    # the host was deleted meanwhile (foreign key)
    Ecto.ConstraintError -> {:error, :not_found}
  end

  @doc "The stored posture of every host in `scope` that has one: host id → row."
  @spec stored(Ssm.Scope.t()) :: %{integer() => HostPosture.t()}
  def stored(%Ssm.Scope{} = scope \\ Ssm.Scope.global()),
    do: HostPosture |> Ssm.Scope.filter(scope) |> Repo.all() |> Map.new(&{&1.host_id, &1})

  @doc "The stored posture of one host in `scope`, or nil."
  @spec get(Ssm.Scope.t(), integer()) :: HostPosture.t() | nil
  def get(%Ssm.Scope{} = scope, host_id),
    do: HostPosture |> Ssm.Scope.filter(scope) |> where([p], p.host_id == ^host_id) |> Repo.one()

  @doc "The rated findings of a stored posture with its host's acknowledgements (nil: never read)."
  @spec rated(HostPosture.t() | nil) :: map() | nil
  def rated(%HostPosture{report: %{} = report, host_id: id}), do: Rating.rate(report, acks(id))
  def rated(_row), do: nil

  @doc "The rated postures of every host in `scope` that was read: host id → rating."
  @spec rated_all(Ssm.Scope.t()) :: %{integer() => map()}
  def rated_all(%Ssm.Scope{} = scope) do
    acks =
      Ack
      |> Ssm.Scope.filter(scope)
      |> Repo.all()
      |> Enum.group_by(& &1.host_id, &{{&1.login, &1.check}, &1})

    for {id, %HostPosture{report: %{} = report}} <- stored(scope), into: %{} do
      {id, Rating.rate(report, Map.new(Map.get(acks, id, [])))}
    end
  end

  @doc "A host's acknowledgements: `{login, check}` → `%Ack{}`."
  @spec acks(integer()) :: %{{String.t(), String.t()} => Ack.t()}
  def acks(host_id) do
    from(a in Ack, where: a.host_id == ^host_id)
    |> Repo.all()
    |> Map.new(&{{&1.login, &1.check}, &1})
  end

  @doc """
  Acknowledge the current finding of `check` (`ssh`, `su`, `sudo`) for
  `login` on a host in `scope`, with a comment (required). It covers the
  finding as it reads now; a later change brings it back. Replaces an
  earlier acknowledgement of the same check. Audited `posture_ack`.
  `{:error, :not_found}` (host out of scope, never read, no such account),
  `{:error, :no_finding}` (nothing to acknowledge) or `{:error, changeset}`.
  """
  @spec ack(Ssm.Scope.t(), integer(), String.t(), String.t(), String.t(), String.t()) ::
          {:ok, Ack.t()} | {:error, :not_found | :no_finding | Ecto.Changeset.t()}
  def ack(%Ssm.Scope{} = scope, host_id, login, check, comment, actor)
      when check in ["ssh", "su", "sudo"] do
    with {:ok, host} <- Ssm.Scope.fetch_host(scope, host_id),
         {:ok, cell} <- current_cell(scope, host.id, login, check),
         {:ok, ack} <- store_ack(host.id, login, check, cell.text, comment, actor) do
      audit("posture_ack", host, actor, %{
        login: login,
        check: check,
        finding: cell.text,
        comment: ack.comment
      })

      {:ok, ack}
    end
  end

  def ack(_scope, _host_id, _login, _check, _comment, _actor), do: {:error, :not_found}

  @doc """
  Acknowledge every open finding of a host in `scope` with one comment, all
  or none (one transaction). Each finding is stored and audited as by
  `ack/6`; findings acknowledged before keep their own comment. `{:ok,
  count}`, `{:error, :not_found}` (host out of scope or never read),
  `{:error, :no_finding}` (nothing open) or `{:error, changeset}`.
  """
  @spec ack_all(Ssm.Scope.t(), integer(), String.t(), String.t()) ::
          {:ok, pos_integer()} | {:error, :not_found | :no_finding | Ecto.Changeset.t()}
  def ack_all(%Ssm.Scope{} = scope, host_id, comment, actor) do
    with {:ok, host} <- Ssm.Scope.fetch_host(scope, host_id),
         {:ok, findings} <- open_findings(scope, host.id) do
      Repo.transaction(fn ->
        Enum.each(findings, fn {login, check} ->
          case ack(scope, host.id, login, check, comment, actor) do
            {:ok, _ack} -> :ok
            {:error, reason} -> Repo.rollback(reason)
          end
        end)

        length(findings)
      end)
    end
  end

  # `{login, check}` of every finding nobody acknowledged
  defp open_findings(scope, host_id) do
    case rated(get(scope, host_id)) do
      nil ->
        {:error, :not_found}

      %{accounts: accounts} ->
        findings =
          for account <- accounts,
              check <- ["ssh", "su", "sudo"],
              Rating.open?(Map.fetch!(account, String.to_existing_atom(check))),
              do: {account.login, check}

        if findings == [], do: {:error, :no_finding}, else: {:ok, findings}
    end
  end

  defp current_cell(scope, host_id, login, check) do
    with %{accounts: accounts} <- rated(get(scope, host_id)),
         %{} = account <- Enum.find(accounts, &(&1.login == login)) do
      cell = Map.fetch!(account, String.to_existing_atom(check))
      if cell.level in Rating.finding_levels(), do: {:ok, cell}, else: {:error, :no_finding}
    else
      _missing -> {:error, :not_found}
    end
  end

  defp store_ack(host_id, login, check, finding, comment, actor) do
    existing = Repo.get_by(Ack, host_id: host_id, login: login, check: check)

    (existing || %Ack{host_id: host_id, login: login, check: check})
    |> Map.merge(%{
      finding: finding,
      created_by: actor,
      inserted_at: DateTime.utc_now() |> DateTime.truncate(:second)
    })
    |> Ack.changeset(%{comment: comment})
    |> Repo.insert_or_update()
  end

  @doc "Withdraw an acknowledgement on a host in `scope`. Audited `posture_unack`."
  @spec unack(Ssm.Scope.t(), integer(), String.t(), String.t(), String.t()) ::
          :ok | {:error, :not_found}
  def unack(%Ssm.Scope{} = scope, host_id, login, check, actor) do
    with {:ok, host} <- Ssm.Scope.fetch_host(scope, host_id),
         %Ack{} = ack <- Repo.get_by(Ack, host_id: host.id, login: login, check: check) do
      Repo.delete!(ack)
      audit("posture_unack", host, actor, %{login: login, check: check, finding: ack.finding})
      :ok
    else
      _missing -> {:error, :not_found}
    end
  end

  defp audit(action, host, actor, details) do
    Activity.log(%{
      activity_type: "host",
      action: action,
      target: host.name,
      host_id: host.id,
      actor_username: actor,
      details: details
    })
  end

  @doc "Drop a host's posture row (it was disabled); acknowledgements stay."
  @spec forget(integer()) :: :ok
  def forget(host_id) do
    Repo.delete_all(from p in HostPosture, where: p.host_id == ^host_id)
    :ok
  end
end
