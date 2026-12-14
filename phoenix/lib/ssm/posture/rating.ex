defmodule Ssm.Posture.Rating do
  @moduledoc """
  The findings of one login posture report (`script.sh get_login_posture`),
  pure: per account the SSH password login (`Ssm.Posture.Sshd`), `su` to
  root (`Ssm.Posture.Su`) and sudo/doas (`Ssm.Posture.Sudo`), each a cell
  `%{level, text, reason}`; the host's facts; its worst level and flags for
  the hosts list.

  Levels, worst first: `:critical` (password login from any address, sudo
  ALL without password, su to root without password), `:warning` (password
  login from some networks, su to root with root's password, sudo ALL with
  password, limited sudo with a root shell command), `:info` (other limited
  sudo), `:unknown` (could not be read: never shown as fine), `:ok`, `:na`
  (su and sudo/doas of a uid-0 account: it is root already).

  Acknowledged findings (`Ssm.Posture.Ack`, keyed `{login, check}`) keep
  their level but carry `ack` and count for neither the worst level nor the
  flags; an acknowledgement whose `finding` text no longer matches is
  `stale_ack` and does not apply.
  """

  alias Ssm.Posture.{Sshd, Su, Sudo}

  @order [:critical, :warning, :info, :unknown, :ok, :na]

  @type level :: :critical | :warning | :info | :unknown | :ok | :na
  @type cell :: %{
          level: level(),
          text: String.t(),
          reason: String.t(),
          ack: map() | nil,
          stale_ack: map() | nil
        }

  @findings [:critical, :warning, :info, :unknown]

  @doc "Levels a finding can be acknowledged at."
  def finding_levels, do: @findings

  @doc "Levels, worst first."
  def levels, do: @order

  @spec rate(map(), map()) :: %{
          accounts: [map()],
          facts: [String.t()],
          worst: level(),
          flags: [atom()]
        }
  def rate(report, acks \\ %{}) when is_map(report) do
    accounts =
      (report["accounts"] || [])
      |> Enum.map(&account(report, &1, acks))
      |> Enum.sort_by(&{index(worst(cells(&1))), &1.login})

    cells = Enum.flat_map(accounts, &cells/1)

    %{
      accounts: accounts,
      facts: facts(report),
      worst: if(accounts == [], do: :unknown, else: worst(cells)),
      flags: flags(accounts)
    }
  end

  # an acknowledged finding counts as fine for the worst level
  defp cells(account), do: Enum.map([account.ssh, account.su, account.sudo], &effective/1)

  defp effective(%{ack: ack} = cell) when not is_nil(ack), do: %{cell | level: :ok}
  defp effective(cell), do: cell

  @doc "Whether the cell is a finding nobody acknowledged."
  @spec open?(cell()) :: boolean()
  def open?(%{level: level, ack: ack}), do: level in @findings and is_nil(ack)

  @doc "Whether the cell is an acknowledged finding."
  @spec acknowledged?(cell()) :: boolean()
  def acknowledged?(%{level: level, ack: ack}), do: level in @findings and not is_nil(ack)

  @doc "The worst level of the cells."
  @spec worst([cell()]) :: level()
  def worst(cells), do: Enum.min_by(cells, &index(&1.level), fn -> %{level: :ok} end).level

  defp index(%{level: level}), do: index(level)
  defp index(level), do: Enum.find_index(@order, &(&1 == level))

  defp account(report, account, acks) do
    login = account["login"]
    rights = Sudo.rights(report, account)
    acked = fn cell, check -> with_ack(cell, acks[{login, check}]) end

    %{
      login: login,
      uid: account["uid"],
      ssh: acked.(ssh(Sshd.remote(report, account)), "ssh"),
      su: acked.(su(Su.root(report, account)), "su"),
      sudo: acked.(sudo(account, rights), "sudo"),
      rights: rights
    }
  end

  defp with_ack(cell, nil), do: cell
  defp with_ack(%{level: level} = cell, _ack) when level not in @findings, do: cell
  defp with_ack(%{text: text} = cell, %{finding: text} = ack), do: %{cell | ack: ack}
  defp with_ack(cell, ack), do: %{cell | stale_ack: ack}

  defp ssh({:any, reason}), do: cell(:critical, "from any address", reason)

  defp ssh({{:ranges, ranges}, reason}),
    do: cell(:warning, "only from #{Enum.join(ranges, " ")}", reason)

  defp ssh({:no, reason}), do: cell(:ok, "no", reason)
  defp ssh({:unknown, reason}), do: cell(:unknown, "unknown", reason)

  defp su({:no_password, reason}), do: cell(:critical, "without password", reason)
  defp su({:yes, reason}), do: cell(:warning, "with root's password", reason)
  defp su({:no, reason}), do: cell(:ok, "no", reason)
  defp su({:unknown, reason}), do: cell(:unknown, "unknown", reason)
  defp su({:na, _reason}), do: cell(:na, "–", "this is root")

  # root runs everything as root already: sudo or doas give it nothing
  defp sudo(%{"uid" => 0}, _rights), do: cell(:na, "–", "this is root")
  defp sudo(_account, rights), do: sudo(rights)

  defp sudo(%{level: :all, nopasswd: true, source: source}),
    do: cell(:critical, "ALL, no password", "#{source}: any command as root without a password")

  defp sudo(%{level: :all, source: source}),
    do: cell(:warning, "ALL", "#{source}: any command as root with the account's password")

  defp sudo(%{level: :limited, escape: escape, commands: commands, source: source})
       when is_binary(escape),
       do:
         cell(
           :warning,
           "limited, includes #{Path.basename(hd(String.split(escape)))}",
           "#{source}: #{escape} gives a root shell; allowed: #{Enum.join(commands, ", ")}"
         )

  defp sudo(%{level: :limited, commands: commands, source: source}),
    do: cell(:info, "limited (#{length(commands)})", "#{source}: #{Enum.join(commands, ", ")}")

  defp sudo(%{level: :unknown}), do: cell(:unknown, "unknown", "sudo -l could not tell")

  defp sudo(%{level: :none, source: nil}),
    do: cell(:ok, "no", "neither sudo nor doas is installed")

  defp sudo(%{level: :none}), do: cell(:ok, "no", "no sudo or doas rule for it")

  defp cell(level, text, reason),
    do: %{level: level, text: text, reason: reason, ack: nil, stale_ack: nil}

  defp flags(accounts) do
    [
      password_login:
        Enum.any?(accounts, &(open?(&1.ssh) and &1.ssh.level in [:critical, :warning])),
      sudo_all: Enum.any?(accounts, &(open?(&1.sudo) and &1.rights.level == :all)),
      su_root: Enum.any?(accounts, &(open?(&1.su) and &1.su.level in [:critical, :warning]))
    ]
    |> Enum.filter(&elem(&1, 1))
    |> Enum.map(&elem(&1, 0))
  end

  defp facts(report) do
    root = Enum.find(report["accounts"] || [], &(&1["uid"] == 0 and &1["login"] == "root"))
    settings = (root || List.first(report["accounts"] || []) || %{})["sshd"]

    [
      daemon_fact(report["daemon"], settings),
      root_fact(root, report["shadow"]),
      lock_fact(report["daemon"], settings, root),
      su_fact(report["su"])
    ]
    |> Enum.reject(&is_nil/1)
  end

  defp daemon_fact(%{"kind" => "dropbear", "args" => args}, _settings), do: "dropbear #{args}"

  defp daemon_fact(%{"kind" => "openssh"}, %{} = s),
    do:
      "sshd: PasswordAuthentication #{s["passwordauthentication"] || "?"} · " <>
        "KbdInteractiveAuthentication #{s["kbdinteractiveauthentication"] || s["challengeresponseauthentication"] || "?"} · " <>
        "PermitRootLogin #{s["permitrootlogin"] || "?"} · UsePAM #{s["usepam"] || "?"}"

  defp daemon_fact(_daemon, _settings), do: "no SSH server found"

  defp root_fact(_root, false), do: "the password file could not be read"
  defp root_fact(nil, _shadow), do: "root's shell refuses logins"
  defp root_fact(%{"password" => class}, _shadow), do: root_text(class)

  # Without PAM, OpenSSH refuses every login of an account whose password is
  # locked ("!" in the password file), keys included; with PAM it leaves
  # that to PAM, which lets a key login of a locked account through.
  defp lock_fact(%{"kind" => "openssh"}, %{} = s, %{"password" => class})
       when class in ["usable", "empty"] do
    case s["usepam"] do
      "yes" -> "passwd -l root keeps root's SSH key login (UsePAM yes)"
      "no" -> "passwd -l root would block root's SSH key login too (UsePAM no)"
      _ -> nil
    end
  end

  defp lock_fact(_daemon, _settings, _root), do: nil

  defp root_text("usable"), do: "root has a password"
  defp root_text(class), do: "root password: #{class}"

  defp su_fact(%{"binary" => false}), do: "su is not installed"

  defp su_fact(%{"pam" => lines}) do
    case Su.rules(lines) do
      [] -> "su: no group restriction"
      rules -> "su: " <> Enum.map_join(rules, ", ", &rule_text/1)
    end
  end

  defp su_fact(_su), do: nil

  defp rule_text({:only, group}), do: "only members of #{group}"
  defp rule_text({:deny, group}), do: "not for members of #{group}"
  defp rule_text({:trust, group}), do: "#{group} without a password"
end
