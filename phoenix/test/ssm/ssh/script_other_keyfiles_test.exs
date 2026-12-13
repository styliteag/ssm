defmodule Ssm.Ssh.ScriptOtherKeyfilesTest do
  @moduledoc """
  `get_ssh_keyfiles` (real `script.sh`) reports, for every listed login,
  the other files sshd reads keys from (`AuthorizedKeysFile` of `sshd -T`,
  else OpenSSH's default `.ssh/authorized_keys .ssh/authorized_keys2`) and
  an `AuthorizedKeysCommand`: ssm does not manage them, so a key there
  survives a revocation. A link is reported, never read.
  """
  use ExUnit.Case, async: true

  import Ssm.FakeScriptHost

  setup do
    ctx = setup!()
    home = add_user(ctx, "admin", 1001, 1001)
    File.mkdir_p!(Path.join(home, ".ssh"))
    File.write!(Path.join(home, ".ssh/authorized_keys"), "ssh-ed25519 MANAGED admin\n")
    Map.put(ctx, :home, home)
  end

  defp sshd(ctx, config) do
    fake_bin(
      ctx,
      "sshd",
      ~s(if [ "$1" = "-T" ]; then printf '%s\\n' "#{config}"; else exit 1; fi)
    )
  end

  defp entry(ctx) do
    {out, 0} = run(ctx, ["get_ssh_keyfiles", "admin"])
    out |> Jason.decode!() |> Enum.find(&(&1["login"] == "admin"))
  end

  test "without sshd -T OpenSSH's default: authorized_keys2 is reported with its keys", ctx do
    fake_bin(ctx, "sshd", "exit 1")
    File.write!(Path.join(ctx.home, ".ssh/authorized_keys2"), "ssh-rsa OTHER windows\n")

    assert [other] = entry(ctx)["other_keyfiles"]
    assert other["path"] == Path.join(ctx.home, ".ssh/authorized_keys2")
    assert other["keyfile"] =~ "ssh-rsa OTHER windows"
    assert other["unsafe"] == ""
    assert entry(ctx)["keyfile"] =~ "MANAGED"
  end

  test "sshd reading only authorized_keys: nothing else is reported", ctx do
    sshd(ctx, "authorizedkeysfile .ssh/authorized_keys\nauthorizedkeyscommand none")
    File.write!(Path.join(ctx.home, ".ssh/authorized_keys2"), "ssh-rsa OTHER windows\n")

    assert entry(ctx)["other_keyfiles"] == []
    assert entry(ctx)["keys_command"] == ""
  end

  test "an absolute pattern with %u and %h is expanded", ctx do
    keys = Path.join(ctx.dir, "etc-keys")
    File.mkdir_p!(keys)
    File.write!(Path.join(keys, "admin"), "ssh-ed25519 CENTRAL admin\n")
    sshd(ctx, "authorizedkeysfile %h/.ssh/authorized_keys #{keys}/%u")

    assert [%{"path" => path, "keyfile" => content}] = entry(ctx)["other_keyfiles"]
    assert path == Path.join(keys, "admin")
    assert content =~ "CENTRAL"
  end

  test "a linked other file is reported, not read", ctx do
    fake_bin(ctx, "sshd", "exit 1")
    secret = Path.join(ctx.dir, "secret")
    File.write!(secret, "not for ssm\n")
    File.ln_s!(secret, Path.join(ctx.home, ".ssh/authorized_keys2"))

    assert [%{"unsafe" => "symlink", "keyfile" => ""}] = entry(ctx)["other_keyfiles"]
  end

  test "an AuthorizedKeysCommand is reported", ctx do
    sshd(
      ctx,
      "authorizedkeysfile .ssh/authorized_keys\nauthorizedkeyscommand /usr/bin/sss_ssh_authorizedkeys"
    )

    assert entry(ctx)["keys_command"] == "/usr/bin/sss_ssh_authorizedkeys"
  end

  test "AuthorizedKeysFile none: no file is reported", ctx do
    sshd(ctx, "authorizedkeysfile none")
    File.write!(Path.join(ctx.home, ".ssh/authorized_keys2"), "ssh-rsa OTHER windows\n")

    assert entry(ctx)["other_keyfiles"] == []
  end
end
