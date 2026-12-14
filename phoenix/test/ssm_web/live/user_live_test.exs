defmodule SsmWeb.UserLiveTest do
  @moduledoc """
  The person page (`/users/:id`): keys are added (pasted), removed and the
  SSH user enabled or disabled where the person is shown, not on other pages.
  """
  use SsmWeb.ConnCase, async: false

  import Phoenix.LiveViewTest
  import Ssm.Fixtures

  alias Ssm.Users

  setup [:setup_htpasswd, :log_in]

  @ca_line "ecdsa-sha2-nistp384 AAAAE2VjZHNhLXNoYTItbmlzdHAzODQAAAAIbmlzdHAzODQAAABhBLZ6XP1Z3ID2Gu+mrvNmniIW09TVfPO4q03NDCa/7xGL/6I5J0Aw2d5cpsBQ2arCmO9y204ffmNd4YGCl7gAVMgojtY+uXnJlp9O+O1LR9v2togJOk2FfAfNyf/FAws4ag=="
  @line "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAINEW wim@laptop"

  test "a pasted key is parsed as you type and added to this user", %{conn: conn} do
    user = user_fixture(%{username: "wim"})
    {:ok, view, _html} = live(conn, ~p"/users/#{user.id}")

    assert has_element?(view, "#user-keys-empty")

    view |> form("#user-key-form", key: %{public_key: @line}) |> render_change()
    assert has_element?(view, "#user-key-feedback.text-success", "wim@laptop")

    view |> form("#user-key-form", key: %{public_key: @line}) |> render_submit()

    assert [%{key_type: "ssh-ed25519", name: "wim@laptop"} = key] =
             Users.list_keys(user_id: user.id)

    assert has_element?(view, "#user-key-#{key.id}")
    assert render(view) =~ "reaches its hosts at the next sync"

    assert [entry] = Enum.filter(Ssm.Activity.list(), &(&1.activity_type == "key"))
    assert {entry.action, entry.actor_username} == {"create", "admin"}
  end

  test "Add access opens the access form with this user already chosen", %{conn: conn} do
    user = user_fixture(%{username: "wim"})
    {:ok, view, _html} = live(conn, ~p"/users/#{user.id}")

    assert {:error, {:live_redirect, %{to: to}}} =
             view |> element("#user-add-access") |> render_click()

    assert to == "/access?user_id=#{user.id}&new=1"

    {:ok, access, _html} = live(conn, to)
    assert has_element?(access, "#authorization-form option[selected][value='#{user.id}']")
  end

  test "an invalid paste shows why and adds nothing", %{conn: conn} do
    user = user_fixture()
    {:ok, view, _html} = live(conn, ~p"/users/#{user.id}")

    html = view |> form("#user-key-form", key: %{public_key: "not a key"}) |> render_submit()

    assert has_element?(view, "#user-key-feedback.text-error")
    assert html =~ "Invalid key"
    assert Users.list_keys(user_id: user.id) == []
  end

  test "a key is removed after a confirm", %{conn: conn} do
    user = user_fixture()
    key = key_fixture(user, %{key_type: "ssh-ed25519", key_base64: "OLDKEY", name: "old"})
    {:ok, view, _html} = live(conn, ~p"/users/#{user.id}")

    button = "#remove-user-key-#{key.id}"
    assert has_element?(view, ~s(#{button}[data-confirm*="next sync"]))
    view |> element(button) |> render_click()

    assert Users.list_keys(user_id: user.id) == []
    refute has_element?(view, "#user-key-#{key.id}")
  end

  test "the user is disabled and enabled on its page", %{conn: conn} do
    user = user_fixture()
    {:ok, view, _html} = live(conn, ~p"/users/#{user.id}")

    view |> element("#user-toggle") |> render_click()
    refute Users.get_user(user.id).enabled
    assert has_element?(view, "#user-disabled-badge")

    view |> element("#user-toggle") |> render_click()
    assert Users.get_user(user.id).enabled
  end

  test "a certificate authority takes no key here", %{conn: conn} do
    {:ok, ca} = Ssm.Certs.create_ca(%{name: "sca-ca", key_line: @ca_line})
    {:ok, view, _html} = live(conn, ~p"/users/#{ca.id}")

    refute has_element?(view, "#user-key-form")
    refute has_element?(view, "[id^=remove-user-key-]")
  end
end
