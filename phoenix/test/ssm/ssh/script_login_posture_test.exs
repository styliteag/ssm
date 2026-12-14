defmodule Ssm.Ssh.ScriptLoginPostureTest do
  @moduledoc """
  `script.sh get_login_posture` on a simulated box: a fake `sshd -T -C`
  answers per login and address, a fake `sudo -l -U` per login, and the
  shadow, PAM and group files live under `SSM_SYSROOT`. The script only
  reads; it reports password classes, never a hash.
  """

  use ExUnit.Case, async: true

  import Ssm.FakeScriptHost

  @hash "$6$saltsalt$Zr3c0nN3ct3dHashValue"

  setup do
    ctx = setup!()
    etc = Path.join(ctx.dir, "etc")
    File.mkdir_p!(Path.join(etc, "pam.d"))
    File.mkdir_p!(Path.join(etc, "ssh"))
    File.mkdir_p!(Path.join(ctx.dir, "sshd"))
    File.mkdir_p!(Path.join(ctx.dir, "sudo"))

    add_user(ctx, "alice", 1000, 1000)
    add_user(ctx, "bob", 1001, 1001)

    File.write!(Path.join(ctx.dir, "passwd"), "svc:x:998:998::/srv:/usr/sbin/nologin\n", [:append])

    File.write!(Path.join(etc, "shadow"), """
    root:#{@hash}:19000:0:99999:7:::
    alice:#{@hash}:19000:0:99999:7:::
    bob:!#{@hash}:19000:0:99999:7:::
    svc:*:19000:0:99999:7:::
    """)

    File.write!(Path.join(etc, "group"), "wheel:x:10:alice\nroot:x:0:\n")

    File.write!(Path.join(etc, "pam.d/su"), """
    # auth sufficient pam_wheel.so trust
    auth       required   pam_wheel.so use_uid group=wheel
    auth       include    system-auth
    """)

    File.write!(Path.join(etc, "ssh/sshd_config"), """
    PasswordAuthentication no
    Match Address 10.0.0.0/8,!10.9.9.9
        PasswordAuthentication yes
    """)

    # getent for passwd and group from the test's files
    fake_bin(ctx, "getent", """
    case "$1" in
      passwd) if [ -n "$2" ]; then grep "^$2:" "#{ctx.dir}/passwd"; else cat "#{ctx.dir}/passwd"; fi ;;
      group) grep "^$2:" "#{etc}/group" ;;
    esac\
    """)

    # sshd -T -C user=<login>,host=…,addr=<addr>: <dir>/sshd/<login>@<addr>, else base
    fake_bin(ctx, "sshd", """
    spec="$3"
    user=$(printf "%s" "$spec" | tr ',' '\\n' | sed -n 's/^user=//p')
    addr=$(printf "%s" "$spec" | tr ',' '\\n' | sed -n 's/^addr=//p')
    f="#{ctx.dir}/sshd/$user@$addr"
    [ -f "$f" ] || f="#{ctx.dir}/sshd/base"
    cat "$f"\
    """)

    File.write!(Path.join(ctx.dir, "sshd/base"), """
    port 22
    usepam yes
    passwordauthentication no
    kbdinteractiveauthentication no
    permitrootlogin prohibit-password
    authenticationmethods any
    allowusers alice
    allowusers root
    """)

    File.write!(Path.join(ctx.dir, "sshd/alice@10.0.0.0"), """
    passwordauthentication yes
    usepam yes
    """)

    # id -Gn <login>: the account's groups (directory groups included)
    fake_bin(ctx, "id", """
    case "$2" in
      alice) echo "alice wheel" ;;
      *) exit 1 ;;
    esac\
    """)

    fake_bin(ctx, "sudo", """
    f="#{ctx.dir}/sudo/$4"
    if [ -f "$f" ]; then cat "$f"; else echo "User $4 is not allowed to run sudo on box."; exit 1; fi\
    """)

    File.write!(Path.join(ctx.dir, "sudo/alice"), """
    User alice may run the following commands on box:
        (ALL : ALL) NOPASSWD: ALL
    """)

    ctx
  end

  defp posture(ctx, args \\ []) do
    {out, 0} =
      System.cmd("sh", [ctx.script, "get_login_posture" | args],
        env: [{"SSM_SYSROOT", ctx.dir} | env(ctx)],
        stderr_to_stdout: true
      )

    {out, Jason.decode!(out)}
  end

  defp account(posture, login), do: Enum.find(posture["accounts"], &(&1["login"] == login))

  test "reports each account's password class, never the hash", ctx do
    {out, p} = posture(ctx)

    refute out =~ "$6$"
    refute out =~ "Zr3c0nN3ct3d"
    assert p["shadow"] == true
    assert %{"password" => "usable", "uid" => 0} = account(p, "root")
    assert %{"password" => "usable", "uid" => 1000, "gid" => 1000} = account(p, "alice")
    assert %{"password" => "locked"} = account(p, "bob")
    assert account(p, "alice")["groups"] == "alice wheel"
    assert account(p, "bob")["groups"] == ""
    # a shell that refuses logins is no account here
    refute account(p, "svc")
  end

  test "sshd settings per account, from any address and from each Match Address range", ctx do
    {_out, p} = posture(ctx)

    assert p["daemon"] == %{"kind" => "openssh"}
    assert p["ranges"] == ["10.0.0.0/8,!10.9.9.9"]

    alice = account(p, "alice")
    assert alice["sshd"]["passwordauthentication"] == "no"
    assert alice["sshd"]["allowusers"] == "alice root"
    assert alice["sshd"]["permitrootlogin"] == "prohibit-password"

    assert [%{"range" => "10.0.0.0/8,!10.9.9.9", "settings" => settings}] = alice["sshd_ranges"]
    assert settings["passwordauthentication"] == "yes"
  end

  test "su's PAM restriction, the groups it names, and sudo per account", ctx do
    {_out, p} = posture(ctx)

    assert p["su"]["pam_found"] == true
    assert p["su"]["pam"] == ["auth       required   pam_wheel.so use_uid group=wheel"]
    assert p["groups"]["wheel"] == %{"gid" => 10, "members" => "alice"}
    assert p["groups"]["root"] == %{"gid" => 0, "members" => ""}

    assert %{"exit" => 0, "output" => out} = account(p, "alice")["sudo"]
    assert out =~ "NOPASSWD: ALL"
    assert %{"exit" => 1} = account(p, "bob")["sudo"]
  end

  test "an asked directory login is listed; a box without shadow says unknown", ctx do
    File.write!(Path.join(ctx.dir, "passwd"), "carol:x:5000:5000::/home/carol:/bin/bash\n", [
      :append
    ])

    File.rm!(Path.join(ctx.dir, "etc/shadow"))
    {_out, p} = posture(ctx, ["carol"])

    assert p["shadow"] == false
    assert %{"password" => "unknown"} = account(p, "carol")
  end
end
