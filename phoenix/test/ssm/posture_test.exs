defmodule Ssm.PostureTest do
  use Ssm.DataCase, async: false

  import Ssm.Fixtures

  alias Ssm.Posture
  alias Ssm.Ssh.{MockClient, Result}

  @command "sh .ssm/script.sh get_login_posture"

  @report %{
    "daemon" => %{"kind" => "openssh"},
    "shadow" => true,
    "su" => %{"binary" => true, "pam_found" => true, "pam" => []},
    "doas" => [],
    "groups" => %{},
    "ranges" => [],
    "accounts" => [
      %{
        "login" => "root",
        "uid" => 0,
        "gid" => 0,
        "password" => "usable",
        "groups" => "root",
        "sshd" => %{
          "passwordauthentication" => "yes",
          "usepam" => "yes",
          "permitrootlogin" => "yes"
        },
        "sshd_ranges" => [],
        "sudo" => nil
      },
      %{
        "login" => "wim",
        "uid" => 1000,
        "gid" => 1000,
        "password" => "locked",
        "groups" => "wim",
        "sshd" => %{"passwordauthentication" => "yes", "usepam" => "yes"},
        "sshd_ranges" => [],
        "sudo" => %{
          "exit" => 0,
          "output" => "User wim may run the following commands on h:\n    (ALL) NOPASSWD: ALL\n"
        }
      }
    ]
  }

  setup do
    start_supervised!(MockClient)
    payload = Jason.encode!(%{version: "x", sha256: Ssm.Ssh.ScriptRunner.script_sha256()})
    MockClient.set_default_exec(%Result{stdout: payload})
    %{host: host_fixture(%{name: "web1"})}
  end

  test "reads, stores and rates a host's login posture", %{host: host} do
    MockClient.set_exec(host.id, @command, %Result{stdout: Jason.encode!(@report)})

    assert {:ok, %{report: report, error: nil}} = Posture.check_host(host.id)
    assert report["accounts"] |> length() == 2

    rated = Posture.rated(Posture.get(Ssm.Scope.global(), host.id))
    assert rated.worst == :critical
    assert Enum.sort(rated.flags) == [:password_login, :su_root, :sudo_all]

    root = Enum.find(rated.accounts, &(&1.login == "root"))
    assert root.ssh.level == :critical
    wim = Enum.find(rated.accounts, &(&1.login == "wim"))
    assert {wim.ssh.level, wim.su.level, wim.sudo.text} == {:ok, :warning, "ALL, no password"}
  end

  test "root's own sudo is not a finding: it is root already" do
    sudo_all = %{
      "exit" => 0,
      "output" => "User root may run the following commands on h:\n    (ALL) ALL\n"
    }

    report =
      update_in(@report["accounts"], fn [root, wim] ->
        [%{root | "sudo" => sudo_all}, %{wim | "sudo" => %{"exit" => 1, "output" => ""}}]
      end)

    rated = Ssm.Posture.Rating.rate(report)
    root = Enum.find(rated.accounts, &(&1.login == "root"))
    assert {root.su.level, root.sudo.level, root.sudo.text} == {:na, :na, "–"}
    refute :sudo_all in rated.flags
  end

  test "facts show UsePAM and whether passwd -l root keeps key logins" do
    facts = Ssm.Posture.Rating.rate(@report).facts
    assert hd(facts) =~ "UsePAM yes"
    assert "passwd -l root keeps root's SSH key login (UsePAM yes)" in facts

    no_pam =
      update_in(@report["accounts"], fn [root, wim] ->
        [put_in(root["sshd"]["usepam"], "no"), wim]
      end)

    facts = Ssm.Posture.Rating.rate(no_pam).facts
    assert hd(facts) =~ "UsePAM no"
    assert "passwd -l root would block root's SSH key login too (UsePAM no)" in facts

    locked =
      update_in(@report["accounts"], fn [root, wim] -> [%{root | "password" => "none"}, wim] end)

    refute Enum.any?(Ssm.Posture.Rating.rate(locked).facts, &(&1 =~ "passwd -l"))
  end

  test "a failed read keeps the last report and records the error", %{host: host} do
    MockClient.set_exec(host.id, @command, %Result{stdout: Jason.encode!(@report)})
    {:ok, _} = Posture.check_host(host.id)

    MockClient.set_exec(host.id, @command, %Result{exit_code: 1, stderr: "boom"})
    assert {:ok, %{report: %{"accounts" => [_, _]}, error: error}} = Posture.check_host(host.id)
    assert is_binary(error)
  end

  test "a disabled host is refused before any SSH and forgets its row", %{host: host} do
    MockClient.set_exec(host.id, @command, %Result{stdout: Jason.encode!(@report)})
    {:ok, _} = Posture.check_host(host.id)

    {:ok, _} = Ssm.Hosts.update_host(host, %{disabled: true})
    assert Posture.get(Ssm.Scope.global(), host.id) == nil

    calls = length(MockClient.calls().exec)
    assert Posture.check_host(host.id) == {:error, :disabled}
    assert length(MockClient.calls().exec) == calls
  end

  describe "acknowledging a finding" do
    setup %{host: host} do
      MockClient.set_exec(host.id, @command, %Result{stdout: Jason.encode!(@report)})
      {:ok, _} = Posture.check_host(host.id)
      :ok
    end

    defp rated(host), do: Posture.rated(Posture.get(Ssm.Scope.global(), host.id))

    test "takes the finding out of the flags until it changes; audited", %{host: host} do
      scope = Ssm.Scope.global()

      assert {:error, %Ecto.Changeset{}} =
               Posture.ack(scope, host.id, "wim", "sudo", " ", "admin")

      assert {:error, :no_finding} = Posture.ack(scope, host.id, "wim", "ssh", "x", "admin")
      assert {:error, :not_found} = Posture.ack(scope, host.id, "ghost", "sudo", "x", "admin")

      assert {:ok, _} = Posture.ack(scope, host.id, "wim", "sudo", "build box", "admin")
      assert hd(Ssm.Activity.list()).action == "posture_ack"

      rated = rated(host)
      refute :sudo_all in rated.flags
      wim = Enum.find(rated.accounts, &(&1.login == "wim"))
      assert %{ack: %{comment: "build box", created_by: "admin"}} = wim.sudo
      assert Posture.rated_all(scope)[host.id].flags == rated.flags

      # sudo now asks for a password: another finding, the acknowledgement no longer applies
      report =
        put_in(
          @report,
          ["accounts", Access.at(1), "sudo", "output"],
          "User wim may run the following commands on h:\n    (ALL) ALL\n"
        )

      MockClient.set_exec(host.id, @command, %Result{stdout: Jason.encode!(report)})
      {:ok, _} = Posture.check_host(host.id)
      rated = rated(host)
      assert :sudo_all in rated.flags
      wim = Enum.find(rated.accounts, &(&1.login == "wim"))
      assert {wim.sudo.ack, wim.sudo.stale_ack.finding} == {nil, "ALL, no password"}
    end

    test "withdraw brings it back; an out-of-scope host is not found", %{host: host} do
      scope = Ssm.Scope.global()
      {:ok, _} = Posture.ack(scope, host.id, "wim", "su", "ok", "admin")
      refute :su_root in rated(host).flags

      assert :ok = Posture.unack(scope, host.id, "wim", "su", "admin")
      assert :su_root in rated(host).flags
      assert hd(Ssm.Activity.list()).action == "posture_unack"

      other = %Ssm.Scope{customers: ["nobody"], groups: :all}
      assert {:error, :not_found} = Posture.ack(other, host.id, "wim", "su", "ok", "op")
      assert {:error, :not_found} = Posture.unack(scope, host.id, "wim", "su", "admin")
    end

    test "acknowledge all: every open finding with one comment, each audited", %{host: host} do
      scope = Ssm.Scope.global()
      {:ok, _} = Posture.ack(scope, host.id, "wim", "su", "earlier", "admin")
      open = for a <- rated(host).accounts, c <- [a.ssh, a.su, a.sudo], open?(c), do: c

      # a blank comment stores nothing
      assert {:error, %Ecto.Changeset{}} = Posture.ack_all(scope, host.id, " ", "admin")
      assert map_size(Posture.acks(host.id)) == 1

      entries = length(Ssm.Activity.list())
      assert {:ok, count} = Posture.ack_all(scope, host.id, "lab hosts", "admin")
      assert count == length(open) and count > 0
      assert length(Ssm.Activity.list()) == entries + count

      rated = rated(host)
      assert rated.flags == []
      refute Enum.any?(rated.accounts, fn a -> Enum.any?([a.ssh, a.su, a.sudo], &open?/1) end)
      # an earlier acknowledgement keeps its own comment
      assert Posture.acks(host.id)[{"wim", "su"}].comment == "earlier"

      assert {:error, :no_finding} = Posture.ack_all(scope, host.id, "again", "admin")
      other = %Ssm.Scope{customers: ["nobody"], groups: :all}
      assert {:error, :not_found} = Posture.ack_all(other, host.id, "x", "op")
    end

    defp open?(cell), do: Ssm.Posture.Rating.open?(cell)
  end
end
