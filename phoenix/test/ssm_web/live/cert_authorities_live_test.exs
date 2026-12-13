defmodule SsmWeb.CertAuthoritiesLiveTest do
  @moduledoc """
  The admin flow for certificate access: add an authority and a principal on
  the Certificates page, then grant it on the Access page with ticked
  principals.
  """

  use SsmWeb.ConnCase, async: false

  import Phoenix.LiveViewTest
  import Ssm.Fixtures

  alias Ssm.{Authorizations, Certs}

  setup [:setup_htpasswd, :log_in]

  @ca_line "ecdsa-sha2-nistp384 AAAAE2VjZHNhLXNoYTItbmlzdHAzODQAAAAIbmlzdHAzODQAAABhBLZ6XP1Z3ID2Gu+mrvNmniIW09TVfPO4q03NDCa/7xGL/6I5J0Aw2d5cpsBQ2arCmO9y204ffmNd4YGCl7gAVMgojtY+uXnJlp9O+O1LR9v2togJOk2FfAfNyf/FAws4ag=="

  test "add an authority (fingerprint shown first) and a principal", %{conn: conn} do
    {:ok, view, _html} = live(conn, ~p"/cert-authorities")
    ca = %{"name" => "sca-user-ca-202612", "key_line" => @ca_line, "comment" => ""}

    view |> form("#ca-form", %{"ca" => ca}) |> render_change()

    assert has_element?(
             view,
             "#ca-preview",
             "SHA256:rv8ckF4lsJen2HxFv6kYvw5DwvOBK542Lsl8UEUOG+A"
           )

    view |> form("#ca-form", %{"ca" => ca}) |> render_submit()
    assert [%{user: %{username: "sca-user-ca-202612", kind: "ca"}}] = Certs.list_cas()

    view
    |> form("#principal-form", %{"principal" => %{"name" => "level-3"}})
    |> render_submit()

    assert Certs.principal_names() == ["level-3"]
  end

  test "the Access form offers principals for an authority and warns off root", %{conn: conn} do
    for name <- ~w(ifp level-3), do: {:ok, _} = Certs.create_principal(%{name: name})
    {:ok, ca} = Certs.create_ca(%{name: "sca-user-ca-202612", key_line: @ca_line})
    host = host_fixture()

    {:ok, view, _html} = live(conn, ~p"/access")
    view |> element("#new-authorization") |> render_click()
    refute has_element?(view, "#authorization-principals")

    params = %{"user_id" => ca.id, "host_id" => host.id, "login" => "deploy"}
    view |> form("#authorization-form", %{"authorization" => params}) |> render_change()
    assert has_element?(view, "#authorization-principals-level-3")
    assert has_element?(view, "#authorization-principals-warning")

    params = Map.merge(params, %{"login" => "root", "principals" => ["", "level-3", "ifp"]})
    view |> form("#authorization-form", %{"authorization" => params}) |> render_change()
    refute has_element?(view, "#authorization-principals-warning")

    view |> form("#authorization-form", %{"authorization" => params}) |> render_submit()

    assert [%{login: "root", principals: ["ifp", "level-3"]}] =
             Authorizations.list_authorizations(user_id: ca.id)
  end

  describe "matrix" do
    setup do
      for name <- ~w(ifp level-3), do: {:ok, _} = Certs.create_principal(%{name: name})
      {:ok, ca} = Certs.create_ca(%{name: "sca-user-ca-202612", key_line: @ca_line})
      alice = user_fixture(%{username: "alice"})
      host = host_fixture(%{name: "web1"})
      # the matrix offers only logins that hold access somewhere
      authorization_fixture(alice, host, %{login: "root"})
      %{ca: ca, alice: alice, host: host}
    end

    test "a click on an authority's cell picks principals, a second one changes or revokes",
         %{conn: conn, ca: ca, host: host} do
      {:ok, view, _html} = live(conn, ~p"/access?view=matrix&login=root")
      cell = "#matrix-cell-#{ca.id}-#{host.id}"

      assert has_element?(view, "#{cell}:not([data-confirm])")
      view |> element(cell) |> render_click()
      assert has_element?(view, "#matrix-cert-principals-level-3")
      refute has_element?(view, "#matrix-cert-revoke")

      view |> form("#matrix-cert-form", %{"cert" => %{"principals" => [""]}}) |> render_submit()
      assert has_element?(view, "#matrix-cert-form", "choose at least one principal")
      assert Authorizations.list_authorizations(user_id: ca.id) == []

      html =
        view
        |> form("#matrix-cert-form", %{"cert" => %{"principals" => ["", "level-3", "ifp"]}})
        |> render_submit()

      assert html =~ "Added access: sca-user-ca-202612 on web1 as root"
      refute has_element?(view, "#matrix-cert-form")
      assert has_element?(view, "#{cell}.btn-success[title*=\"ifp, level-3\"]")

      assert [%{login: "root", principals: ["ifp", "level-3"]}] =
               Authorizations.list_authorizations(user_id: ca.id)

      view |> element(cell) |> render_click()
      assert has_element?(view, "#matrix-cert-principals-ifp[checked]")

      view
      |> form("#matrix-cert-form", %{"cert" => %{"principals" => ["", "ifp"]}})
      |> render_submit()

      assert [%{principals: ["ifp"]}] = Authorizations.list_authorizations(user_id: ca.id)

      view |> element(cell) |> render_click()
      assert has_element?(view, "#matrix-cert-revoke[data-confirm]")
      view |> element("#matrix-cert-revoke") |> render_click()
      assert Authorizations.list_authorizations(user_id: ca.id) == []

      actions = Enum.map(Ssm.Activity.list(), & &1.action)
      assert Enum.count(actions, &(&1 in ~w(create update delete))) == 3
    end

    test "a login other than root warns before certificate access is added",
         %{conn: conn, ca: ca, alice: alice, host: host} do
      authorization_fixture(alice, host, %{login: "deploy"})
      {:ok, view, _html} = live(conn, ~p"/access?view=matrix&login=deploy")

      view |> element("#matrix-cell-#{ca.id}-#{host.id}") |> render_click()
      assert has_element?(view, "#matrix-cert-principals-warning")
      assert has_element?(view, "#matrix-cert-save[data-confirm]")
    end

    test "show only users with keys or only certificate authorities",
         %{conn: conn, ca: ca, alice: alice} do
      {:ok, view, _html} = live(conn, ~p"/access?view=matrix&login=root")
      assert has_element?(view, "#matrix-row-#{ca.id}")
      assert has_element?(view, "#matrix-row-#{alice.id}")

      view |> form("#matrix-form", %{"kind" => "ca"}) |> render_change()
      assert_patch(view, ~p"/access?#{%{"view" => "matrix", "login" => "root", "kind" => "ca"}}")
      assert has_element?(view, "#matrix-row-#{ca.id}")
      refute has_element?(view, "#matrix-row-#{alice.id}")

      {:ok, view, _html} = live(conn, ~p"/access?view=matrix&login=root&kind=keys")
      refute has_element?(view, "#matrix-row-#{ca.id}")
      assert has_element?(view, "#matrix-row-#{alice.id}")
    end
  end

  describe "principals matrix" do
    test "rows are hosts, columns principals, a cell names the authorities", %{conn: conn} do
      for name <- ~w(ifp level-3), do: {:ok, _} = Certs.create_principal(%{name: name})
      {:ok, ca} = Certs.create_ca(%{name: "sca-user-ca-202612", key_line: @ca_line})
      web = host_fixture(%{name: "web1"})
      db = host_fixture(%{name: "db1"})

      {:ok, _} =
        Authorizations.create_authorization(%{
          user_id: ca.id,
          host_id: web.id,
          login: "root",
          principals: ["level-3"]
        })

      {:ok, view, _html} = live(conn, ~p"/access?view=principals&login=all")

      assert has_element?(view, "#pmatrix-col-ifp")
      assert has_element?(view, "#pmatrix-col-level-3")
      cell = "#pmatrix-cell-level-3-#{web.id}"
      assert has_element?(view, ~s(#{cell}[title*="sca-user-ca-202612"]), "1")
      assert has_element?(view, "#pmatrix-cell-level-3-#{db.id}", "0")
      assert has_element?(view, "#pmatrix-cell-ifp-#{web.id}", "0")

      view |> element("#matrix-hide-rows") |> render_click()

      assert_patch(
        view,
        ~p"/access?#{%{"view" => "principals", "login" => "all", "hide" => "rows"}}"
      )

      refute has_element?(view, "#pmatrix-col-ifp")
      assert has_element?(view, "#pmatrix-col-level-3")
    end

    test "every host fits: hosts page down, up to the row bound", %{conn: conn} do
      {:ok, _} = Certs.create_principal(%{name: "ifp"})
      hosts = for i <- 1..60, do: host_fixture(%{name: "h#{String.pad_leading("#{i}", 2, "0")}"})

      {:ok, view, _html} = live(conn, ~p"/access?view=principals&login=all")
      assert has_element?(view, "#pmatrix-host-#{hd(hosts).id}")
      refute has_element?(view, "#pmatrix-host-#{List.last(hosts).id}")

      view |> element("#pmatrix-more-hosts") |> render_click()
      assert has_element?(view, "#pmatrix-host-#{List.last(hosts).id}")
      refute has_element?(view, "#pmatrix-more-hosts")
    end

    test "an admin toggles the selected authority's principals per host", %{conn: conn} do
      for name <- ~w(ifp level-3), do: {:ok, _} = Certs.create_principal(%{name: name})
      {:ok, ca} = Certs.create_ca(%{name: "sca-user-ca-202612", key_line: @ca_line})
      web = host_fixture(%{name: "web1"})
      # root is offered as soon as anyone has access as root
      authorization_fixture(user_fixture(), web, %{login: "root"})
      rows = fn -> Authorizations.list_authorizations(user_id: ca.id) end

      {:ok, view, _html} = live(conn, ~p"/access?view=principals")
      assert has_element?(view, "#pmatrix-ca option[selected][value='#{ca.id}']")
      level3 = "#pmatrix-cell-level-3-#{web.id}"
      ifp = "#pmatrix-cell-ifp-#{web.id}"

      # adding asks nothing on root; the first principal creates the access
      assert has_element?(view, "button#{level3}:not([data-confirm])")
      html = view |> element(level3) |> render_click()
      assert html =~ "Added level-3"
      assert [%{login: "root", principals: ["level-3"]}] = rows.()

      view |> element(ifp) |> render_click()
      assert [%{principals: ["ifp", "level-3"]}] = rows.()

      # removing asks first; the last principal revokes the access
      assert has_element?(view, ~s(#{level3}[data-confirm*="Remove level-3"]))
      view |> element(level3) |> render_click()
      assert [%{principals: ["ifp"]}] = rows.()

      assert has_element?(view, ~s(#{ifp}[data-confirm*="last principal"]))
      view |> element(ifp) |> render_click()
      assert rows.() == []

      actions = Enum.map(Ssm.Activity.list(), & &1.action)
      assert Enum.count(actions, &(&1 in ~w(create update delete))) == 4

      # the all view only counts
      {:ok, view, _html} = live(conn, ~p"/access?view=principals&login=all")
      refute has_element?(view, "button#{level3}")
      assert has_element?(view, "span#{level3}")
    end

    test "adding on a login other than root warns first", %{conn: conn} do
      {:ok, _} = Certs.create_principal(%{name: "ifp"})
      {:ok, _ca} = Certs.create_ca(%{name: "sca-user-ca-202612", key_line: @ca_line})
      web = host_fixture(%{name: "web1"})
      authorization_fixture(user_fixture(), web, %{login: "deploy"})

      {:ok, view, _html} = live(conn, ~p"/access?view=principals&login=deploy")
      assert has_element?(view, ~s(#pmatrix-cell-ifp-#{web.id}[data-confirm*="as deploy"]))
    end
  end
end
