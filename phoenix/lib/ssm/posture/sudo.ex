defmodule Ssm.Posture.Sudo do
  @moduledoc """
  An account's root rights through sudo or doas. Pure, from
  `script.sh get_login_posture`: the output of `sudo -n -l -U <login>`
  (sudo evaluates sudoers, includes, groups and LDAP itself) and the rule
  lines of `doas.conf`.

  Levels: `:all` (any command as root), `:limited` (some commands; `escape`
  names one that opens a root shell anyway, like `bash`, `vi` or `less`),
  `:none`, `:unknown`. `nopasswd` when such a rule needs no password. A rule
  that runs only as another user than root does not count.
  """

  # commands that give a root shell or write any file when run as root
  @escapes ~w(sh bash dash zsh ksh csh tcsh fish su sudo doas env vi vim nvim nano emacs less more
              man find awk gawk perl python python2 python3 ruby lua php node tee cp mv dd tar
              chmod chown rsync git systemctl journalctl crontab passwd visudo docker podman)

  @tags ~w(NOPASSWD PASSWD SETENV NOSETENV NOEXEC EXEC LOG_INPUT NOLOG_INPUT LOG_OUTPUT
           NOLOG_OUTPUT MAIL NOMAIL FOLLOW NOFOLLOW INTERCEPT NOINTERCEPT)

  @type rights :: %{
          level: :all | :limited | :none | :unknown,
          nopasswd: boolean(),
          commands: [String.t()],
          escape: String.t() | nil,
          source: String.t() | nil
        }

  @doc "The account's rights: the wider of sudo and doas."
  @spec rights(map(), map()) :: rights()
  def rights(posture, account) do
    [sudo(account["sudo"]), doas(posture["doas"] || [], account)]
    |> Enum.max_by(&rank/1)
  end

  defp rank(%{level: level, nopasswd: nopasswd, escape: escape}) do
    base = %{none: 0, unknown: 1, limited: 2, all: 4}[level]
    base + if(escape, do: 1, else: 0) + if(nopasswd and level != :none, do: 0.5, else: 0)
  end

  defp none(source),
    do: %{level: :none, nopasswd: false, commands: [], escape: nil, source: source}

  @doc "Rights from the output of `sudo -l -U` (`nil`: sudo is not installed)."
  @spec sudo(map() | nil) :: rights()
  def sudo(nil), do: none(nil)

  def sudo(%{"output" => out}) do
    cond do
      out =~ "is not allowed to run sudo" -> none("sudo")
      out =~ ~r/unknown user/i -> %{none("sudo") | level: :unknown}
      out =~ "may run the following commands" -> out |> entries() |> summarize("sudo")
      true -> %{none("sudo") | level: :unknown}
    end
  end

  # the indented lines after "User x may run the following commands on y:"
  defp entries(out) do
    out
    |> String.split("\n")
    |> Enum.drop_while(&(not String.contains?(&1, "may run the following commands")))
    |> Enum.drop(1)
    |> Enum.map(&String.trim/1)
    |> Enum.reject(&(&1 == ""))
    |> Enum.map(&entry/1)
  end

  defp entry(line) do
    {runas, rest} =
      case Regex.run(~r/\A\(([^)]*)\)\s*(.*)\z/, line) do
        [_, runas, rest] -> {runas, rest}
        nil -> {nil, line}
      end

    {tags, commands} = strip_tags(rest, [])

    %{
      root: runas == nil or runas =~ ~r/\b(ALL|root)\b/,
      nopasswd: "NOPASSWD" in tags,
      commands:
        commands |> String.split(~r/,\s*/) |> Enum.map(&String.trim/1) |> Enum.reject(&(&1 == ""))
    }
  end

  defp strip_tags(text, tags) do
    case Regex.run(~r/\A([A-Z_]+):\s*(.*)\z/, text) do
      [_, tag, rest] -> if tag in @tags, do: strip_tags(rest, [tag | tags]), else: {tags, text}
      nil -> {tags, text}
    end
  end

  defp summarize(entries, source) do
    root = Enum.filter(entries, & &1.root)
    all = Enum.filter(root, &("ALL" in &1.commands))
    commands = Enum.flat_map(root, & &1.commands) |> Enum.uniq()

    cond do
      all != [] ->
        %{
          level: :all,
          nopasswd: Enum.any?(all, & &1.nopasswd),
          commands: ["ALL"],
          escape: nil,
          source: source
        }

      root != [] ->
        %{
          level: :limited,
          nopasswd: Enum.any?(root, & &1.nopasswd),
          commands: commands,
          escape: Enum.find(commands, &escape?/1),
          source: source
        }

      true ->
        none(source)
    end
  end

  defp escape?(command) do
    command |> String.split() |> List.first("") |> Path.basename() |> then(&(&1 in @escapes))
  end

  @doc """
  Rights from `doas.conf` rules (`permit|deny [options] identity [as target]
  [cmd command [args…]]`); the last matching rule wins, as in doas.
  """
  @spec doas([String.t()], map()) :: rights()
  def doas(lines, account) do
    groups = String.split(account["groups"] || "")

    lines
    |> Enum.map(&doas_rule/1)
    |> Enum.filter(&(&1 && doas_match?(&1.identity, account["login"], groups)))
    |> List.last()
    |> case do
      %{verb: "permit", target: target} = rule when target in [nil, "root"] ->
        if rule.cmd,
          do: %{
            level: :limited,
            nopasswd: rule.nopass,
            commands: [rule.cmd],
            escape: if(escape?(rule.cmd), do: rule.cmd),
            source: "doas"
          },
          else: %{
            level: :all,
            nopasswd: rule.nopass,
            commands: ["ALL"],
            escape: nil,
            source: "doas"
          }

      _none ->
        none(if(lines == [], do: nil, else: "doas"))
    end
  end

  defp doas_rule(line) do
    tokens = line |> String.replace(~r/setenv\s*\{[^}]*\}/, "") |> String.split()

    case tokens do
      [verb | rest] when verb in ["permit", "deny"] ->
        {options, [identity | tail]} =
          Enum.split_while(rest, &(&1 in ~w(nopass nolog persist keepenv)))

        {target, tail} = take_word(tail, "as")
        {cmd, _args} = take_word(tail, "cmd")

        %{
          verb: verb,
          identity: identity,
          target: target,
          cmd: cmd,
          nopass: "nopass" in options
        }

      _ ->
        nil
    end
  rescue
    MatchError -> nil
  end

  defp take_word([word, value | rest], word), do: {value, rest}
  defp take_word(tokens, _word), do: {nil, tokens}

  defp doas_match?(":" <> group, _login, groups), do: group in groups
  defp doas_match?(identity, login, _groups), do: identity == login
end
