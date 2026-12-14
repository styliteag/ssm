defmodule Ssm.Posture.SuTest do
  use ExUnit.Case, async: true

  alias Ssm.Posture.Su

  @root %{"login" => "root", "uid" => 0, "gid" => 0, "password" => "usable", "groups" => "root"}
  @wim %{
    "login" => "wim",
    "uid" => 1000,
    "gid" => 1000,
    "password" => "usable",
    "groups" => "wim"
  }

  defp posture(pam, opts \\ []) do
    %{
      "su" => %{"binary" => Keyword.get(opts, :binary, true), "pam_found" => true, "pam" => pam},
      "groups" => Keyword.get(opts, :groups, %{"wheel" => %{"gid" => 10, "members" => "alice"}}),
      "accounts" => [Map.merge(@root, Keyword.get(opts, :root, %{})), @wim]
    }
  end

  defp root(posture, account), do: elem(Su.root(posture, account), 0)

  test "su to root with root's password, unless a PAM rule keeps the account out" do
    for {pam, opts, account, expected} <- [
          {[], [], @wim, :yes},
          {["auth required pam_wheel.so use_uid"], [], @wim, :no},
          {["auth required pam_wheel.so use_uid"], [], %{@wim | "login" => "alice"}, :yes},
          # membership through the primary gid or id -Gn
          {["auth requisite pam_wheel.so"], [], %{@wim | "gid" => 10}, :yes},
          {["auth required pam_wheel.so group=admins"], [], %{@wim | "groups" => "wim admins"},
           :yes},
          {["auth required pam_wheel.so deny group=wim"], [], @wim, :no},
          # FreeBSD and pam_succeed_if
          {["auth requisite pam_group.so no_warn group=wheel root_only fail_safe ruser"], [],
           @wim, :no},
          {["auth required pam_succeed_if.so user ingroup wheel"], [], @wim, :no},
          # no wheel group: pam_wheel uses the gid 0 group
          {["auth required pam_wheel.so"],
           [groups: %{"root" => %{"gid" => 0, "members" => "wim"}}], @wim, :yes},
          # sufficient + trust: the group without a password
          {["auth sufficient pam_wheel.so trust use_uid"], [], %{@wim | "login" => "alice"},
           :no_password},
          {[], [root: %{"password" => "locked"}], @wim, :no},
          {[], [root: %{"password" => "unknown"}], @wim, :unknown},
          {[], [binary: false], @wim, :no}
        ] do
      assert root(posture(pam, opts), account) == expected, inspect({pam, opts, account})
    end

    assert Su.root(posture([]), @root) == {:na, "root"}
  end
end
