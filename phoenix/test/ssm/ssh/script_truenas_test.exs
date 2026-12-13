defmodule Ssm.Ssh.ScriptTrueNASTest do
  @moduledoc """
  TrueNAS writes `authorized_keys` from its configuration database (the
  user's `sshpubkey`). With `midclt` and `python3` there, `script.sh`
  writes the keys with `midclt call user.update` and lets the box write the
  file, as on the firewalls. The box is simulated: a fake `uname` names
  TrueNAS SCALE, a fake `midclt` keeps the users in a JSON file and writes
  the user's `authorized_keys` on `user.update`, as the middleware does.
  """

  use ExUnit.Case, async: true

  import Ssm.FakeScriptHost

  @old "ssh-ed25519 AAAAOLD admin@laptop"
  @ssm "ssh-ed25519 AAAASSM ssm"
  @new ~s(from="10.0.0.1",command="/bin/echo \\"hi\\"" ssh-rsa AAAANEW alice)

  setup do
    ctx = setup!()
    conf = Path.join(ctx.dir, "midconf")
    File.mkdir_p!(conf)
    users = [%{id: 1, uid: 0, username: "root", sshpubkey: @old <> "\n" <> @ssm}]
    File.write!(Path.join(conf, "users.json"), Jason.encode!(users))
    File.write!(ctx.root_keys, @old <> "\n" <> @ssm <> "\n")

    fake_bin(
      ctx,
      "uname",
      ~s(echo "Linux nas 6.12.15-production+truenas #1 SMP x86_64 GNU/Linux")
    )

    midclt = Path.join(ctx.dir, "midclt.py")

    File.write!(midclt, """
    import json, os, sys
    if os.getcwd().endswith("/.ssh"):
        sys.exit(9)
    conf = #{inspect(conf)}
    path = conf + "/users.json"
    users = json.load(open(path))
    _call, method, *args = sys.argv[1:]
    if method == "user.query":
        filters = json.loads(args[0]) if args else []
        print(json.dumps([u for u in users if all(u.get(f) == v for f, _op, v in filters)]))
    elif method == "user.update":
        if os.path.exists(conf + "/reject"):
            sys.exit(1)
        for u in users:
            if u["id"] == int(args[0]):
                u.update(json.loads(args[1]))
                if not os.path.exists(conf + "/no_sync"):
                    with open(#{inspect(ctx.root_keys)}, "w") as f:
                        f.write(u["sshpubkey"] + "\\n")
        json.dump(users, open(path, "w"))
        print("null")
    """)

    fake_bin(ctx, "midclt", ~s(exec python3 "#{midclt}" "$@"))
    Map.put(ctx, :conf, conf)
  end

  defp stored(ctx) do
    [%{"sshpubkey" => keys}] =
      ctx.conf |> Path.join("users.json") |> File.read!() |> Jason.decode!()

    keys
  end

  defp listed(ctx, login) do
    {out, 0} = run(ctx, ["get_ssh_keyfiles"])
    out |> Jason.decode!() |> Enum.find(&(&1["login"] == login))
  end

  test "a write goes through the middleware; TrueNAS writes the file", ctx do
    assert %{"readonly_condition" => ""} = listed(ctx, "root")

    assert {_, 0} = write(ctx, "root", @ssm <> "\n" <> @new <> "\n")

    assert stored(ctx) == @ssm <> "\n" <> @new
    keys = File.read!(ctx.root_keys)
    assert keys =~ "AAAANEW" and keys =~ "AAAASSM"
    refute keys =~ "AAAAOLD"

    ssh = Path.dirname(ctx.root_keys)
    assert [backup] = Path.wildcard(Path.join(ssh, "authorized_keys.backup.*"))
    assert File.read!(backup) =~ "AAAAOLD"
    assert %{"has_pragma" => true} = listed(ctx, "root")
  end

  test "keys the middleware refuses or does not write are taken back", ctx do
    File.touch!(Path.join(ctx.conf, "no_sync"))
    assert {out, 1} = write(ctx, "root", @ssm <> "\n" <> @new <> "\n")
    assert out =~ "put back"
    assert stored(ctx) == @old <> "\n" <> @ssm

    File.rm!(Path.join(ctx.conf, "no_sync"))
    File.touch!(Path.join(ctx.conf, "reject"))
    assert {out, 1} = write(ctx, "root", @ssm <> "\n" <> @new <> "\n")
    assert out =~ "put back"
    assert File.read!(ctx.root_keys) =~ "AAAAOLD"
  end

  test "a line that is no key line never reaches the middleware", ctx do
    assert {out, 1} = write(ctx, "root", @ssm <> "\ngarbage\n")
    assert out =~ "firewall_lines"
    assert stored(ctx) == @old <> "\n" <> @ssm
  end

  test "a login without a TrueNAS user is readonly, the others stay managed", ctx do
    home = add_user(ctx, "alice")
    File.mkdir_p!(Path.join(home, ".ssh"))
    File.write!(Path.join(home, ".ssh/authorized_keys"), @old <> "\n")

    assert %{"readonly_scope" => "user"} = listed(ctx, "alice")
    assert {out, 1} = write(ctx, "alice", @new <> "\n")
    assert out =~ "readonly"
  end

  test "without midclt the whole box stays readonly", ctx do
    File.rm!(Path.join([ctx.dir, "bin", "midclt"]))

    assert %{"readonly_condition" => "Product is Truenas Scale"} = listed(ctx, "root")
    assert {out, 1} = write(ctx, "root", @ssm <> "\n")
    assert out =~ "readonly"
    assert File.read!(ctx.root_keys) =~ "AAAAOLD"
  end
end
