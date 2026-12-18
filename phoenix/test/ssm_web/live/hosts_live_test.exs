defmodule SsmWeb.HostsLiveTest do
  use SsmWeb.ConnCase, async: false

  import Phoenix.LiveViewTest
  import Ssm.Fixtures

  alias Ssm.Hosts
  alias Ssm.Ssh.MockClient

  setup [:setup_htpasswd, :log_in]

  setup do
    Ssm.Diffs.StatusCache.reset()
    :ok
  end

  test "redirects anonymous visitors" do
    conn = Phoenix.ConnTest.build_conn()
    assert {:error, {:redirect, %{to: "/sign-in"}}} = live(conn, ~p"/hosts")
  end

  test "the setup link opens the form directly and Cancel clears it", %{conn: conn} do
    {:ok, view, _} = live(conn, ~p"/hosts?new=1")
    assert has_element?(view, "#host-form")
    view |> element("#host-form button[phx-click=cancel]") |> render_click()
    assert_patch(view, ~p"/hosts")
    refute has_element?(view, "#host-form")
    assert Hosts.list_hosts() == []
  end

  test "bulk action scope explains the hidden hosts", %{conn: conn} do
    visible = host_fixture(%{name: "visible"})
    hidden = host_fixture(%{name: "hidden"})
    Ssm.Diffs.StatusCache.put(visible.id, :synced)
    Ssm.Diffs.StatusCache.put(hidden.id, {:needs_sync, 1, 0})
    {:ok, view, _} = live(conn, ~p"/hosts?q=visible")
    assert has_element?(view, "#sync-all-scope", "2 enabled hosts")
    assert has_element?(view, "#sync-all-scope", "1 host outside")
    assert has_element?(view, "#sync-all[data-confirm-type='sync 1']")
  end

  test "the Needs sync tab lists the hosts Sync all would write", %{conn: conn} do
    drifted = host_fixture(%{name: "drifted"})
    clean = host_fixture(%{name: "clean"})
    Ssm.Diffs.StatusCache.put(drifted.id, {:needs_sync, 0, 12})
    Ssm.Diffs.StatusCache.put(clean.id, :synced)

    {:ok, view, _} = live(conn, ~p"/hosts")
    assert has_element?(view, "#filter-needs_sync", "Needs sync (1)")

    view |> element("#filter-needs_sync") |> render_click()

    assert has_element?(view, "#hosts-#{drifted.id}")
    refute has_element?(view, "#hosts-#{clean.id}")
  end

  test "one Hosts page includes comparison and sync on both list URLs", %{conn: conn} do
    host = host_fixture(%{name: "drifted"})
    other = host_fixture(%{name: "clean"})
    Ssm.Diffs.StatusCache.put(host.id, {:needs_sync, 1, 2})
    Ssm.Diffs.StatusCache.put(other.id, :synced)

    for path <- [~p"/hosts?result=needs_sync", ~p"/diff?filter=needs_sync"] do
      {:ok, view, _} = live(conn, path)
      assert has_element?(view, "#sidebar-nav a[aria-current=page][href='/hosts']")
      refute has_element?(view, "#sidebar-nav a[href='/diff']")
      assert has_element?(view, "#hosts-#{host.id} #diff-row-#{host.id}", "needs sync")
      refute has_element?(view, "#hosts-#{other.id}")
      assert has_element?(view, "#test-host-#{host.id}")
      assert has_element?(view, "#recheck-row-#{host.id}")
      assert has_element?(view, "#sync-row-#{host.id}[data-confirm]")
      assert has_element?(view, "#sync-all[data-confirm-type='sync 1']")
    end
  end

  test "a long host list shows 100 rows and a Show more button", %{conn: conn} do
    for n <- 1..120, do: host_fixture(%{name: "bulk#{String.pad_leading("#{n}", 3, "0")}"})

    {:ok, view, _html} = live(conn, ~p"/hosts")
    assert has_element?(view, "#hosts-position", "100 of 120")
    assert has_element?(view, "#hosts", "bulk001")
    refute has_element?(view, "#hosts", "bulk120")

    view |> element("#hosts-more") |> render_click()
    assert has_element?(view, "#hosts-position", "120 of 120")
    assert has_element?(view, "#hosts", "bulk120")
  end

  test "the column sort lives in the URL and survives a reload", %{conn: conn} do
    host_fixture(%{name: "b-host"})
    host_fixture(%{name: "a-host"})

    {:ok, view, _html} = live(conn, ~p"/hosts")
    view |> element(~s([phx-click="sort"][phx-value-key="name"])) |> render_click()
    assert_patch(view, ~p"/hosts?#{[sort: "name:asc"]}")

    {:ok, view, _html} = live(conn, ~p"/hosts?sort=name:desc")
    html = render(view)
    assert :binary.match(html, "b-host") < :binary.match(html, "a-host")

    # an unknown sort key or direction is ignored
    {:ok, view, _html} = live(conn, ~p"/hosts?sort=bogus:up")
    assert render(view) =~ "a-host"
  end

  test "lists hosts with status badge and jump host name", %{conn: conn} do
    bastion = host_fixture(%{name: "bastion"})
    host = host_fixture(%{name: "web1", jump_via: bastion.id})
    {:ok, _} = Hosts.update_host(host, %{disabled: true})

    {:ok, view, _html} = live(conn, ~p"/hosts")

    # Default filter hides disabled hosts; "All" shows both.
    refute has_element?(view, "#hosts-#{host.id}")
    view |> element("#filter-all") |> render_click()

    assert has_element?(view, "#hosts-#{host.id}", "web1")
    assert has_element?(view, "#hosts-#{host.id}", "bastion")
    assert has_element?(view, "#hosts-#{host.id} .badge", "disabled")
    assert has_element?(view, "#hosts-#{bastion.id} .badge", "not checked")
  end

  test "a non-root login is marked limited with a hint, in list and cards", %{conn: conn} do
    root = host_fixture(%{name: "r1", username: "root"})
    deploy = host_fixture(%{name: "d1", username: "deploy"})

    {:ok, view, _html} = live(conn, ~p"/hosts")

    assert has_element?(view, "#hosts-#{deploy.id} [data-limited]", "limited")
    refute has_element?(view, "#hosts-#{root.id} [data-limited]")

    assert view |> element("#hosts-#{deploy.id} [data-limited]") |> render() =~
             "only read and manage"

    view |> element("#hosts-view-cards") |> render_click()
    assert has_element?(view, "#host-card-#{deploy.id} [data-limited]")
    refute has_element?(view, "#host-card-#{root.id} [data-limited]")
  end

  test "status badge feeds from the diff status cache; filters narrow rows", %{conn: conn} do
    up = host_fixture(%{name: "up"})
    drifted = host_fixture(%{name: "drifted"})
    down = host_fixture(%{name: "down"})
    fresh = host_fixture(%{name: "fresh"})

    Ssm.Diffs.StatusCache.put(up.id, :synced)
    Ssm.Diffs.StatusCache.put(drifted.id, {:needs_sync, 1, 0})
    Ssm.Diffs.StatusCache.put(down.id, {:error, "boom"})

    {:ok, view, _html} = live(conn, ~p"/hosts")

    # one status per row: the key check names a reached host's state
    assert has_element?(view, "#hosts-#{up.id} .badge", "in sync")
    assert has_element?(view, "#hosts-#{drifted.id} .badge", "needs sync")
    refute has_element?(view, "#conn-#{up.id}")
    assert has_element?(view, "#hosts-#{down.id} .badge", "unreachable")
    assert has_element?(view, "#hosts-#{fresh.id} .badge", "not checked")

    assert has_element?(view, "#filter-online", "Online (2)")
    assert has_element?(view, "#filter-offline", "Connection errors (1)")

    view |> element("#filter-offline") |> render_click()
    assert has_element?(view, "#hosts-#{down.id}")
    refute has_element?(view, "#hosts-#{up.id}")
  end

  test "filter counts describe the rows they list, search included", %{conn: conn} do
    up = host_fixture(%{name: "alpha-web"})
    down = host_fixture(%{name: "beta-db"})
    Ssm.Diffs.StatusCache.put(up.id, :synced)
    Ssm.Diffs.StatusCache.put(down.id, {:error, "boom"})

    {:ok, view, _html} = live(conn, ~p"/hosts?q=alpha")

    assert has_element?(view, "#filter-active", "Active (1)")
    assert has_element?(view, "#filter-offline", "Connection errors (0)")
    assert has_element?(view, "#diff-filter option[value=synced]", "In sync (1)")
    assert has_element?(view, "#hosts-count", "1 of 2 hosts")

    {:ok, view, _html} = live(conn, ~p"/hosts?filter=offline")
    assert has_element?(view, "#diff-filter option[value=all]", "All key results (1)")
    assert has_element?(view, "#diff-filter option[value=synced]", "In sync (0)")
  end

  test "columns sort on click", %{conn: conn} do
    host_fixture(%{name: "zebra"})
    host_fixture(%{name: "alpha"})

    {:ok, view, _html} = live(conn, ~p"/hosts")

    assert render(view) =~ ~r/zebra.*alpha/s
    view |> element("th button", "Name") |> render_click()
    assert render(view) =~ ~r/alpha.*zebra/s
    view |> element("th button", "Name") |> render_click()
    assert render(view) =~ ~r/zebra.*alpha/s
  end

  test "cards view renders host cards with status and actions", %{conn: conn} do
    host = host_fixture(%{name: "web1"})
    Ssm.Diffs.StatusCache.put(host.id, :synced)

    {:ok, view, _html} = live(conn, ~p"/hosts")

    view |> element("#hosts-view-cards") |> render_click()

    assert has_element?(view, "#host-card-#{host.id}", "web1")
    assert has_element?(view, "#host-card-#{host.id} .badge", "online")
    assert has_element?(view, "#host-card-#{host.id} #test-host-#{host.id}")
    refute has_element?(view, "#hosts-#{host.id}")
  end

  test "rows cross-link to authorizations and the diff viewer", %{conn: conn} do
    host = host_fixture(%{name: "web1"})
    user = user_fixture()
    authorization_fixture(user, host, %{login: "root"})
    authorization_fixture(user, host, %{login: "deploy"})

    {:ok, view, _html} = live(conn, ~p"/hosts")

    assert has_element?(
             view,
             "#hosts-#{host.id} a[href='/access?host_id=#{host.id}']",
             "2"
           )

    assert has_element?(view, "#diff-link-#{host.id}[href='/diff?host_id=#{host.id}']")
  end

  test "creates a host through the modal and opens its page", %{conn: conn} do
    start_supervised!(Ssm.Ssh.MockClient)
    {:ok, view, _html} = live(conn, ~p"/hosts")

    view |> element("#new-host") |> render_click()
    assert has_element?(view, "#host-form")

    {:ok, page, _html} =
      view
      |> form("#host-form",
        host: %{name: "edge", address: "10.1.1.1", port: 22, username: "root"}
      )
      |> render_submit()
      |> follow_redirect(conn)

    # the new host's page: it shows what is left to connect it
    assert [%{name: "edge"}] = Hosts.list_hosts()
    render_async(page)
    assert has_element?(page, "#host-setup-title", "edge")
    assert has_element?(page, "#host-setup-pin[data-state=todo]")

    assert [entry] = Ssm.Activity.list()
    assert entry.activity_type == "host"
    assert entry.action == "create"
    assert entry.target == "edge"
    assert entry.actor_username == "admin"
  end

  test "shows validation errors without saving", %{conn: conn} do
    {:ok, view, _html} = live(conn, ~p"/hosts")

    view |> element("#new-host") |> render_click()

    html =
      view
      |> form("#host-form", host: %{name: "", address: "10.1.1.1", port: 22, username: "root"})
      |> render_submit()

    assert html =~ "can&#39;t be blank"

    assert has_element?(
             view,
             "#host_name[aria-invalid=true][aria-describedby='host_name-errors']"
           )

    assert has_element?(view, "#host_name-errors [role=alert]")
    assert Hosts.list_hosts() == []
  end

  # editing, disabling and deleting a host happen on its page (DiffLiveTest "host menu")
  test "the list offers no host changes, only opening and testing", %{conn: conn} do
    host = host_fixture(%{name: "web1"})
    {:ok, view, _html} = live(conn, ~p"/hosts")

    for id <- ~w(edit-host toggle-host delete-host managed-logins),
        do: refute(has_element?(view, "##{id}-#{host.id}"))

    assert has_element?(view, "#diff-link-#{host.id}")
  end

  describe "test_connection" do
    setup do
      start_supervised!(MockClient)
      :ok
    end

    test "reports success and flips the badge to online", %{conn: conn} do
      host = host_fixture(%{name: "web1"})

      {:ok, view, _html} = live(conn, ~p"/hosts")

      assert has_element?(view, "#hosts-#{host.id} .badge", "not checked")

      view |> element("#test-host-#{host.id}") |> render_click()
      render_async(view)

      assert render(view) =~ "Connection to web1 succeeded"
      assert MockClient.calls().connect == [host.id]
      assert has_element?(view, "#hosts-#{host.id} .badge", "online")
    end

    test "reports failure", %{conn: conn} do
      host = host_fixture(%{name: "web1"})
      MockClient.fail_connect(host.id)

      {:ok, view, _html} = live(conn, ~p"/hosts")

      view |> element("#test-host-#{host.id}") |> render_click()
      render_async(view)

      assert render(view) =~ "Connection to web1 failed"
    end

    test "refuses disabled hosts without touching SSH", %{conn: conn} do
      host = host_fixture(%{name: "web1"})
      {:ok, host} = Hosts.update_host(host, %{disabled: true})

      {:ok, view, _html} = live(conn, ~p"/hosts")

      view |> element("#filter-disabled") |> render_click()
      assert has_element?(view, "#test-host-#{host.id}[disabled]")
      assert render_click(view, "test_connection", %{"id" => to_string(host.id)}) =~ "is disabled"
      assert MockClient.calls().connect == []
    end
  end

  describe "refresh all" do
    setup do
      start_supervised!(MockClient)
      :ok
    end

    test "asks before it connects and names the number of hosts", %{conn: conn} do
      host_fixture(%{name: "web1"})
      host_fixture(%{name: "web2"})

      {:ok, view, _html} = live(conn, ~p"/hosts")

      button = element(view, "#refresh-all")
      assert render(button) =~ "Test connections (2)"
      assert render(button) =~ ~s(data-confirm="Refresh 2 hosts?)
      assert MockClient.calls().connect == []
    end

    test "tests every listed enabled host once and streams the results", %{conn: conn} do
      ok = host_fixture(%{name: "web1"})
      bad = host_fixture(%{name: "web2"})
      off = host_fixture(%{name: "web3"})
      {:ok, _} = Hosts.update_host(off, %{disabled: true})
      MockClient.fail_connect(bad.id)

      {:ok, view, _html} = live(conn, ~p"/hosts")
      # "All" lists the disabled host too: it is skipped all the same
      view |> element("#filter-all") |> render_click()
      assert render(element(view, "#refresh-all")) =~ "Test connections (2)"

      view |> element("#refresh-all") |> render_click()
      render_async(view)

      assert Enum.sort(MockClient.calls().connect) == Enum.sort([ok.id, bad.id])
      assert has_element?(view, "#hosts-#{ok.id} .badge", "online")
      assert has_element?(view, "#hosts-#{bad.id} .badge", "unreachable")
      assert has_element?(view, "#hosts-#{off.id} .badge", "disabled")
      assert has_element?(view, "#checked-#{ok.id}", "checked just now")
      assert render(view) =~ "Tested 2 hosts: 1 online, 1 unreachable"
    end

    test "only the hosts the filter lists", %{conn: conn} do
      up = host_fixture(%{name: "up"})
      other = host_fixture(%{name: "other"})
      Ssm.Diffs.StatusCache.put(up.id, :synced)

      {:ok, view, _html} = live(conn, ~p"/hosts")
      view |> element("#filter-online") |> render_click()
      view |> element("#refresh-all") |> render_click()
      render_async(view)

      assert MockClient.calls().connect == [up.id]
      refute other.id in MockClient.calls().connect
    end
  end

  describe "pin host keys now" do
    setup do
      start_supervised!(MockClient)
      :ok
    end

    @ed "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIDe2nndD7+tlXY2983h/zouDiBPDl6Ni4YtTK7Y5TyuQ"

    test "pins unpinned hosts and reports failures", %{conn: conn} do
      ok = host_fixture(%{name: "web1"})
      bad = host_fixture(%{name: "web2"})
      MockClient.set_host_keys(ok.id, [@ed])
      MockClient.fail_connect(bad.id)

      {:ok, view, _html} = live(conn, ~p"/hosts")

      view |> element("#pin-host-keys") |> render_click()
      render_async(view)

      html = render(view)
      assert html =~ "Pinned 1 host key"
      assert html =~ "web2"
      assert Hosts.get_host(ok.id).key_fingerprint =~ "ssh-ed25519 SHA256:"
      assert Hosts.get_host(bad.id).key_fingerprint == nil
      assert has_element?(view, "#hosts-#{ok.id} [data-pinned]")
    end
  end

  test "the filter Unmanaged key files lists hosts whose last check found such a file", %{
    conn: conn
  } do
    flagged = host_fixture(%{name: "flagged"})
    clean = host_fixture(%{name: "clean"})

    diff = fn host, unmanaged ->
      %Ssm.Diffs.HostDiff{
        host_id: host.id,
        host_name: host.name,
        logins: [%Ssm.Diffs.LoginDiff{login: "Administrator", unmanaged: unmanaged}]
      }
    end

    file = %{path: "/home/Administrator/.ssh/authorized_keys2", unsafe: "symlink", lines: []}
    Ssm.Diffs.HostChecks.record(flagged.id, diff.(flagged, [file]))
    Ssm.Diffs.HostChecks.record(clean.id, diff.(clean, []))

    {:ok, view, _html} = live(conn, ~p"/hosts")
    view |> element("#filter-unmanaged") |> render_click()

    assert has_element?(view, "#diff-link-#{flagged.id}")
    refute has_element?(view, "#diff-link-#{clean.id}")
  end
end
