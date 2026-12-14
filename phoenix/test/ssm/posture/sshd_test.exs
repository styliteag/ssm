defmodule Ssm.Posture.SshdTest do
  use ExUnit.Case, async: true

  alias Ssm.Posture.Sshd

  @open %{"passwordauthentication" => "yes", "usepam" => "yes", "authenticationmethods" => "any"}
  @user %{
    "login" => "wim",
    "uid" => 1000,
    "gid" => 1000,
    "password" => "usable",
    "groups" => "wim staff"
  }

  defp login(settings, account \\ @user), do: elem(Sshd.login(settings, account), 0)

  test "password login needs sshd to take a password and the account to have one" do
    for {settings, account, expected} <- [
          {@open, @user, :yes},
          {%{@open | "passwordauthentication" => "no"}, @user, :no},
          # keyboard-interactive counts only through PAM
          {%{
             "passwordauthentication" => "no",
             "kbdinteractiveauthentication" => "yes",
             "usepam" => "yes"
           }, @user, :yes},
          {%{
             "passwordauthentication" => "no",
             "kbdinteractiveauthentication" => "yes",
             "usepam" => "no"
           }, @user, :no},
          # older sshd: challengeresponseauthentication
          {%{"challengeresponseauthentication" => "yes", "usepam" => "yes"}, @user, :yes},
          {Map.put(@open, "authenticationmethods", "publickey"), @user, :no},
          {Map.put(@open, "authenticationmethods", "publickey,password"), @user, :no},
          {Map.put(@open, "authenticationmethods", "publickey password"), @user, :yes},
          {@open, %{@user | "password" => "locked"}, :no},
          {@open, %{@user | "password" => "none"}, :no},
          {@open, %{@user | "password" => "empty"}, :no},
          {Map.put(@open, "permitemptypasswords", "yes"), %{@user | "password" => "empty"}, :yes},
          {@open, %{@user | "password" => "directory"}, :yes},
          {@open, %{@user | "password" => "unknown"}, :unknown},
          {nil, @user, :unknown}
        ] do
      assert login(settings, account) == expected, inspect({settings, account})
    end
  end

  test "root needs PermitRootLogin yes; Allow/Deny lists admit or refuse" do
    root = %{@user | "login" => "root", "uid" => 0}
    assert login(@open, root) == :no
    assert login(Map.put(@open, "permitrootlogin", "prohibit-password"), root) == :no
    assert login(Map.put(@open, "permitrootlogin", "yes"), root) == :yes

    for {extra, expected} <- [
          {%{"allowusers" => "alice root"}, :no},
          {%{"allowusers" => "w* deploy@10.0.0.1"}, :yes},
          {%{"allowusers" => "wim@10.0.0.*"}, :yes},
          {%{"denyusers" => "wim"}, :no},
          {%{"allowgroups" => "admins"}, :no},
          {%{"allowgroups" => "sta?f"}, :yes},
          {%{"denygroups" => "staff"}, :no}
        ] do
      assert login(Map.merge(@open, extra)) == expected, inspect(extra)
    end

    assert login(Map.put(@open, "allowgroups", "staff"), %{@user | "groups" => ""}) == :unknown
  end

  test "remote: any address, only some Match Address ranges, or dropbear flags" do
    closed = %{@open | "passwordauthentication" => "no"}

    assert {:any, _} = Sshd.remote(%{}, Map.put(@user, "sshd", @open))

    account =
      @user
      |> Map.put("sshd", closed)
      |> Map.put("sshd_ranges", [%{"range" => "10.0.0.0/8", "settings" => @open}])

    assert {{:ranges, ["10.0.0.0/8"]}, _} = Sshd.remote(%{}, account)
    assert {:no, _} = Sshd.remote(%{}, Map.put(@user, "sshd", closed))
    assert {:unknown, _} = Sshd.remote(%{"daemon" => %{"kind" => "unknown"}}, @user)

    dropbear = fn args -> %{"daemon" => %{"kind" => "dropbear", "args" => args}} end
    assert {:any, _} = Sshd.remote(dropbear.("/usr/sbin/dropbear -F -p 22"), @user)
    assert {:no, _} = Sshd.remote(dropbear.("/usr/sbin/dropbear -s"), @user)
    assert {:no, _} = Sshd.remote(dropbear.("dropbear -g"), %{@user | "uid" => 0})
  end
end
