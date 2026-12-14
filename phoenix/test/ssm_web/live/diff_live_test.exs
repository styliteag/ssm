defmodule SsmWeb.DiffLiveTest do
  use SsmWeb.ConnCase, async: false

  import Phoenix.LiveViewTest
  import Ssm.Fixtures

  alias Ssm.Ssh.MockClient
  alias Ssm.Ssh.Result

  @version_probe "sh .ssm/script.sh version 2>/dev/null || true"

  setup [:setup_htpasswd, :log_in]

  setup do
    start_supervised!(MockClient)
    Ssm.Diffs.StatusCache.reset()
    :ok
  end

  defp stub_version(host_id) do
    payload = Jason.encode!(%{version: "x", sha256: Ssm.Ssh.ScriptRunner.script_sha256()})
    MockClient.set_exec(host_id, @version_probe, %Result{stdout: payload})
  end

  defp stub_keyfiles(host_id, entries) do
    stub_version(host_id)

    MockClient.set_exec(host_id, "sh .ssm/script.sh get_ssh_keyfiles", %Result{
      stdout: Jason.encode!(entries)
    })
  end

  defp synced_setup do
    user = user_fixture()
    host = host_fixture(%{name: "web1"})
    key_fixture(user, %{key_type: "ssh-ed25519", key_base64: "SYNCED", name: "laptop"})
    authorization_fixture(user, host, %{login: "deploy"})

    stub_keyfiles(host.id, [
      %{
        login: "deploy",
        has_pragma: true,
        readonly_condition: nil,
        keyfile: "ssh-ed25519 SYNCED laptop"
      }
    ])

    host
  end

  test "redirects anonymous visitors" do
    conn = Phoenix.ConnTest.build_conn()
    assert {:error, {:redirect, %{to: "/sign-in"}}} = live(conn, ~p"/diff")
  end

  defp store_check(host, state, attrs \\ []) do
    at = Keyword.get(attrs, :checked_at, DateTime.truncate(DateTime.utc_now(), :second))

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

  test "opening the page makes no SSH connection; Check all checks and stores", %{conn: conn} do
    synced_host = synced_setup()

    user = user_fixture()
    drifted = host_fixture(%{name: "drifted"})
    key_fixture(user, %{key_type: "ssh-ed25519", key_base64: "WANTED", name: nil})
    authorization_fixture(user, drifted, %{login: "root"})

    stub_keyfiles(drifted.id, [
      %{login: "root", has_pragma: false, readonly_condition: nil, keyfile: "ssh-rsa ROGUE x"}
    ])

    disabled = host_fixture(%{name: "off", disabled: true})

    {:ok, view, _html} = live(conn, ~p"/diff?view=cards")
    render_async(view)

    assert has_element?(view, "#diff-host-#{synced_host.id} .badge", "not checked")
    assert has_element?(view, "#diff-host-#{disabled.id} .badge", "disabled")
    assert MockClient.calls().exec == []
    assert MockClient.calls().connect == []

    # asks first, naming how many hosts get an SSH connection
    assert has_element?(view, ~s(#recheck-all[data-confirm*="2 hosts"]))

    view |> element("#recheck-all") |> render_click()
    render_async(view)

    assert has_element?(view, "#diff-host-#{synced_host.id} .badge", "in sync")
    assert has_element?(view, "#diff-host-#{drifted.id} .badge", "needs sync (+1/−1)")
    assert has_element?(view, "#diff-host-#{disabled.id} .badge", "disabled")
    assert %{state: "synced"} = Ssm.Diffs.HostChecks.stored()[synced_host.id]
    assert %{state: "drift"} = Ssm.Diffs.HostChecks.stored()[drifted.id]
  end

  test "the stored check shows with its age, without any SSH", %{conn: conn} do
    host = host_fixture(%{name: "warm"})
    drift = [%{"user" => "ann", "login" => "root", "missing" => ["k1"], "extra" => []}]
    three_hours_ago = DateTime.add(DateTime.truncate(DateTime.utc_now(), :second), -3 * 3600)
    store_check(host, "drift", drift: drift, checked_at: three_hours_ago)

    {:ok, view, _html} = live(conn, ~p"/diff?view=list")
    render_async(view)

    assert has_element?(view, "#diff-row-#{host.id} .badge", "needs sync (+1/−0)")
    assert has_element?(view, "#diff-row-#{host.id}", "checked 3 h ago")
    assert MockClient.calls().exec == []
  end

  test "with host_id only that host is shown and read, no host list", %{conn: conn} do
    host = synced_setup()
    other = host_fixture(%{name: "other"})
    store_check(other, "synced")

    {:ok, view, _html} = live(conn, ~p"/diff?host_id=#{host.id}")
    render_async(view)

    assert has_element?(view, "#diff-detail", "web1")
    assert has_element?(view, "#diff-back", "all hosts")
    refute has_element?(view, "#diff-list")
    refute has_element?(view, "#diff-hosts")
    refute has_element?(view, "#diff-row-#{other.id}")
    refute has_element?(view, "#recheck-all")

    contacted = MockClient.calls().exec |> Enum.map(&elem(&1, 0)) |> Enum.uniq()
    assert contacted == [host.id]
  end

  test "Key not accepted lists the hosts that refused ssm's key", %{conn: conn} do
    refused = host_fixture(%{name: "refused"})
    gone = host_fixture(%{name: "gone"})
    fine = host_fixture(%{name: "fine"})

    store_check(refused, "error",
      error_code: "auth_failed",
      error: "SSH authentication with ssm's key failed"
    )

    store_check(gone, "error", error_code: "timeout", error: "the SSH connection timed out")
    store_check(fine, "synced")

    {:ok, view, _html} = live(conn, ~p"/diff?view=list")

    assert has_element?(view, "#key-not-accepted", "1 host")

    view |> element("#diff-filter") |> render_change(%{filter: "auth"})
    assert has_element?(view, "#diff-row-#{refused.id}")
    refute has_element?(view, "#diff-row-#{gone.id}")
    refute has_element?(view, "#diff-row-#{fine.id}")

    view |> element("#diff-filter") |> render_change(%{filter: "unreachable"})
    assert has_element?(view, "#diff-row-#{gone.id}")
    refute has_element?(view, "#diff-row-#{refused.id}")

    assert MockClient.calls().exec == []
  end

  test "re-check all ignores the cache and sweeps again", %{conn: conn} do
    host = synced_setup()
    Ssm.Diffs.StatusCache.put(host.id, {:needs_sync, 1, 1})

    {:ok, view, _html} = live(conn, ~p"/diff?view=cards")
    render_async(view)

    assert has_element?(view, "#diff-host-#{host.id} .badge", "needs sync")

    view |> element("#recheck-all") |> render_click()
    render_async(view)

    assert has_element?(view, "#diff-host-#{host.id} .badge", "in sync")
    refute MockClient.calls().exec == []
  end

  test "selecting a host shows the per-login diff detail", %{conn: conn} do
    user = user_fixture()
    host = host_fixture(%{name: "web1"})
    key_fixture(user, %{key_type: "ssh-ed25519", key_base64: "WANTED", name: "laptop"})
    authorization_fixture(user, host, %{login: "deploy"})

    stub_keyfiles(host.id, [
      %{
        login: "deploy",
        has_pragma: true,
        readonly_condition: "system_readonly",
        keyfile: "ssh-rsa ROGUE old"
      }
    ])

    {:ok, view, _html} = live(conn, ~p"/diff?host_id=#{host.id}")
    render_async(view)

    assert has_element?(view, "#diff-detail", "deploy")
    assert has_element?(view, "#diff-detail .badge", "readonly: system_readonly")
    assert has_element?(view, "#diff-detail", "missing on host")
    assert has_element?(view, "#diff-detail", "not authorized")
    assert has_element?(view, "#diff-detail", "ssh-ed25519 WANTED laptop")
    # the explicit read of the selected host is stored as its check
    assert %{state: "drift"} = Ssm.Diffs.HostChecks.stored()[host.id]
  end

  describe "login order in the detail" do
    defp shown_logins(conn, logins) do
      user = user_fixture()
      host = host_fixture()
      for login <- logins, do: authorization_fixture(user, host, %{login: login})

      stub_keyfiles(
        host.id,
        Enum.map(logins, &%{login: &1, has_pragma: true, readonly_condition: nil, keyfile: ""})
      )

      {:ok, view, _html} = live(conn, ~p"/diff?host_id=#{host.id}")

      view
      |> render_async()
      |> LazyHTML.from_fragment()
      |> LazyHTML.query("#diff-detail [data-login]")
      |> LazyHTML.attribute("data-login")
    end

    test "root comes first, then admin, then the rest by name", %{conn: conn} do
      assert shown_logins(conn, ~w(alpha zeta admin root)) == ~w(root admin alpha zeta)
    end

    test "without root, admin comes first", %{conn: conn} do
      assert shown_logins(conn, ~w(zeta alpha admin)) == ~w(admin alpha zeta)
    end
  end

  test "a login's lines are grouped by SSH user, lines without one come last",
       %{conn: conn} do
    host = host_fixture()
    [b1, b2, a1, unknown] = for n <- 1..4, do: valid_material(<<n>>)

    for {name, keys} <- [{"bob", [b1, b2]}, {"Alice", [a1]}] do
      user = user_fixture(%{username: name})
      for k <- keys, do: key_fixture(user, %{key_type: "ssh-ed25519", key_base64: k, name: "k"})
      authorization_fixture(user, host, %{login: "root"})
    end

    keyfile = Enum.map_join([b1, unknown, a1, b2], "\n", &"ssh-ed25519 #{&1} c")

    stub_keyfiles(host.id, [
      %{login: "root", has_pragma: true, readonly_condition: nil, keyfile: keyfile}
    ])

    {:ok, view, _html} = live(conn, ~p"/diff?host_id=#{host.id}")
    doc = view |> render_async() |> LazyHTML.from_fragment()

    groups =
      doc |> LazyHTML.query("#diff-detail [data-owner]") |> LazyHTML.attribute("data-owner")

    assert groups == ["Alice", "bob", ""]

    lines = doc |> LazyHTML.query(~s([data-owner="bob"] code)) |> LazyHTML.attribute("title")
    assert lines == ["ssh-ed25519 #{b1} c", "ssh-ed25519 #{b2} c"]
    assert has_element?(view, ~s([data-owner="bob"]), "2 keys")
  end

  test "Sync is highlighted only when the host drifts", %{conn: conn} do
    host = synced_setup()
    {:ok, view, _html} = live(conn, ~p"/diff?host_id=#{host.id}")
    render_async(view)

    assert has_element?(view, "#sync-host")
    refute has_element?(view, "#sync-host.btn-primary")

    user = user_fixture()
    key_fixture(user, %{key_type: "ssh-ed25519", key_base64: "NEW", name: "new"})
    authorization_fixture(user, host, %{login: "ops"})

    view |> element("#refresh-diff") |> render_click()
    render_async(view)

    assert has_element?(view, "#sync-host.btn-primary")
  end

  test "sync pushes the expected keys and logs the action", %{conn: conn} do
    host = synced_setup()
    MockClient.set_default_exec(%Result{exit_code: 0})

    {:ok, view, _html} = live(conn, ~p"/diff?host_id=#{host.id}")
    render_async(view)

    view |> element("#sync-host") |> render_click()
    render_async(view)

    assert render(view) =~ "Synced web1: 1 logins, 1 keys written."

    write =
      Enum.find(MockClient.calls().exec_inputs, fn {_id, cmd, _input} ->
        String.contains?(cmd, "set_authorized_keyfile deploy")
      end)

    assert {_, _, "ssh-ed25519 SYNCED laptop\n"} = write

    assert Enum.any?(Ssm.Activity.list(), fn entry ->
             entry.action == "sync" and entry.target == "web1"
           end)
  end

  test "a readonly refusal surfaces as an error flash", %{conn: conn} do
    host = synced_setup()

    MockClient.set_exec(host.id, "sh .ssm/script.sh set_authorized_keyfile deploy root", %Result{
      stderr: "readonly: system_readonly set",
      exit_code: 1
    })

    {:ok, view, _html} = live(conn, ~p"/diff?host_id=#{host.id}")
    render_async(view)

    view |> element("#sync-host") |> render_click()
    render_async(view)

    assert render(view) =~ "Sync of web1 failed"
    assert render(view) =~ "readonly"
  end

  defp audit(action) do
    entry = Enum.find(Ssm.Activity.list(), &(&1.action == action))
    entry && {entry.actor_username, entry.target, Ssm.Activity.details(entry)}
  end

  test "a failed sync is audit-logged with the reason", %{conn: conn} do
    host = synced_setup()

    MockClient.set_exec(host.id, "sh .ssm/script.sh set_authorized_keyfile deploy root", %Result{
      stderr: "readonly: system_readonly set",
      exit_code: 1
    })

    {:ok, view, _html} = live(conn, ~p"/diff?host_id=#{host.id}")
    render_async(view)
    view |> element("#sync-host") |> render_click()
    render_async(view)

    assert {"admin", "web1", details} = audit("sync_failed")
    assert details["written"] == ""
    assert details["error"] =~ "readonly"
  end

  test "a partial sync (user_readonly) is audit-logged with written and skipped logins",
       %{conn: conn} do
    host = synced_setup()
    other = user_fixture()
    key_fixture(other, %{key_type: "ssh-ed25519", key_base64: "LOCKEDKEY", name: "x"})
    authorization_fixture(other, host, %{login: "locked"})

    stub_keyfiles(host.id, [
      %{login: "deploy", has_pragma: true, keyfile: "ssh-ed25519 SYNCED laptop"},
      %{
        login: "locked",
        has_pragma: true,
        readonly_condition: "keep out",
        readonly_scope: "user",
        keyfile: ""
      }
    ])

    MockClient.set_default_exec(%Result{exit_code: 0})

    {:ok, view, _html} = live(conn, ~p"/diff?host_id=#{host.id}")
    render_async(view)
    view |> element("#sync-host") |> render_click()
    render_async(view)

    # partly done: a warning (yellow), not an error
    assert has_element?(view, "#flash-warning", "Sync of web1 partly done")
    refute has_element?(view, "#flash-error")
    assert {"admin", "web1", details} = audit("sync_partial")
    assert details["written"] == "deploy"
    assert details["skipped"] =~ ~s("locked")
    assert details["skipped"] =~ "keep out"
  end

  test "an ignored user_readonly (not owned by root) is shown on the login", %{conn: conn} do
    host = host_fixture(%{name: "ign"})

    stub_keyfiles(host.id, [
      %{login: "deploy", readonly_ignored: "user_readonly not owned by root", keyfile: ""}
    ])

    {:ok, view, _html} = live(conn, ~p"/diff?host_id=#{host.id}")
    render_async(view)

    assert has_element?(view, "#diff-detail .badge", "ignored: user_readonly not owned by root")
  end

  test "an unreadable host shows the read error, not an empty host", %{conn: conn} do
    host =
      host_fixture(%{
        name: "broken",
        key_fingerprint: "ssh-ed25519 SHA256:fL66gvwaZdYDdKSZ3NwHakAvwnspoc1Lj5IAqcb4+4Q"
      })

    stub_version(host.id)

    MockClient.set_exec(host.id, "sh .ssm/script.sh get_ssh_keyfiles", %Result{
      stdout: "not json"
    })

    {:ok, view, _html} = live(conn, ~p"/diff?host_id=#{host.id}")
    render_async(view)

    assert has_element?(view, "#diff-detail-read-error", "non-JSON")
    assert has_element?(view, "#diff-detail-read-error button[phx-click=refresh]", "Retry read")
  end

  test "disabled hosts show the disabled notice and sync stays unreachable", %{conn: conn} do
    host = host_fixture(%{name: "off", disabled: true})

    {:ok, view, _html} = live(conn, ~p"/diff?host_id=#{host.id}")
    render_async(view)

    assert has_element?(view, "#diff-detail", "Host is disabled")
    assert has_element?(view, "#sync-host[disabled]")
    assert MockClient.calls().exec == []
  end

  # KeyParser-valid material: base64 blob opening with the declared type.
  defp valid_material(payload) do
    Base.encode64(<<11::32, "ssh-ed25519", payload::binary>>)
  end

  test "an extra key of a known user gets an Allow button that grants the login", %{conn: conn} do
    authorized = user_fixture(%{username: "expected"})
    roamer = user_fixture(%{username: "roamer"})
    host = host_fixture(%{name: "web1"})

    key_fixture(authorized, %{key_type: "ssh-ed25519", key_base64: "SYNCED", name: "laptop"})
    authorization_fixture(authorized, host, %{login: "deploy"})

    roam_material = valid_material(<<1>>)
    key_fixture(roamer, %{key_type: "ssh-ed25519", key_base64: roam_material, name: "roam"})

    stub_keyfiles(host.id, [
      %{
        login: "deploy",
        has_pragma: true,
        readonly_condition: nil,
        keyfile: "ssh-ed25519 SYNCED laptop\nssh-ed25519 #{roam_material} roam"
      }
    ])

    {:ok, view, _html} = live(conn, ~p"/diff?host_id=#{host.id}")
    render_async(view)

    assert has_element?(view, "[id^='allow-key-deploy-']", "Allow (roamer)")

    view |> element("[id^='allow-key-deploy-']") |> render_click()
    render_async(view)

    assert Ssm.Authorizations.exists?(roamer.id, host.id, "deploy")
    assert render(view) =~ "roamer now has access as deploy on web1."

    assert Enum.any?(Ssm.Activity.list(), fn entry ->
             entry.activity_type == "auth" and entry.target == "roamer@web1:deploy"
           end)
  end

  test "a granted key with another comment on the host is listed once, present", %{conn: conn} do
    # prod 2026-11-08: listed as "missing on host" and "not authorized" at once
    wb = user_fixture(%{username: "wb"})
    host = host_fixture(%{name: "dev"})
    material = valid_material(<<7>>)
    key_fixture(wb, %{key_type: "ssh-ed25519", key_base64: material, name: "Wim Bonis 2022"})
    authorization_fixture(wb, host, %{login: "deploy"})

    stub_keyfiles(host.id, [
      %{
        login: "deploy",
        has_pragma: true,
        readonly_condition: nil,
        keyfile: ~s(no-pty ssh-ed25519 #{material} wb@laptop\r\n)
      }
    ])

    {:ok, view, _html} = live(conn, ~p"/diff?host_id=#{host.id}")
    html = render_async(view)

    refute html =~ "missing on host"
    refute html =~ "not authorized"
    refute has_element?(view, "[id^='allow-key-deploy-']")
  end

  test "an extra key with an options prefix still gets its Allow button", %{conn: conn} do
    roamer = user_fixture(%{username: "roamer"})
    host = host_fixture(%{name: "web1"})
    material = valid_material(<<8>>)
    key_fixture(roamer, %{key_type: "ssh-ed25519", key_base64: material, name: "roam"})

    stub_keyfiles(host.id, [
      %{
        login: "deploy",
        has_pragma: true,
        readonly_condition: nil,
        keyfile: ~s(from="10.0.0.0/8" ssh-ed25519 #{material} roam)
      }
    ])

    {:ok, view, _html} = live(conn, ~p"/diff?host_id=#{host.id}")
    render_async(view)

    assert has_element?(view, "[id^='allow-key-deploy-']", "Allow (roamer)")
  end

  test "an unknown extra key can be assigned to a user, granting the login too", %{conn: conn} do
    authorized = user_fixture(%{username: "expected"})
    adopter = user_fixture(%{username: "adopter"})
    host = host_fixture(%{name: "web1"})

    key_fixture(authorized, %{key_type: "ssh-ed25519", key_base64: "SYNCED", name: "laptop"})
    authorization_fixture(authorized, host, %{login: "deploy"})

    stray_material = valid_material(<<2>>)

    stub_keyfiles(host.id, [
      %{
        login: "deploy",
        has_pragma: true,
        readonly_condition: nil,
        keyfile: "ssh-ed25519 SYNCED laptop\nssh-ed25519 #{stray_material} stray@box"
      }
    ])

    {:ok, view, _html} = live(conn, ~p"/diff?host_id=#{host.id}")
    render_async(view)

    view |> element("[id^='assign-key-deploy-']") |> render_click()
    assert has_element?(view, "#unknown-key-modal", "stray@box")

    # "Create user" is preselected, prefilled from the key comment
    assert has_element?(view, "#unknown-key-form option[value=new][selected]")
    assert has_element?(view, ~s(#unknown-key-form input[name="assign[username]"][value="stray"]))

    assert has_element?(
             view,
             ~s(#unknown-key-form input[name="assign[key_name]"][value="stray@box"])
           )

    view
    |> form("#unknown-key-form", assign: %{user_id: adopter.id, key_name: "build box"})
    |> render_change()

    refute has_element?(view, ~s(#unknown-key-form input[name="assign[username]"]))

    view
    |> form("#unknown-key-form", assign: %{user_id: adopter.id, key_name: "build box"})
    |> render_submit()

    render_async(view)

    key = Ssm.Users.get_key_by_base64(stray_material)
    assert key.user_id == adopter.id
    assert key.name == "build box"
    assert Ssm.Authorizations.exists?(adopter.id, host.id, "deploy")
  end

  test "an unknown extra key can create a new user with it", %{conn: conn} do
    authorized = user_fixture(%{username: "expected"})
    user_fixture(%{username: "taken"})
    host = host_fixture(%{name: "web1"})

    key_fixture(authorized, %{key_type: "ssh-ed25519", key_base64: "SYNCED", name: "laptop"})
    authorization_fixture(authorized, host, %{login: "deploy"})

    stray_material = valid_material(<<3>>)

    stub_keyfiles(host.id, [
      %{
        login: "deploy",
        has_pragma: true,
        readonly_condition: nil,
        keyfile:
          "ssh-ed25519 SYNCED laptop\nssh-ed25519 #{stray_material} Oliver Tegeler ot@FW13-OT"
      }
    ])

    {:ok, view, _html} = live(conn, ~p"/diff?host_id=#{host.id}")
    render_async(view)
    view |> element("[id^='assign-key-deploy-']") |> render_click()

    # a taken name keeps the dialog open with the error
    view
    |> form("#unknown-key-form", assign: %{user_id: "new", username: "taken", key_name: "x"})
    |> render_submit()

    assert has_element?(view, "#unknown-key-modal #unknown-key-error", "already been taken")
    assert Ssm.Users.get_key_by_base64(stray_material) == nil

    view
    |> form("#unknown-key-form",
      assign: %{user_id: "new", username: "ot", key_name: "Oliver Tegeler ot@FW13-OT"}
    )
    |> render_submit()

    render_async(view)

    refute has_element?(view, "#unknown-key-modal")
    key = Ssm.Users.get_key_by_base64(stray_material) |> Ssm.Repo.preload(:user)
    assert key.user.username == "ot"
    assert key.name == "Oliver Tegeler ot@FW13-OT"
    assert Ssm.Authorizations.exists?(key.user_id, host.id, "deploy")

    assert Enum.any?(Ssm.Activity.list(), fn entry ->
             entry.activity_type == "user" and entry.action == "create" and entry.target == "ot"
           end)
  end

  test "unparseable extra keys get no action button", %{conn: conn} do
    user = user_fixture()
    host = host_fixture(%{name: "web1"})
    key_fixture(user, %{key_type: "ssh-ed25519", key_base64: "SYNCED", name: "laptop"})
    authorization_fixture(user, host, %{login: "deploy"})

    stub_keyfiles(host.id, [
      %{
        login: "deploy",
        has_pragma: true,
        readonly_condition: nil,
        keyfile: "ssh-ed25519 SYNCED laptop\nssh-rsa NOTBASE64! junk"
      }
    ])

    {:ok, view, _html} = live(conn, ~p"/diff?host_id=#{host.id}")
    render_async(view)

    assert has_element?(view, "#diff-detail", "not authorized")
    refute has_element?(view, "[id^='allow-key-']")
    refute has_element?(view, "[id^='assign-key-']")
  end

  describe "list view" do
    test "Hosts keeps key differences across connection tests and refreshes the comparison", %{
      conn: conn
    } do
      host = synced_setup()
      Ssm.Diffs.StatusCache.put(host.id, {:needs_sync, 2, 1})
      {:ok, view, _} = live(conn, ~p"/hosts")
      view |> element("#test-host-#{host.id}") |> render_click()
      render_async(view)
      assert has_element?(view, "#sync-row-#{host.id}[data-confirm*='adds 2']")
      view |> element("#recheck-row-#{host.id}") |> render_click()
      render_async(view)
      assert has_element?(view, "#diff-row-#{host.id}", "in sync")
      assert has_element?(view, "#sync-all[disabled]")
    end

    test "shows status and difference counts, searchable", %{conn: conn} do
      drifted = host_fixture(%{name: "drifted", address: "10.0.0.7"})
      clean = host_fixture(%{name: "clean", address: "10.0.0.8"})
      Ssm.Diffs.StatusCache.put(drifted.id, {:needs_sync, 2, 1})
      Ssm.Diffs.StatusCache.put(clean.id, :synced)

      {:ok, view, _html} = live(conn, ~p"/diff?view=list")

      assert has_element?(view, "#diff-row-#{drifted.id}", "3 difference(s)")
      assert has_element?(view, "#diff-row-#{drifted.id} .badge", "needs sync")
      assert has_element?(view, "#diff-row-#{clean.id}", "0 difference(s)")

      view |> element("#diff-search") |> render_change(%{q: "drift"})
      assert has_element?(view, "#diff-row-#{drifted.id}")
      refute has_element?(view, "#diff-row-#{clean.id}")
    end

    test "per-row sync writes the host and logs", %{conn: conn} do
      host = synced_setup()
      Ssm.Diffs.StatusCache.put(host.id, :synced)
      MockClient.set_default_exec(%Result{exit_code: 0})

      {:ok, view, _html} = live(conn, ~p"/diff?view=list")

      view |> element("#sync-row-#{host.id}") |> render_click()
      render_async(view)

      assert render(view) =~ "Synced web1"

      assert Enum.any?(MockClient.calls().exec_inputs, fn {_id, cmd, _input} ->
               String.contains?(cmd, "set_authorized_keyfile deploy")
             end)
    end

    test "a pending key check shows progress and blocks bulk sync until it finishes", %{
      conn: conn
    } do
      host = synced_setup()
      Ssm.Diffs.StatusCache.put(host.id, {:needs_sync, 1, 0})
      {:ok, view, _} = live(conn, ~p"/hosts")
      :sys.suspend(MockClient)

      try do
        view |> element("#recheck-row-#{host.id}") |> render_click()
        assert has_element?(view, "#diff-row-#{host.id} [role=status]", "Checking")
        assert has_element?(view, "#sync-all[disabled]")
        assert has_element?(view, "#recheck-all[disabled]")
      after
        :sys.resume(MockClient)
      end

      render_async(view)
      assert has_element?(view, "#diff-row-#{host.id}", "in sync")
      refute has_element?(view, "#recheck-all[disabled]")
    end

    test "per-row recheck refreshes one host", %{conn: conn} do
      host = synced_setup()
      Ssm.Diffs.StatusCache.put(host.id, {:needs_sync, 5, 5})

      {:ok, view, _html} = live(conn, ~p"/diff?view=list")
      assert has_element?(view, "#diff-row-#{host.id}", "10 difference(s)")

      view |> element("#recheck-row-#{host.id}") |> render_click()
      render_async(view)

      assert has_element?(view, "#diff-row-#{host.id} .badge", "in sync")
      assert %{state: "synced"} = Ssm.Diffs.HostChecks.stored()[host.id]
    end
  end

  test "sync all only touches hosts that need it", %{conn: conn} do
    synced_host = synced_setup()

    user = user_fixture()
    drifted = host_fixture(%{name: "drifted"})
    key_fixture(user, %{key_type: "ssh-ed25519", key_base64: "WANTED", name: nil})
    authorization_fixture(user, drifted, %{login: "root"})

    stub_keyfiles(drifted.id, [
      %{login: "root", has_pragma: false, readonly_condition: nil, keyfile: ""}
    ])

    MockClient.set_default_exec(%Result{exit_code: 0})

    {:ok, view, _html} = live(conn, ~p"/diff?view=cards")
    view |> element("#recheck-all") |> render_click()
    render_async(view)

    view |> element("#sync-all") |> render_click()
    render_async(view)

    assert render(view) =~ "Sync all done: 1 hosts synced."

    writes =
      Enum.filter(MockClient.calls().exec_inputs, fn {_id, cmd, _input} ->
        String.contains?(cmd, "set_authorized_keyfile")
      end)

    # root is the host's login user: ssm's own key is always written too
    own = Ssm.Test.OwnKeyStub.default()
    assert [{host_id, _, content}] = writes
    assert content == "ssh-ed25519 WANTED\n#{own} ssm\n"
    assert host_id == drifted.id
    refute host_id == synced_host.id
  end

  describe "manual sync lifecycle (Ssm.Diffs.SyncRunner)" do
    # two logins; the second write pauses, so the sync is caught half-way
    defp two_login_setup do
      host = synced_setup()
      other = user_fixture()
      key_fixture(other, %{key_type: "ssh-ed25519", key_base64: "SECONDKEY", name: "x"})
      authorization_fixture(other, host, %{login: "app"})

      stub_keyfiles(host.id, [
        %{login: "deploy", has_pragma: true, keyfile: ""},
        %{login: "app", has_pragma: true, keyfile: ""}
      ])

      MockClient.set_default_exec(%Result{exit_code: 0})
      on_exit(Ssm.Test.PausingClient.setup(self(), 2))
      host
    end

    defp sync_entries(target),
      do: Enum.filter(Ssm.Activity.list(), &(&1.action == "sync" and &1.target == target))

    defp eventually(fun, tries \\ 100) do
      cond do
        fun.() -> true
        tries == 0 -> false
        true -> Process.sleep(20) && eventually(fun, tries - 1)
      end
    end

    defp written_logins do
      Enum.count(MockClient.calls().exec_inputs, fn {_id, cmd, _input} ->
        String.contains?(cmd, "set_authorized_keyfile")
      end)
    end

    test "closing the page mid-sync still finishes the sync and writes its audit entry",
         %{conn: conn} do
      host = two_login_setup()

      {:ok, view, _html} = live(conn, ~p"/diff?host_id=#{host.id}")
      render_async(view)
      view |> element("#sync-host") |> render_click()

      assert_receive {:paused, writer}, 2_000
      assert written_logins() == 1

      Process.flag(:trap_exit, true)
      ref = Process.monitor(view.pid)
      Process.exit(view.pid, :kill)
      assert_receive {:DOWN, ^ref, :process, _, :killed}

      send(writer, :go)

      assert eventually(fn -> length(sync_entries("web1")) == 1 end)
      assert written_logins() == 2
      assert Ssm.Diffs.SyncRunner.status(host.id) == :idle
    end

    test "a second sync of the same host is refused while the first runs", %{conn: conn} do
      host = two_login_setup()

      {:ok, view, _html} = live(conn, ~p"/diff?host_id=#{host.id}")
      {:ok, other, _html} = live(conn, ~p"/diff?host_id=#{host.id}")
      render_async(view)
      render_async(other)

      view |> element("#sync-host") |> render_click()
      assert_receive {:paused, writer}, 2_000
      assert {:running, _run} = Ssm.Diffs.SyncRunner.status(host.id)

      # the same page: the server checks, not only the disabled button
      assert render_click(view, "sync", %{}) =~ "A sync of web1 is already running."

      # another page (or tab)
      other |> element("#sync-host") |> render_click()
      assert render_async(other) =~ "A sync of web1 is already running."

      send(writer, :go)
      assert render_async(view) =~ "Synced web1: 2 logins"
      assert length(sync_entries("web1")) == 1
      assert Ssm.Diffs.SyncRunner.status(host.id) == :idle
    end

    test "sync all shows its progress while it runs", %{conn: conn} do
      host = two_login_setup()
      Ssm.Diffs.StatusCache.put(host.id, {:needs_sync, 2, 0})

      {:ok, view, _html} = live(conn, ~p"/diff?view=cards")
      view |> element("#sync-all") |> render_click()
      assert_receive {:paused, writer}, 2_000

      assert has_element?(view, "#sync-progress-count", "0 of 1 hosts")
      assert has_element?(view, "#sync-progress-current", "web1")

      send(writer, :go)
      assert render_async(view) =~ "Sync all done: 1 hosts synced."
      refute has_element?(view, "#sync-progress")
    end

    test "sync all skips a host that is already syncing", %{conn: conn} do
      host = two_login_setup()

      {:ok, view, _html} = live(conn, ~p"/diff?host_id=#{host.id}")
      render_async(view)
      view |> element("#sync-host") |> render_click()
      assert_receive {:paused, writer}, 2_000

      Ssm.Diffs.StatusCache.put(host.id, {:needs_sync, 2, 0})
      {:ok, all, _html} = live(conn, ~p"/diff?view=cards")
      all |> element("#sync-all") |> render_click()
      assert render_async(all) =~ "1 already running"

      send(writer, :go)
      render_async(view)
      assert length(sync_entries("web1")) == 1
    end
  end

  describe "key rows" do
    defp blob(type, size),
      do: Base.encode64(<<byte_size(type)::32>> <> type <> :binary.copy(<<7>>, size))

    test "a long key is shortened, copyable, and links to its owner", %{conn: conn} do
      long = blob("ssh-rsa", 300)
      tail = binary_part(long, byte_size(long) - 20, 20)
      owner = user_fixture(%{username: "wim"})
      host = host_fixture(%{name: "web1"})
      key_fixture(owner, %{key_type: "ssh-rsa", key_base64: long, name: "laptop"})
      authorization_fixture(owner, host, %{login: "deploy"})

      stub_keyfiles(host.id, [
        %{login: "deploy", has_pragma: true, keyfile: "ssh-rsa #{long} wim@laptop"}
      ])

      {:ok, view, _html} = live(conn, ~p"/diff?host_id=#{host.id}")
      render_async(view)

      assert has_element?(
               view,
               "#key-line-deploy-0",
               "ssh-rsa " <> binary_part(long, 0, 12) <> "…"
             )

      assert has_element?(view, "#key-line-deploy-0", tail <> " wim@laptop")
      refute has_element?(view, "#key-line-deploy-0", long)
      assert has_element?(view, ~s(#copy-line-deploy-0[data-copy="ssh-rsa #{long} wim@laptop"]))
      assert has_element?(view, ~s(#owner-deploy-0[href="/keys?user_id=#{owner.id}"]), "wim")
      assert has_element?(view, "#copy-keyfile-deploy")
      assert render(element(view, "#copy-keyfile-deploy")) =~ long
    end

    test "Remove <user> marks every key of that user and can sync at once", %{conn: conn} do
      wim = user_fixture(%{username: "wim"})
      other = user_fixture(%{username: "other"})
      host = host_fixture(%{name: "web1"})
      k1 = Base.encode64(<<11::32>> <> "ssh-ed25519" <> :binary.copy(<<1>>, 32))
      k2 = Base.encode64(<<11::32>> <> "ssh-ed25519" <> :binary.copy(<<2>>, 32))
      k3 = Base.encode64(<<11::32>> <> "ssh-ed25519" <> :binary.copy(<<3>>, 32))
      key_fixture(wim, %{key_type: "ssh-ed25519", key_base64: k1, name: "a"})
      key_fixture(wim, %{key_type: "ssh-ed25519", key_base64: k2, name: "b"})
      key_fixture(other, %{key_type: "ssh-ed25519", key_base64: k3, name: "c"})
      authorization_fixture(wim, host, %{login: "deploy"})
      authorization_fixture(other, host, %{login: "deploy"})

      stub_keyfiles(host.id, [
        %{
          login: "deploy",
          has_pragma: true,
          keyfile: "ssh-ed25519 #{k1} a\nssh-ed25519 #{k2} b\nssh-ed25519 #{k3} c"
        }
      ])

      {:ok, view, _html} = live(conn, ~p"/diff?host_id=#{host.id}")
      render_async(view)

      view |> element("#revoke-deploy-0") |> render_click()

      assert view
             |> render()
             |> LazyHTML.from_document()
             |> LazyHTML.query(".remove-marked")
             |> Enum.count() == 2
    end

    test "a login whose home is not there is not shown as keys missing", %{conn: conn} do
      owner = user_fixture(%{username: "blue"})
      host = host_fixture(%{name: "red1"})
      key_fixture(owner, %{key_type: "ssh-ed25519", key_base64: blob("ssh-ed25519", 32)})
      authorization_fixture(owner, host, %{login: "blue"})

      # root's access holds no key: an empty file is in sync
      authorization_fixture(user_fixture(), host, %{login: "root"})

      stub_keyfiles(host.id, [
        %{login: "blue", has_pragma: false, home_state: "home_missing", keyfile: ""},
        %{login: "root", has_pragma: true, keyfile: ""}
      ])

      {:ok, view, _html} = live(conn, ~p"/diff?host_id=#{host.id}")
      render_async(view)

      assert render(view) =~ "home not available"
      assert render(view) =~ "inactive HA node"
      # put aside in one closed section, the logins with a home stay outside it
      assert has_element?(view, "details#unavailable-logins:not([open]) [data-login=blue]")
      assert has_element?(view, "#unavailable-logins summary", "1 login without its home")
      refute has_element?(view, "#unavailable-logins [data-login=root]")
      assert has_element?(view, "#diff-detail [data-login=root]")
      # nothing to compare there: not "needs sync", not an error
      assert Ssm.Diffs.SyncCheck.status(elem(Ssm.Diffs.host_diff(host.id), 1)) == :synced
    end

    test "a missing key's manual access can be removed from the diff", %{conn: conn} do
      owner = user_fixture(%{username: "gone"})
      host = host_fixture(%{name: "web1"})

      key_fixture(owner, %{
        key_type: "ssh-ed25519",
        key_base64: blob("ssh-ed25519", 32),
        name: "old"
      })

      auth = authorization_fixture(owner, host, %{login: "deploy"})
      stub_keyfiles(host.id, [%{login: "deploy", has_pragma: true, keyfile: ""}])

      {:ok, view, _html} = live(conn, ~p"/diff?host_id=#{host.id}")
      render_async(view)

      refute has_element?(view, "#remove-key-deploy-0")
      assert has_element?(view, "#revoke-deploy-0", "Remove gone")
      view |> element("#revoke-deploy-0") |> render_click()
      assert has_element?(view, "#remove-user-modal")
      assert has_element?(view, "#remove-user-line-0.remove-marked")
      view |> element("#remove-user-confirm") |> render_click()
      render_async(view)

      refute Ssm.Repo.get(Ssm.Authorizations.Authorization, auth.id)
      refute has_element?(view, "#revoke-deploy-0")

      # only the Sync button writes to a host
      refute Enum.any?(MockClient.calls().exec, &(inspect(&1) =~ "set_authorized_keyfile"))
    end
  end

  describe "connect checklist" do
    test "a host ssm cannot read yet shows the steps to connect it", %{conn: conn} do
      host = host_fixture(%{name: "fresh", username: "admin"})
      MockClient.fail_connect(host.id)

      {:ok, view, _html} = live(conn, ~p"/diff?host_id=#{host.id}")
      render_async(view)

      assert has_element?(view, "#host-setup")
      assert has_element?(view, "#host-setup-pin[data-state=todo]")
      assert has_element?(view, "#host-setup-pin #host-setup-pin-open")
      assert has_element?(view, "#host-setup-own-key[data-state=todo]", "admin")
      own = Ssm.Test.OwnKeyStub.default()
      assert has_element?(view, ~s(#host-setup-own-key [data-copy="#{own} ssm"]))
    end

    test "a pinned host that was read shows no checklist", %{conn: conn} do
      host = synced_setup()

      {:ok, host} =
        Ssm.Hosts.update_host(host, %{
          key_fingerprint: "ssh-ed25519 SHA256:fL66gvwaZdYDdKSZ3NwHakAvwnspoc1Lj5IAqcb4+4Q"
        })

      {:ok, view, _html} = live(conn, ~p"/diff?host_id=#{host.id}")
      render_async(view)

      refute has_element?(view, "#host-setup")
    end

    test "a disabled host is enabled from the hint, not from a menu", %{conn: conn} do
      host = host_fixture(%{disabled: true})

      {:ok, view, _html} = live(conn, ~p"/diff?host_id=#{host.id}")
      view |> element("#host-disabled-enable") |> render_click()

      refute Ssm.Hosts.get_host(host.id).disabled
    end
  end

  describe "host key dialog" do
    @ed "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIDe2nndD7+tlXY2983h/zouDiBPDl6Ni4YtTK7Y5TyuQ"
    @ed_fp "ssh-ed25519 SHA256:fL66gvwaZdYDdKSZ3NwHakAvwnspoc1Lj5IAqcb4+4Q"
    @ecdsa "ecdsa-sha2-nistp256 AAAAE2VjZHNhLXNoYTItbmlzdHAyNTYAAAAIbmlzdHAyNTYAAABBBFcTF9aipgeAMjSyElCBUTSHDTlKCt9j/Rda6GA9o9fdyrrRR0KyMQ4Le+pszUVoysgdLYBJvYZaTVlBPq/Gy4U="
    @ecdsa_fp "ecdsa-sha2-nistp256 SHA256:lF0rWjfoTUXjkp9k51UM1vcqsjpqOz9XcMLrCCVpnNM"

    defp open_host_key(conn, host) do
      stub_keyfiles(host.id, [])
      {:ok, view, _html} = live(conn, ~p"/diff?host_id=#{host.id}")
      render_async(view)
      view |> element("#host-key-open") |> render_click()
      render_async(view)
      view
    end

    test "an unpinned host is pinned from its own page", %{conn: conn} do
      host = host_fixture()
      MockClient.set_host_keys(host.id, [@ed])
      view = open_host_key(conn, host)

      assert has_element?(view, "#host-key-modal", "not pinned")
      view |> element("#host-key-pin") |> render_click()
      html = render_async(view)

      assert html =~ "Host key pinned"
      refute has_element?(view, "#host-key-modal")
      assert Ssm.Hosts.get_host(host.id).key_fingerprint == @ed_fp
    end

    test "a changed key is accepted after typing the new fingerprint's end", %{conn: conn} do
      host = host_fixture()
      MockClient.set_host_keys(host.id, [@ecdsa])
      {:ok, :pinned, _} = Ssm.Hosts.pin_host_key(host)
      MockClient.set_host_keys(host.id, [@ed])

      view = open_host_key(conn, host)
      assert has_element?(view, "#host-key-modal", @ecdsa_fp)
      assert has_element?(view, "#host-key-modal", @ed_fp)
      assert has_element?(view, ~s(#host-key-accept[data-confirm-type="5IAqcb4+4Q"]))

      view |> element("#host-key-accept") |> render_click()
      html = render_async(view)

      assert html =~ "Accepted the new host key"
      assert Ssm.Hosts.get_host(host.id).key_fingerprint == @ed_fp
      assert "accept_host_key" in Enum.map(Ssm.Activity.list(activity_type: "host"), & &1.action)
    end

    test "a host that presents its pinned key needs nothing", %{conn: conn} do
      host = host_fixture()
      MockClient.set_host_keys(host.id, [@ed])
      {:ok, :pinned, _} = Ssm.Hosts.pin_host_key(host)

      view = open_host_key(conn, host)
      assert has_element?(view, "#host-key-modal", "presents the pinned key")
      refute has_element?(view, "#host-key-accept")
      refute has_element?(view, "#host-key-pin")
    end
  end

  describe "host actions in the single-host view" do
    defp open_host(conn, host) do
      stub_keyfiles(host.id, [])
      {:ok, view, _html} = live(conn, ~p"/diff?host_id=#{host.id}")
      render_async(view)
      view
    end

    test "edit saves the host and logs it", %{conn: conn} do
      host = host_fixture(%{name: "edit-me"})
      view = open_host(conn, host)

      view |> element("#host-edit-open") |> render_click()
      assert has_element?(view, "#host-modal #host-form")

      view
      |> form("#host-form", host: %{comment: "rack 4"})
      |> render_submit()

      refute has_element?(view, "#host-modal")
      assert render(view) =~ "Host edit-me updated."
      assert Ssm.Hosts.get_host(host.id).comment == "rack 4"
      assert "update" in Enum.map(Ssm.Activity.list(activity_type: "host"), & &1.action)
    end

    test "disable and enable from the host's page", %{conn: conn} do
      host = host_fixture(%{name: "toggle-me"})
      view = open_host(conn, host)

      view |> element("#host-toggle") |> render_click()
      assert Ssm.Hosts.get_host(host.id).disabled
      assert has_element?(view, "#host-toggle", "Enable")
      assert render(view) =~ "Host is disabled"

      view |> element("#host-toggle") |> render_click()
      render_async(view)
      refute Ssm.Hosts.get_host(host.id).disabled
      assert has_element?(view, "#host-toggle", "Disable")
    end

    test "an edit clears jump_via through the empty select value", %{conn: conn} do
      bastion = host_fixture(%{name: "bastion"})
      host = host_fixture(%{name: "web1", jump_via: bastion.id})
      view = open_host(conn, host)

      view |> element("#host-edit-open") |> render_click()
      view |> form("#host-form", host: %{name: "web1-renamed", jump_via: ""}) |> render_submit()

      updated = Ssm.Hosts.get_host(host.id)
      assert {updated.name, updated.jump_via} == {"web1-renamed", nil}
    end

    test "delete asks first, says what stays on the host, and returns to the list", %{conn: conn} do
      host = host_fixture(%{name: "victim"})
      view = open_host(conn, host)

      assert has_element?(view, ~s(#host-delete[data-confirm*="Delete host victim?"]))
      assert has_element?(view, ~s(#host-delete[data-confirm*="ssm's own key stay on the host"]))

      assert {:error, {:live_redirect, %{to: "/hosts"}}} =
               view |> element("#host-delete") |> render_click()

      assert Ssm.Hosts.get_host(host.id) == nil
      assert "delete" in Enum.map(Ssm.Activity.list(activity_type: "host"), & &1.action)
    end

    test "an admin opens the host's managed logins", %{conn: conn} do
      host = host_fixture()
      authorization_fixture(user_fixture(), host, %{login: "deploy"})
      view = open_host(conn, host)

      view |> element("#managed-logins-open") |> render_click()
      assert has_element?(view, "#managed-logins-modal #managed-login-deploy")
    end
  end

  describe "key files ssm does not manage" do
    test "keys in authorized_keys2 are shown as a warning, by fingerprint", %{conn: conn} do
      host = host_fixture()

      stub_keyfiles(host.id, [
        %{
          login: "Administrator",
          has_pragma: true,
          keyfile: "",
          keys_command: "/usr/bin/sss_ssh_authorizedkeys",
          other_keyfiles: [
            %{
              path: "/home/Administrator/.ssh/authorized_keys2",
              unsafe: "",
              keyfile: "ssh-rsa AAAAB3NzaC1yc2EAAAADAQABAAABAQ window_key\n"
            }
          ]
        }
      ])

      {:ok, view, _html} = live(conn, ~p"/diff?host_id=#{host.id}")
      render_async(view)

      selector = ~s([data-unmanaged="/home/Administrator/.ssh/authorized_keys2"])
      assert has_element?(view, selector, "1 key that sshd accepts")
      assert has_element?(view, selector, "(window_key)")
      refute has_element?(view, selector, "AAAAB3NzaC1yc2EAAAADAQABAAABAQ")
      assert has_element?(view, "#diff-detail-keys-command", "sss_ssh_authorizedkeys")
    end
  end
end
