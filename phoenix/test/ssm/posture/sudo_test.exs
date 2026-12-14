defmodule Ssm.Posture.SudoTest do
  use ExUnit.Case, async: true

  alias Ssm.Posture.Sudo

  defp sudo(out, exit \\ 0), do: Sudo.sudo(%{"exit" => exit, "output" => out})

  test "parses sudo -l -U output into a level" do
    assert %{level: :none} = sudo("User bob is not allowed to run sudo on box.", 1)
    assert %{level: :unknown} = sudo("sudo: unknown user: ghost", 1)
    assert %{level: :none, source: nil} = Sudo.sudo(nil)

    out = """
    Matching Defaults entries for wim on box:
        env_reset, mail_badpass, secure_path=/usr/sbin\\:/usr/bin

    User wim may run the following commands on box:
        (ALL : ALL) ALL
    """

    assert %{level: :all, nopasswd: false} = sudo(out)

    assert %{level: :all, nopasswd: true} =
             sudo("User wim may run the following commands on box:\n    (ALL) NOPASSWD: ALL\n")

    limited = """
    User deploy may run the following commands on box:
        (root) NOPASSWD: /usr/bin/systemctl restart nginx, /usr/sbin/nginx -t
        (postgres) ALL
    """

    # ALL as postgres is not root; systemctl is a root shell command
    assert %{level: :limited, nopasswd: true, escape: "/usr/bin/systemctl restart nginx"} =
             sudo(limited)

    assert %{level: :limited, escape: nil, commands: ["/usr/sbin/nginx -t"]} =
             sudo("User d may run the following commands on b:\n    (root) /usr/sbin/nginx -t\n")

    assert %{level: :none} =
             sudo("User d may run the following commands on b:\n    (www-data) ALL\n")
  end

  test "doas: the last matching rule wins; groups match with a colon" do
    wim = %{"login" => "wim", "groups" => "wim wheel"}

    assert %{level: :all, nopasswd: true, source: "doas"} =
             Sudo.doas(["permit nopass :wheel"], wim)

    assert %{level: :none} = Sudo.doas(["permit :wheel", "deny wim"], wim)

    assert %{level: :limited, commands: ["reboot"]} =
             Sudo.doas(["permit wim as root cmd reboot"], wim)

    assert %{level: :none} = Sudo.doas(["permit wim as www cmd ls"], wim)
    assert %{level: :all} = Sudo.doas(["permit persist setenv { PATH } wim"], wim)

    # the wider of sudo and doas
    account = Map.put(wim, "sudo", nil)
    assert %{level: :all, source: "doas"} = Sudo.rights(%{"doas" => ["permit wim"]}, account)
  end
end
