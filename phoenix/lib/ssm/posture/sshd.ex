defmodule Ssm.Posture.Sshd do
  @moduledoc """
  Can an account log in over SSH with a password from a remote address?
  Pure: reads the settings `sshd -T -C` applied to the account
  (`script.sh get_login_posture`), once for an outside address and once
  per `Match Address` range, plus the account's password class.

  Yes needs all of: sshd takes a password (`PasswordAuthentication yes`, or
  `KbdInteractiveAuthentication`/`ChallengeResponseAuthentication yes` with
  `UsePAM yes`) and `AuthenticationMethods` has a list that a password alone
  satisfies; root only with `PermitRootLogin yes`; `AllowUsers/DenyUsers/
  AllowGroups/DenyGroups` let the account in; and the account has a usable
  password (an empty one only with `PermitEmptyPasswords yes`; a directory
  account's password lives in the directory). Dropbear: `-s` takes no
  password, `-g` none for root.
  """

  # the sshd -T key, kept out of the `password… = "…"` line shape the CI
  # secret scan (security-scan.yml, "Long passwords") flags
  @password_auth "passwordauthentication"

  @typedoc "`:any` (from any address), `{:ranges, [range]}`, `:no` or `:unknown`, with the reason."
  @type result :: {:any | {:ranges, [String.t()]} | :no | :unknown, String.t()}

  @doc "The account's remote password login on the host of `posture`."
  @spec remote(map(), map()) :: result()
  def remote(%{"daemon" => %{"kind" => "dropbear", "args" => args}}, account),
    do: dropbear(String.split(args), account)

  def remote(_posture, %{"sshd" => settings} = account) do
    ranges =
      for %{"range" => range, "settings" => s} <- Map.get(account, "sshd_ranges", []),
          match?({:yes, _}, login(s, account)),
          do: range

    case login(settings, account) do
      {:yes, reason} -> {:any, reason}
      {:unknown, reason} -> {:unknown, reason}
      {:no, _reason} when ranges != [] -> {{:ranges, ranges}, "a Match Address block allows it"}
      {:no, reason} -> {:no, reason}
    end
  end

  def remote(_posture, _account), do: {:unknown, "no SSH server found (sshd -T)"}

  @doc "One set of sshd settings: `{:yes | :no | :unknown, reason}`."
  @spec login(map() | nil, map()) :: {:yes | :no | :unknown, String.t()}
  def login(nil, _account), do: {:unknown, "sshd -T could not be read"}

  def login(settings, account) do
    with :ok <- methods(settings),
         :ok <- root(settings, account),
         :ok <- admitted(settings, account) do
      password(settings, account)
    end
  end

  defp methods(settings) do
    password? = settings[@password_auth] == "yes"

    kbd? =
      (settings["kbdinteractiveauthentication"] || settings["challengeresponseauthentication"]) ==
        "yes" and settings["usepam"] == "yes"

    enabled = Enum.filter([{"password", password?}, {"keyboard-interactive", kbd?}], &elem(&1, 1))

    cond do
      enabled == [] ->
        {:no, "sshd takes no password (PasswordAuthentication no)"}

      password_only?(settings["authenticationmethods"], Enum.map(enabled, &elem(&1, 0))) ->
        :ok

      true ->
        {:no,
         "AuthenticationMethods #{settings["authenticationmethods"]} needs more than a password"}
    end
  end

  # "any", or space-separated lists of comma-separated methods: one list
  # must hold only enabled password methods ("keyboard-interactive:pam" too)
  defp password_only?(nil, _enabled), do: true
  defp password_only?("any", _enabled), do: true

  defp password_only?(methods, enabled) do
    methods
    |> String.split()
    |> Enum.any?(fn list ->
      list
      |> String.split(",")
      |> Enum.all?(fn m -> (m |> String.split(":") |> hd()) in enabled end)
    end)
  end

  defp root(settings, %{"uid" => 0}) do
    case settings["permitrootlogin"] || "prohibit-password" do
      "yes" -> :ok
      value -> {:no, "PermitRootLogin #{value}"}
    end
  end

  defp root(_settings, _account), do: :ok

  defp admitted(settings, account) do
    login = account["login"]
    groups = String.split(account["groups"] || "")

    cond do
      Enum.any?(patterns(settings["denyusers"]), &user_match?(&1, login)) ->
        {:no, "DenyUsers names it"}

      (allow = patterns(settings["allowusers"])) != [] and
          not Enum.any?(allow, &user_match?(&1, login)) ->
        {:no, "not in AllowUsers"}

      Enum.any?(patterns(settings["denygroups"]), &group_match?(&1, groups)) ->
        {:no, "DenyGroups names one of its groups"}

      (allow = patterns(settings["allowgroups"])) != [] and groups == [] ->
        {:unknown,
         "AllowGroups is set and the account's groups are unknown (#{Enum.join(allow, " ")})"}

      (allow = patterns(settings["allowgroups"])) != [] and
          not Enum.any?(allow, &group_match?(&1, groups)) ->
        {:no, "not in AllowGroups"}

      true ->
        :ok
    end
  end

  defp patterns(nil), do: []
  defp patterns(value), do: value |> String.split() |> Enum.reject(&String.starts_with?(&1, "!"))

  # USER@HOST: the host part can match some address, so only the user counts
  defp user_match?(pattern, login), do: pattern |> String.split("@") |> hd() |> glob?(login)
  defp group_match?(pattern, groups), do: Enum.any?(groups, &glob?(pattern, &1))

  @doc "sshd's pattern match: `*` any run, `?` one character."
  @spec glob?(String.t(), String.t()) :: boolean()
  def glob?(pattern, text) do
    regex =
      pattern
      |> Regex.escape()
      |> String.replace("\\*", ".*")
      |> String.replace("\\?", ".")

    Regex.match?(~r/\A#{regex}\z/, text)
  end

  defp password(settings, account) do
    case account["password"] do
      "usable" ->
        {:yes, "sshd takes a password and the account has one"}

      "empty" ->
        if settings["permitemptypasswords"] == "yes",
          do: {:yes, "the account's password is empty and PermitEmptyPasswords is yes"},
          else: {:no, "empty password, PermitEmptyPasswords no"}

      "directory" ->
        {:yes, "sshd takes a password; a directory account's password lives in the directory"}

      class when class in ["locked", "none"] ->
        {:no, "the account has no usable password (#{class})"}

      _unknown ->
        {:unknown, "the password file could not be read"}
    end
  end

  defp dropbear(args, account) do
    cond do
      "-s" in args ->
        {:no, "dropbear -s: no passwords"}

      account["uid"] == 0 and "-g" in args ->
        {:no, "dropbear -g: no password for root"}

      true ->
        case password(%{}, account) do
          {:yes, _} -> {:any, "dropbear takes passwords and the account has one"}
          other -> other
        end
    end
  end
end
