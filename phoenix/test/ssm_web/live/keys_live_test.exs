defmodule SsmWeb.KeysLiveTest do
  use SsmWeb.ConnCase, async: false

  import Phoenix.LiveViewTest
  import Ssm.Fixtures

  alias Ssm.Users

  setup [:setup_htpasswd, :log_in]

  test "redirects anonymous visitors" do
    conn = Phoenix.ConnTest.build_conn()
    assert {:error, {:redirect, %{to: "/sign-in"}}} = live(conn, ~p"/keys")
  end

  test "an empty key list offers to add a key; a filtered one offers to clear the filter",
       %{conn: conn} do
    {:ok, view, _html} = live(conn, ~p"/keys")
    assert has_element?(view, "#keys-empty a[href='/users']")
    refute has_element?(view, "#new-key")

    user = user_fixture(%{username: "alice"})
    {:ok, view, _} = live(conn, ~p"/keys")
    assert has_element?(view, "#keys-empty button", "Add key")
    key_fixture(user, %{name: "laptop"})

    {:ok, view, _html} = live(conn, ~p"/keys?q=nomatch")
    assert has_element?(view, "#keys-empty a", "Clear filters")
    refute has_element?(view, "#keys-empty button", "Add key")
  end

  test "clearing an empty type filter restores the list", %{conn: conn} do
    key = key_fixture(user_fixture())
    {:ok, view, _} = live(conn, ~p"/keys")
    view |> element("#pill-rsa") |> render_click()
    assert_patch(view, ~p"/keys?type=rsa")
    view |> element("#keys-empty a", "Clear filters") |> render_click()
    assert has_element?(view, "#keys-#{key.id}")
    assert has_element?(view, "#pill-all[aria-pressed=true]")
  end

  test "a long key list shows 100 rows and a Show more button", %{conn: conn} do
    user = user_fixture(%{username: "bulk"})
    for _ <- 1..120, do: key_fixture(user)

    {:ok, view, _html} = live(conn, ~p"/keys")
    assert has_element?(view, "#keys-position", "100 of 120")
    assert view |> element("#keys") |> render() |> String.split("<tr") |> length() == 101

    view |> element("#keys-more") |> render_click()
    assert has_element?(view, "#keys-position", "120 of 120")
    refute has_element?(view, "#keys-more")

    # a filter starts again at the first page of its result
    {:ok, view, _html} = live(conn, ~p"/keys?q=key-")
    assert has_element?(view, "#keys-position", "100 of 120")
  end

  test "lists keys with owner and type badge", %{conn: conn} do
    user = user_fixture(%{username: "alice"})
    key = key_fixture(user, %{name: "laptop"})

    {:ok, view, _html} = live(conn, ~p"/keys")

    assert has_element?(view, "#keys-#{key.id}", "alice")
    assert has_element?(view, "#keys-#{key.id}", "laptop")
    assert has_element?(view, "#keys-#{key.id} .badge", "ssh-ed25519")
  end

  test "filters by user via query param", %{conn: conn} do
    alice = user_fixture(%{username: "alice"})
    bob = user_fixture(%{username: "bob"})
    alice_key = key_fixture(alice)
    bob_key = key_fixture(bob)

    {:ok, view, _html} = live(conn, ~p"/keys?user_id=#{alice.id}")

    assert has_element?(view, "#keys-#{alice_key.id}")
    refute has_element?(view, "#keys-#{bob_key.id}")
  end

  test "creates a key from a pasted line, comment becomes the name", %{conn: conn} do
    user = user_fixture(%{username: "alice"})

    {:ok, view, _html} = live(conn, ~p"/keys")

    view |> element("#new-key") |> render_click()

    view
    |> form("#key-form",
      user_key: %{
        user_id: user.id,
        public_key: "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAINEW new-laptop",
        name: ""
      }
    )
    |> render_submit()

    assert has_element?(view, "#keys", "new-laptop")
    assert [key] = Users.list_keys(user_id: user.id)
    assert key.key_type == "ssh-ed25519"
    assert key.key_base64 == "AAAAC3NzaC1lZDI1NTE5AAAAINEW"

    assert [entry] = Ssm.Activity.list()
    assert entry.activity_type == "key"
    assert entry.action == "create"
    assert entry.target == "new-laptop"
  end

  test "an explicit name overrides the pasted comment", %{conn: conn} do
    user = user_fixture()

    {:ok, view, _html} = live(conn, ~p"/keys")

    view |> element("#new-key") |> render_click()

    view
    |> form("#key-form",
      user_key: %{
        user_id: user.id,
        public_key: "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAINEW pasted-comment",
        name: "chosen-name"
      }
    )
    |> render_submit()

    assert [key] = Users.list_keys(user_id: user.id)
    assert key.name == "chosen-name"
  end

  test "rejects a paste whose material does not match the declared type", %{conn: conn} do
    user = user_fixture()

    {:ok, view, _html} = live(conn, ~p"/keys")

    view |> element("#new-key") |> render_click()

    html =
      view
      |> form("#key-form",
        user_key: %{user_id: user.id, public_key: "ssh-ed25519 AAAA laptop"}
      )
      |> render_submit()

    assert html =~ "Invalid key"
    assert html =~ "does not match declared type"
    assert Users.count_keys() == 0
  end

  test "bulk import cuts a comment longer than a key name may be", %{conn: conn} do
    user = user_fixture()
    {:ok, view, _html} = live(conn, ~p"/keys")
    view |> element("#import-keys") |> render_click()

    view
    |> form("#key-import-form",
      import: %{
        user_id: user.id,
        keys_text: "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAALONG " <> String.duplicate("c", 300)
      }
    )
    |> render_submit()

    assert has_element?(view, "#import-results", "Line 1: imported")
    assert [key] = Users.list_keys(user_id: user.id)
    assert String.length(key.name) == 128
  end

  test "bulk import reports one result per line", %{conn: conn} do
    user = user_fixture(%{username: "alice"})

    {:ok, view, _html} = live(conn, ~p"/keys")

    view |> element("#import-keys") |> render_click()

    view
    |> form("#key-import-form",
      import: %{
        user_id: user.id,
        keys_text: """
        ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAINEW laptop
        not-a-key AAAA junk
        """
      }
    )
    |> render_submit()

    assert has_element?(view, "#import-results", "Line 1: imported")
    assert has_element?(view, "#import-results", "Line 2: unsupported key type")
    assert [_] = Users.list_keys(user_id: user.id)

    # imported lines leave the box, so a second submit cannot import them twice
    text = view |> element("#key-import-form textarea") |> render()
    refute text =~ "AAAAC3NzaC1lZDI1NTE5AAAAINEW"
    assert text =~ "not-a-key AAAA junk"
  end

  test "keys show their SHA256 fingerprint and are found by it", %{conn: conn} do
    user = user_fixture(%{username: "alice"})
    key = key_fixture(user, %{name: "laptop"})
    other = key_fixture(user, %{name: "desktop"})
    fingerprint = Ssm.People.fingerprint(key.key_base64)

    {:ok, view, _html} = live(conn, ~p"/keys")
    assert has_element?(view, "#keys", fingerprint)

    {:ok, view, _html} = live(conn, ~p"/keys?#{[q: String.slice(fingerprint, 7, 12)]}")
    assert has_element?(view, "#keys", "laptop")
    refute has_element?(view, "#keys", other.name)
  end

  test "edits only name and comment", %{conn: conn} do
    user = user_fixture()
    key = key_fixture(user, %{name: "old"})

    {:ok, view, _html} = live(conn, ~p"/keys")

    view |> element("#edit-key-#{key.id}") |> render_click()

    view
    |> form("#key-form", user_key: %{name: "renamed", extra_comment: "note"})
    |> render_submit()

    updated = Users.get_key(key.id)
    assert updated.name == "renamed"
    assert updated.extra_comment == "note"
    assert updated.key_base64 == key.key_base64
  end

  test "a crafted edit event cannot change the key material", %{conn: conn} do
    user = user_fixture()
    key = key_fixture(user, %{name: "old"})

    {:ok, view, _html} = live(conn, ~p"/keys")
    view |> element("#edit-key-#{key.id}") |> render_click()

    render_submit(view, "save", %{
      "user_key" => %{
        "name" => "renamed",
        "key_type" => "ssh-ed25519 AAAAOTHERKEY x",
        "key_base64" => "AAAAOTHERKEY"
      }
    })

    updated = Users.get_key(key.id)
    assert updated.name == "renamed"
    assert updated.key_type == key.key_type
    assert updated.key_base64 == key.key_base64
  end

  test "an event with a non-numeric id is a no-op, not a crash", %{conn: conn} do
    key = key_fixture(user_fixture())
    {:ok, view, _html} = live(conn, ~p"/keys")

    for event <- ~w(edit view delete),
        id <- ["abc", "1x", "", "0", "-1", "99999999999999999999"] do
      render_click(view, event, %{"id" => id})
    end

    assert Process.alive?(view.pid)
    assert Users.get_key(key.id)
  end

  test "view modal shows the full authorized_keys line", %{conn: conn} do
    user = user_fixture()
    key = key_fixture(user, %{name: "laptop", key_base64: "FULLKEYMATERIAL"})

    {:ok, view, _html} = live(conn, ~p"/keys")

    view |> element("#view-key-#{key.id}") |> render_click()

    assert has_element?(view, "#key-view-line", "ssh-ed25519 FULLKEYMATERIAL laptop")
  end

  test "cards view renders key cards", %{conn: conn} do
    user = user_fixture(%{username: "alice"})
    key = key_fixture(user, %{name: "laptop"})

    {:ok, view, _html} = live(conn, ~p"/keys")

    view |> element("#keys-view-cards") |> render_click()

    assert has_element?(view, "#keys-#{key.id}", "laptop")
    assert has_element?(view, "#keys-#{key.id}", "alice")
    assert has_element?(view, "#keys-#{key.id} #view-key-#{key.id}")
  end

  test "deletes a key", %{conn: conn} do
    user = user_fixture()
    key = key_fixture(user)

    {:ok, view, _html} = live(conn, ~p"/keys")

    view |> element("#delete-key-#{key.id}") |> render_click()

    refute has_element?(view, "#keys-#{key.id}")
    assert Users.get_key(key.id) == nil
  end
end
