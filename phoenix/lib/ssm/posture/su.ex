defmodule Ssm.Posture.Su do
  @moduledoc """
  Can an account become root with `su` and root's password? Pure, from
  `script.sh get_login_posture`: su must exist, root must have a usable
  password, and su's PAM rules must let the account through:
  `pam_wheel.so` (required/requisite: only its group, default `wheel`, else
  the group with gid 0; `deny`: everyone but its group; sufficient with
  `trust`: its group without any password), FreeBSD's `pam_group.so
  group=…` and `pam_succeed_if … user ingroup …`. A host without
  `/etc/pam.d/su` (busybox) has no restriction. Membership: the group's
  member list, the account's primary gid, or its `id -Gn` groups.
  """

  @typedoc "`:no_password`, `:yes`, `:no`, `:unknown` or `:na` (root itself), with the reason."
  @type result :: {:no_password | :yes | :no | :unknown | :na, String.t()}

  @spec root(map(), map()) :: result()
  def root(_posture, %{"uid" => 0}), do: {:na, "root"}

  def root(posture, account) do
    rules = rules(get_in(posture, ["su", "pam"]) || [])
    trust = Enum.find_value(rules, fn {kind, g} -> kind == :trust && g end)

    cond do
      trust && member?(posture, account, trust) ->
        {:no_password,
         "member of #{trust}: su lets it become root without a password (pam_wheel trust)"}

      get_in(posture, ["su", "binary"]) == false ->
        {:no, "su is not installed"}

      true ->
        with_root_password(posture, account, rules)
    end
  end

  defp with_root_password(posture, account, rules) do
    case root_password(posture) do
      :usable -> restriction(posture, account, rules)
      :unknown -> {:unknown, "root's password could not be read"}
      {:no, reason} -> {:no, reason}
    end
  end

  defp root_password(posture) do
    case Enum.find(posture["accounts"] || [], &(&1["uid"] == 0 and &1["login"] == "root")) do
      nil -> {:no, "root's shell refuses logins"}
      %{"password" => class} when class in ["usable", "empty"] -> :usable
      %{"password" => "unknown"} -> :unknown
      %{"password" => class} -> unusable_root(class)
    end
  end

  defp unusable_root(class), do: {:no, "root has no usable password (#{class})"}

  defp restriction(posture, account, rules) do
    only = Enum.find_value(rules, fn {kind, g} -> kind == :only && g end)
    deny = Enum.find_value(rules, fn {kind, g} -> kind == :deny && g end)

    cond do
      only && member?(posture, account, only) ->
        {:yes, "member of #{only}, which su admits, and root has a password"}

      only ->
        {:no, "su admits only members of #{only}"}

      deny && member?(posture, account, deny) ->
        {:no, "su refuses members of #{deny}"}

      true ->
        {:yes, "root has a password and su does not restrict who asks"}
    end
  end

  @doc """
  su's PAM lines as rules: `{:only | :deny | :trust, group}`. Lines with
  bracket controls or other modules are ignored.
  """
  @spec rules([String.t()]) :: [{:only | :deny | :trust, String.t()}]
  def rules(lines), do: Enum.flat_map(lines, &rule(String.split(&1)))

  defp rule(["auth", control, module | args]) do
    name = module |> Path.basename() |> String.replace_suffix(".so", "")

    group =
      Enum.find_value(
        args,
        &(String.starts_with?(&1, "group=") && String.trim_leading(&1, "group="))
      )

    gate? = control in ["required", "requisite"]

    case name do
      "pam_wheel" when control == "sufficient" ->
        if "trust" in args, do: [{:trust, group || "wheel"}], else: []

      "pam_wheel" when gate? ->
        [{if("deny" in args, do: :deny, else: :only), group || "wheel"}]

      "pam_group" when gate? and is_binary(group) ->
        [{:only, group}]

      "pam_succeed_if" when gate? ->
        ingroup(args)

      _other ->
        []
    end
  end

  defp rule(_tokens), do: []

  defp ingroup(args) do
    case Enum.drop_while(args, &(&1 != "ingroup")) do
      ["ingroup", group | _] -> [{:only, group}]
      _ -> []
    end
  end

  # pam_wheel's default group is wheel, else the group with gid 0
  defp member?(posture, account, group) do
    groups = posture["groups"] || %{}
    name = if group == "wheel" and not Map.has_key?(groups, "wheel"), do: "root", else: group

    case groups[name] do
      %{"gid" => gid, "members" => members} ->
        account["gid"] == gid or account["login"] in String.split(members, ",") or
          name in String.split(account["groups"] || "")

      nil ->
        name in String.split(account["groups"] || "")
    end
  end
end
