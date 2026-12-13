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
end
