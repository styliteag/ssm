defmodule SsmWeb.DashboardLiveTest do
  use SsmWeb.ConnCase, async: false

  import Phoenix.LiveViewTest
  import Ssm.Fixtures

  setup [:setup_htpasswd, :log_in]

  test "shows entity counts", %{conn: conn} do
    user = user_fixture()
    host = host_fixture()
    _ = key_fixture(user)
    _ = authorization_fixture(user, host)

    {:ok, view, html} = live(conn, ~p"/dashboard")

    assert html =~ "Dashboard"
    assert has_element?(view, "#stat-hosts .stat-value", "1")
    assert has_element?(view, "#stat-users .stat-value", "1")
    assert has_element?(view, "#stat-keys .stat-value", "1")
    assert has_element?(view, "#stat-authorizations .stat-value", "1")
  end

  test "shows recent activity entries", %{conn: conn} do
    {:ok, _} =
      Ssm.Activity.log(%{
        activity_type: "host",
        action: "created",
        target: "web1",
        actor_username: "admin",
        details: %{name: "web1"}
      })

    {:ok, view, _html} = live(conn, ~p"/dashboard")

    assert has_element?(view, "#recent-activity", "created")
    assert has_element?(view, "#recent-activity", "web1")
  end

  describe "needs attention" do
    defp store(host, state, attrs) do
      at = DateTime.truncate(DateTime.utc_now(), :second)

      Ssm.Repo.insert!(%Ssm.Diffs.HostCheck{
        host_id: host.id,
        state: state,
        logins: 1,
        drift: Keyword.get(attrs, :drift, []),
        error_code: attrs[:error_code],
        error: attrs[:error],
        checked_at: at,
        changed_at: at
      })
    end

    test "lists what to act on, each with a link", %{conn: conn} do
      Ssm.Diffs.StatusCache.reset()
      drifted = host_fixture(%{name: "drifted"})
      store(drifted, "drift", drift: [%{"login" => "deploy", "missing" => ["fp"], "extra" => []}])
      denied = host_fixture(%{name: "denied"})
      store(denied, "error", error_code: "auth_failed", error: "denied")
      down = host_fixture(%{name: "down"})
      store(down, "error", error_code: "unreachable", error: "timeout")
      pending = host_fixture(%{name: "pending"})
      :ok = Ssm.Diffs.Revocations.mark(pending.id, "test")

      {:ok, view, _html} = live(conn, ~p"/dashboard")

      assert has_element?(view, ~s(#attention-drift a[href="/hosts?result=needs_sync"]), "1")
      assert has_element?(view, ~s(#attention-auth a[href="/hosts?result=auth"]), "1")
      assert has_element?(view, ~s(#attention-unreachable a[href="/hosts?filter=down"]))
      assert has_element?(view, ~s(#attention-pending a[href="/hosts?filter=pending"]), "1")
      {:ok, offline, _} = live(conn, ~p"/hosts?filter=down")
      assert has_element?(offline, "#hosts-#{down.id}")
      refute has_element?(offline, "#hosts-#{denied.id}")
      # fixtures carry no host key fingerprint: all four are unpinned
      assert has_element?(view, ~s(#attention-unpinned a[href="/hosts?filter=unpinned"]), "4")
    end

    test "keeps setup visible until access is configured and reserves the all-clear for checked hosts",
         %{
           conn: conn
         } do
      Ssm.Diffs.StatusCache.reset()
      {:ok, empty, _} = live(conn, ~p"/dashboard")
      assert has_element?(empty, "#setup-next[href='/hosts?new=1']", "Add a host")
      assert has_element?(empty, "#setup-steps a[aria-current=step]", "Add a host")
      refute has_element?(empty, "#attention-none")

      host =
        host_fixture(%{
          key_fingerprint: "ssh-ed25519 SHA256:fL66gvwaZdYDdKSZ3NwHakAvwnspoc1Lj5IAqcb4+4Q"
        })

      {:ok, pending, _} = live(conn, ~p"/dashboard")
      assert has_element?(pending, "#setup-next[href='/users']", "Create an SSH user")
      assert has_element?(pending, "#attention-unchecked")
      refute has_element?(pending, "#attention-none")
      store(host, "synced", [])
      {:ok, checked, _} = live(conn, ~p"/dashboard")
      assert has_element?(checked, "#attention-none")
      assert has_element?(checked, "progress[value='1'][max='1']")

      user = user_fixture()
      {:ok, needs_key, _} = live(conn, ~p"/dashboard")
      assert has_element?(needs_key, "#setup-next[href='/keys']")
      key_fixture(user)
      {:ok, needs_access, _} = live(conn, ~p"/dashboard")
      assert has_element?(needs_access, "#setup-next[href='/access']")
      authorization_fixture(user, host)
      {:ok, complete, _} = live(conn, ~p"/dashboard")
      refute has_element?(complete, "#setup-steps")
    end
  end

  test "redirects anonymous visitors" do
    conn = Phoenix.ConnTest.build_conn()
    assert {:error, {:redirect, %{to: "/sign-in"}}} = live(conn, ~p"/dashboard")
  end

  test "recent activity hides system actors unless ?system=1", %{conn: conn} do
    for actor <- ["admin", "mctl:mission-control"] do
      Ssm.Activity.log(%{
        activity_type: "host",
        action: "create",
        target: "t-#{actor}",
        actor_username: actor
      })
    end

    {:ok, view, _} = live(conn, ~p"/dashboard")
    assert has_element?(view, "#recent-activity", "t-admin")
    refute has_element?(view, "#recent-activity", "mctl:mission-control")

    {:ok, view, _} = live(conn, ~p"/dashboard?system=1")
    assert has_element?(view, "#recent-activity", "mctl:mission-control")
  end
end
