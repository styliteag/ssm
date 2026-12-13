defmodule Ssm.Ssh.ScriptHomeStateTest do
  @moduledoc """
  `get_ssh_keyfiles <login>…` (real `script.sh`): a login ssm asks about
  whose home is not there — an unmounted pool on an inactive HA node, an
  unknown login — comes back with a `home_state` code instead of looking
  like "no keys"; a login whose home is there but has no file stays out.
  """
  use ExUnit.Case, async: true

  import Ssm.FakeScriptHost

  setup do
    ctx = setup!()
    there = add_user(ctx, "there", 1001, 1001)
    gone = add_user(ctx, "gone", 1002, 1002)
    File.rm_rf!(gone)
    Map.merge(ctx, %{there: there})
  end

  defp listing(ctx, args) do
    {out, 0} = run(ctx, ["get_ssh_keyfiles" | args])
    out |> Jason.decode!() |> Map.new(&{&1["login"], &1})
  end

  test "a missing home and an unknown login are reported, an empty home is not", ctx do
    entries = listing(ctx, ["gone", "nobody-here", "there"])

    assert entries["gone"]["home_state"] == "home_missing"
    assert entries["gone"]["keyfile"] == ""
    assert entries["nobody-here"]["home_state"] == "unknown_login"
    refute Map.has_key?(entries, "there")
  end

  test "without asked logins the listing is unchanged", ctx do
    refute Enum.any?(listing(ctx, []), fn {_login, e} -> Map.has_key?(e, "home_state") end)
  end

  test "an unsafe login argument is ignored", ctx do
    entries = listing(ctx, ["-x", "gone"])
    refute Map.has_key?(entries, "-x")
    assert entries["gone"]["home_state"] == "home_missing"
  end

  describe "a directory user getent does not enumerate (LDAP/AD, SSSD)" do
    # `getent passwd` lists only the local users; `getent passwd <name>`
    # also finds the directory's
    setup ctx do
      home = Path.join([ctx.dir, "home", "Administrator"])
      File.mkdir_p!(Path.join(home, ".ssh"))
      File.write!(Path.join(home, ".ssh/authorized_keys"), "ssh-ed25519 DIRKEY admin\n")

      directory = Path.join(ctx.dir, "directory")
      File.write!(directory, "Administrator:x:2002:5000::#{home}:/bin/bash\n")

      fake_bin(ctx, "getent", """
      if [ -n "$2" ]; then grep -h "^$2:" "#{ctx.dir}/passwd" "#{directory}"; else cat "#{ctx.dir}/passwd"; fi\
      """)

      :ok
    end

    test "an asked login is listed with its file", ctx do
      entry = listing(ctx, ["Administrator"])["Administrator"]

      assert entry["keyfile"] =~ "DIRKEY"
      assert entry["sha256"] != ""
      refute entry["home_state"]
    end

    test "a login nobody asks about stays out", ctx do
      refute Map.has_key?(listing(ctx, []), "Administrator")
    end

    test "asking for a login getent also enumerates lists it once", ctx do
      write_keys(ctx.there, "ssh-ed25519 THEREKEY there\n")
      {out, 0} = run(ctx, ["get_ssh_keyfiles", "there", "there"])
      assert out |> Jason.decode!() |> Enum.count(&(&1["login"] == "there")) == 1
    end
  end

  defp write_keys(home, content) do
    File.mkdir_p!(Path.join(home, ".ssh"))
    File.write!(Path.join(home, ".ssh/authorized_keys"), content)
  end
end
