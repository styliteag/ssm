defmodule SsmWeb.DiffAddAccessTest do
  @moduledoc """
  "Add access" on a login of the diff page: an SSH user or a certificate
  authority (with principals) gets an access entry for that login on the
  shown host. Database only; the host follows at the next sync.
  """
  use SsmWeb.ConnCase, async: false

  import Phoenix.LiveViewTest
  import Ssm.Fixtures

  alias Ssm.Authorizations
  alias Ssm.Certs
  alias Ssm.Ssh.MockClient
  alias Ssm.Ssh.Result

  @version_probe "sh .ssm/script.sh version 2>/dev/null || true"
  @ca_line "ecdsa-sha2-nistp384 AAAAE2VjZHNhLXNoYTItbmlzdHAzODQAAAAIbmlzdHAzODQAAABhBLZ6XP1Z3ID2Gu+mrvNmniIW09TVfPO4q03NDCa/7xGL/6I5J0Aw2d5cpsBQ2arCmO9y204ffmNd4YGCl7gAVMgojtY+uXnJlp9O+O1LR9v2togJOk2FfAfNyf/FAws4ag=="

  setup [:setup_htpasswd, :log_in]

  setup do
    start_supervised!(MockClient)
    Ssm.Diffs.StatusCache.reset()
    :ok
  end

  defp stub_root(host) do
    payload = Jason.encode!(%{version: "x", sha256: Ssm.Ssh.ScriptRunner.script_sha256()})
    MockClient.set_exec(host.id, @version_probe, %Result{stdout: payload})

    MockClient.set_exec(host.id, "sh .ssm/script.sh get_ssh_keyfiles", %Result{
      stdout: Jason.encode!([%{login: "root", has_pragma: true, keyfile: ""}])
    })
  end

  defp open_dialog(conn, host) do
    {:ok, view, _html} = live(conn, ~p"/diff?host_id=#{host.id}")
    render_async(view)
    view |> element("#add-access-root") |> render_click()
    view
  end

  test "gives an SSH user access as the login; holders are not offered", %{conn: conn} do
    host = host_fixture(%{name: "web1"})
    holder = user_fixture(%{username: "holder"})
    authorization_fixture(holder, host, %{login: "root"})
    dev = user_fixture(%{username: "dev"})
    stub_root(host)

    view = open_dialog(conn, host)

    assert has_element?(view, ~s(#add-access-form option[value="#{dev.id}"]))
    refute has_element?(view, ~s(#add-access-form option[value="#{holder.id}"]))

    view
    |> form("#add-access-form",
      access: %{user_id: dev.id, options: "no-pty", comment: "on call"}
    )
    |> render_submit(%{"access" => %{"host_id" => "999", "login" => "evil"}})

    render_async(view)
    refute has_element?(view, "#add-access-modal")
    assert render(view) =~ "dev now has access as root on web1."

    assert [auth] = Authorizations.list_authorizations(user_id: dev.id)

    assert {auth.host_id, auth.login, auth.options, auth.comment} ==
             {host.id, "root", "no-pty", "on call"}

    assert "create" in Enum.map(Ssm.Activity.list(), & &1.action)
  end

  test "a certificate authority needs principals", %{conn: conn} do
    host = host_fixture(%{name: "web1"})
    {:ok, ca} = Certs.create_ca(%{name: "sca-user-ca-202612", key_line: @ca_line})
    for name <- ~w(ifp level-3), do: {:ok, _} = Certs.create_principal(%{name: name})
    stub_root(host)

    view = open_dialog(conn, host)
    refute has_element?(view, "#add-access-principals")

    view |> form("#add-access-form", access: %{user_id: ca.id}) |> render_change()
    assert has_element?(view, "#add-access-principals-ifp")

    view |> form("#add-access-form", access: %{user_id: ca.id}) |> render_submit()
    assert has_element?(view, "#add-access-modal")
    assert Authorizations.list_authorizations(user_id: ca.id) == []

    view
    |> form("#add-access-form", access: %{user_id: ca.id, principals: ["level-3"]})
    |> render_submit()

    assert [auth] = Authorizations.list_authorizations(user_id: ca.id)
    assert {auth.login, auth.principals} == {"root", ["level-3"]}
  end
end
