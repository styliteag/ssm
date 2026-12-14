defmodule SsmWeb.LoginPostureLiveTest do
  @moduledoc """
  Login security (`Ssm.Posture`) in the web UI: the host page's section
  and its "Check login security" button (operators and admins; a viewer
  sees the stored result and cannot start a read), the hosts list's badge
  and filters, the dashboard's counts.
  """

  use SsmWeb.OIDCCase

  import Phoenix.LiveViewTest
  import Ssm.Fixtures

  alias Ssm.Ssh.{MockClient, Result}

  @command "sh .ssm/script.sh get_login_posture deploy"

  @report %{
    "daemon" => %{"kind" => "openssh"},
    "shadow" => true,
    "su" => %{"binary" => true, "pam_found" => true, "pam" => []},
    "doas" => [],
    "groups" => %{},
    "ranges" => [],
    "accounts" => [
      %{
        "login" => "deploy",
        "uid" => 1000,
        "gid" => 1000,
        "password" => "usable",
        "groups" => "deploy",
        "sshd" => %{"passwordauthentication" => "yes", "usepam" => "yes"},
        "sshd_ranges" => [],
        "sudo" => %{
          "exit" => 0,
          "output" =>
            "User deploy may run the following commands on h:\n    (ALL) NOPASSWD: ALL\n"
        }
      },
      %{
        "login" => "backup",
        "uid" => 1001,
        "gid" => 1001,
        "password" => "locked",
        "groups" => "backup",
        "sshd" => %{"passwordauthentication" => "yes", "usepam" => "yes"},
        "sshd_ranges" => [],
        "sudo" => %{"exit" => 1, "output" => "User backup is not allowed to run sudo on h."}
      }
    ]
  }

  setup do
    start_supervised!(MockClient)
    payload = Jason.encode!(%{version: "x", sha256: Ssm.Ssh.ScriptRunner.script_sha256()})
    MockClient.set_default_exec(%Result{stdout: payload})
    host = host_fixture(%{name: "web1"})
    other = host_fixture(%{name: "web2"})
    authorization_fixture(user_fixture(), host, %{login: "deploy"})
    MockClient.set_exec(host.id, @command, %Result{stdout: Jason.encode!(@report)})
    %{host: host, other: other}
  end

  defp login_as(conn, provider, role), do: sso_login(conn, provider, %{"orbit_role" => role})

  test "keys and login security are separate tabs; the security tab reads nothing over SSH",
       %{conn: conn, provider: p, host: host} do
    {:ok, _} = Ssm.Posture.check_host(host.id)
    before = length(MockClient.calls().connect)

    {:ok, lv, _} = live(login_as(conn, p, "operator"), ~p"/diff?host_id=#{host.id}&tab=security")
    assert has_element?(lv, "#host-tab-security.tab-active")
    assert has_element?(lv, "#host-tab-security-worst", "password login")
    assert has_element?(lv, "#login-posture")
    refute has_element?(lv, "#host-keys")
    refute has_element?(lv, "#sync-host")
    assert length(MockClient.calls().connect) == before

    lv |> element("#host-tab-keys") |> render_click()
    assert_patch(lv, ~p"/diff?host_id=#{host.id}")
    assert has_element?(lv, "#host-keys")
    refute has_element?(lv, "#login-posture")
    render_async(lv)
    assert length(MockClient.calls().connect) > before

    # back to security and to keys again: the keys already read are kept
    lv |> element("#host-tab-security") |> render_click()
    read = length(MockClient.calls().connect)
    lv |> element("#host-tab-keys") |> render_click()
    render_async(lv)
    assert length(MockClient.calls().connect) == read
  end

  test "an operator checks a host; findings first, the rest behind Show",
       %{conn: conn, provider: p, host: host} do
    {:ok, lv, _} = live(login_as(conn, p, "operator"), ~p"/diff?host_id=#{host.id}&tab=security")
    assert has_element?(lv, "#login-posture-none")

    lv |> element("#login-posture-check") |> render_click()
    render_async(lv)

    assert has_element?(lv, "#login-posture-worst", "password login")
    assert has_element?(lv, "#login-posture-accounts #posture-deploy-ssh[data-level=critical]")
    assert has_element?(lv, "#posture-deploy-sudo", "ALL, no password")
    assert has_element?(lv, "#login-posture-rest #posture-backup")
  end

  test "a viewer sees the stored result but cannot start a read",
       %{conn: conn, provider: p, host: host} do
    {:ok, _} = Ssm.Posture.check_host(host.id)
    calls = length(MockClient.calls().exec)

    {:ok, lv, _} = live(login_as(conn, p, "viewer"), ~p"/diff?host_id=#{host.id}&tab=security")
    assert has_element?(lv, "#posture-deploy-ssh[data-level=critical]")
    refute has_element?(lv, "#login-posture-check")

    render_hook(lv, "posture-check", %{})
    assert length(MockClient.calls().exec) == calls
  end

  test "hosts list: badge and filters; dashboard counts",
       %{conn: conn, provider: p, host: host, other: other} do
    {:ok, _} = Ssm.Posture.check_host(host.id)
    conn = login_as(conn, p, "admin")

    {:ok, lv, _} = live(conn, ~p"/hosts")

    assert has_element?(
             lv,
             ~s(#posture-badge-#{host.id}[href="/diff?host_id=#{host.id}&tab=security"]),
             "password login"
           )

    refute has_element?(lv, "#posture-badge-#{other.id}")
    assert has_element?(lv, "#filter-sudo_all", "(1)")

    {:ok, lv, _} = live(conn, ~p"/hosts?filter=password_login")
    assert has_element?(lv, "#hosts-#{host.id}")
    refute has_element?(lv, "#hosts-#{other.id}")

    {:ok, lv, _} = live(conn, ~p"/dashboard")
    assert has_element?(lv, "#login-security-sudo_all", "1")
    assert has_element?(lv, "#login-security-su_root", "0")
  end

  test "hosts list: an operator checks every enabled listed host; disabled ones are skipped",
       %{conn: conn, provider: p, host: host, other: other} do
    off = host_fixture(%{name: "web3", disabled: true})
    {:ok, lv, _} = live(login_as(conn, p, "operator"), ~p"/hosts")
    assert has_element?(lv, "#posture-check-all", "(2)")

    lv |> element("#posture-check-all") |> render_click()
    render_async(lv)

    assert has_element?(lv, "#posture-badge-#{host.id}", "password login")
    # web2 answers no report: its read fails and is counted as such
    assert render(lv) =~ "Read login security of 2 hosts: 1 read, 1 failed."
    assert Ssm.Posture.stored()[other.id].error
    refute Map.has_key?(Ssm.Posture.stored(), off.id)
    refute Enum.any?(MockClient.calls().exec, &(elem(&1, 0) == off.id))
  end

  test "hosts list: a viewer cannot check all hosts", %{conn: conn, provider: p} do
    {:ok, lv, _} = live(login_as(conn, p, "viewer"), ~p"/hosts")
    render_hook(lv, "posture_check_all", %{})
    assert MockClient.calls().exec == []
  end

  test "Tools separates filtered and all enabled hosts", %{conn: conn, provider: p} do
    host_fixture(%{name: "web3", disabled: true})
    {:ok, lv, _} = live(login_as(conn, p, "operator"), ~p"/hosts?q=web2")
    assert has_element?(lv, "#posture-check-all[phx-value-scope=listed]", "(1)")
    assert has_element?(lv, "#posture-check-enabled[phx-value-scope=all]", "(2)")
    lv |> element("#posture-check-enabled") |> render_click()
    render_async(lv)
    assert render(lv) =~ "Read login security of 2 hosts"
  end

  test "sync page: an operator checks the login security of every enabled host",
       %{conn: conn, provider: p, host: host, other: other} do
    off = host_fixture(%{name: "web3", disabled: true})
    {:ok, lv, _} = live(login_as(conn, p, "operator"), ~p"/diff")
    assert has_element?(lv, "#posture-check-all", "(2)")

    lv |> element("#posture-check-all") |> render_click()
    render_async(lv)

    assert render(lv) =~ "Read login security of 2 hosts: 1 read, 1 failed."
    assert Ssm.Posture.stored()[host.id].report
    assert Ssm.Posture.stored()[other.id].error
    refute Enum.any?(MockClient.calls().exec, &(elem(&1, 0) == off.id))
  end

  test "sync page: a viewer cannot check all hosts", %{conn: conn, provider: p} do
    {:ok, lv, _} = live(login_as(conn, p, "viewer"), ~p"/diff")
    render_hook(lv, "posture_check_all", %{})
    refute Enum.any?(MockClient.calls().exec, &(elem(&1, 1) =~ "get_login_posture"))
  end

  test "an operator acknowledges a finding with a comment and withdraws it",
       %{conn: conn, provider: p, host: host} do
    {:ok, _} = Ssm.Posture.check_host(host.id)
    {:ok, lv, _} = live(login_as(conn, p, "operator"), ~p"/diff?host_id=#{host.id}&tab=security")

    lv |> element("#posture-deploy-sudo-ack-open") |> render_click()
    lv |> form("#posture-ack-form", ack: %{comment: ""}) |> render_submit()
    assert has_element?(lv, "#posture-ack-modal")

    lv |> form("#posture-ack-form", ack: %{comment: "CI runner"}) |> render_submit()
    refute has_element?(lv, "#posture-ack-modal")
    assert has_element?(lv, "#posture-deploy-sudo[data-acked=true]")
    assert has_element?(lv, "#posture-deploy-sudo-ack", "CI runner")
    assert has_element?(lv, "#login-posture-acked", "1 acknowledged")

    lv |> element("#posture-deploy-sudo-unack") |> render_click()
    assert has_element?(lv, "#posture-deploy-sudo[data-acked=false]")
  end

  test "an operator acknowledges every open finding of a host at once",
       %{conn: conn, provider: p, host: host} do
    {:ok, _} = Ssm.Posture.check_host(host.id)
    {:ok, lv, _} = live(login_as(conn, p, "operator"), ~p"/diff?host_id=#{host.id}&tab=security")

    lv |> element("#login-posture-ack-all") |> render_click()
    assert has_element?(lv, "#posture-ack-modal", "Acknowledge all findings")
    lv |> form("#posture-ack-form", ack: %{comment: "lab host"}) |> render_submit()

    refute has_element?(lv, "#posture-ack-modal")
    refute has_element?(lv, "#login-posture-ack-all")
    refute has_element?(lv, "#login-posture [data-acked=false][data-level=critical]")
    assert has_element?(lv, "#posture-deploy-sudo-ack", "lab host")
    assert has_element?(lv, "#posture-deploy-ssh-ack", "lab host")
  end

  test "a viewer cannot acknowledge", %{conn: conn, provider: p, host: host} do
    {:ok, _} = Ssm.Posture.check_host(host.id)
    {:ok, lv, _} = live(login_as(conn, p, "viewer"), ~p"/diff?host_id=#{host.id}&tab=security")
    refute has_element?(lv, "#posture-deploy-sudo-ack-open")

    render_hook(lv, "posture-ack-open", %{"login" => "deploy", "check" => "sudo"})
    render_hook(lv, "posture-ack-save", %{"ack" => %{"comment" => "x"}})
    refute has_element?(lv, "#login-posture-ack-all")
    render_hook(lv, "posture-ack-all-open", %{})
    render_hook(lv, "posture-ack-save", %{"ack" => %{"comment" => "x"}})
    assert Ssm.Posture.acks(host.id) == %{}
  end
end
