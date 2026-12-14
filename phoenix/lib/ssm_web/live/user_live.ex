defmodule SsmWeb.UserLive do
  @moduledoc """
  One SSH user (`/users/:id`), the place to manage a person: its keys
  (short, copyable; a pasted key is parsed as you type and added here,
  `key-paste|key-add`; `key-delete` removes one), enable/disable
  (`toggle-enabled`), its access per host and login (host → diff, grant
  rows → the user's grants) with the host's last key check, and its grants.
  Writes need `Users.writable?/2` (re-checked by the context in every
  event) and are audited like on the users and keys pages; a certificate
  authority takes no key change here (the Certificates page). Host data
  goes through the viewer's scope (ADR-0012): access on a host out of scope
  is not shown; the user and its keys are catalog data.
  """
  use SsmWeb, :live_view

  alias Ssm.{Authorizations, Diffs, Grants, Users}
  alias Ssm.Activity.Entries
  alias Ssm.Diffs.{HostCheck, HostChecks}
  alias Ssm.Users.{KeyParser, UserKey}

  @read_only "Read-only: this SSH user has access outside your scope (customers and host " <>
               "groups); a change would reach those hosts too."
  @admin_only "Only an admin may add keys to this SSH user: it holds key options only an " <>
                "admin may set (forwarding, environment, …)."

  @impl true
  def mount(%{"id" => raw}, _session, socket) do
    with {id, ""} <- Integer.parse(raw),
         %Users.User{} = user <- Users.get_user(id) do
      {:ok, socket |> assign(paste: "", parsed: nil) |> load(user)}
    else
      _ ->
        {:ok,
         socket
         |> put_flash(:error, "SSH user not found.")
         |> push_navigate(to: ~p"/users")}
    end
  end

  defp load(socket, user) do
    scope = Ssm.Scope.of(socket.assigns.current_user)
    auths = Authorizations.list_authorizations(scope, user_id: user.id)
    checks = HostChecks.stored(scope)

    assign(socket,
      page_title: user.username,
      user: user,
      editable: socket.assigns.current_user.role != "viewer" and Users.writable?(scope, user),
      # access is chosen on the Access page, which checks scope and role again
      can_grant: socket.assigns.current_user.role != "viewer",
      keys: Users.list_keys(user_id: user.id),
      auths: Enum.sort_by(auths, &{&1.host.name, &1.login}),
      checks: checks,
      grants: Grants.list_grants(scope, ssh_user_id: user.id)
    )
  end

  # the user as stored now: every event acts on a fresh row, never on mount-time assigns
  defp reload(socket) do
    case Users.get_user(socket.assigns.user.id) do
      nil -> push_navigate(socket, to: ~p"/users")
      user -> load(socket, user)
    end
  end

  @impl true
  def handle_event("key-paste", %{"key" => %{"public_key" => paste}}, socket),
    do: {:noreply, assign(socket, paste: paste, parsed: parse(paste))}

  def handle_event("key-add", %{"key" => %{"public_key" => paste}}, socket) do
    socket = reload(socket)

    case parse(paste) || {:error, "paste a public key line"} do
      {:ok, parsed} -> {:noreply, add_key(socket, parsed)}
      error -> {:noreply, assign(socket, paste: paste, parsed: error)}
    end
  end

  def handle_event("key-delete", %{"id" => id}, socket) do
    socket = reload(socket)
    user = socket.assigns.user

    with %Users.User{} <- user,
         %UserKey{user_id: user_id} = key when user_id == user.id <- fetch_key(id),
         {:ok, _} <- Users.delete_key(scope(socket), key) do
      Entries.key(:delete, key, actor(socket))

      {:noreply,
       socket
       |> put_flash(:info, "Key #{key_label(key)} removed. It leaves the hosts at the next sync.")
       |> reload()}
    else
      {:error, :out_of_scope} -> {:noreply, put_flash(socket, :error, @read_only)}
      {:error, _reason} -> {:noreply, put_flash(socket, :error, "The key could not be removed.")}
      _ -> {:noreply, put_flash(socket, :error, "Key not found.")}
    end
  end

  def handle_event("toggle-enabled", _params, socket) do
    socket = reload(socket)
    user = socket.assigns.user

    case Users.update_user(scope(socket), user, %{enabled: !user.enabled}) do
      {:ok, updated} ->
        action = if updated.enabled, do: :enable, else: :disable
        Entries.user(action, updated, actor(socket))

        {:noreply,
         socket
         |> put_flash(:info, "#{updated.username} #{action}d. #{toggle_effect(updated)}")
         |> reload()}

      {:error, :out_of_scope} ->
        {:noreply, put_flash(socket, :error, @read_only)}

      {:error, _changeset} ->
        {:noreply, put_flash(socket, :error, "The user could not be changed.")}
    end
  end

  defp add_key(%{assigns: %{user: %Users.User{kind: "ca"}}} = socket, _parsed),
    do:
      put_flash(
        socket,
        :error,
        "A certificate authority's key is managed on the Certificates page."
      )

  defp add_key(socket, parsed) do
    attrs = %{
      "user_id" => socket.assigns.user.id,
      "key_type" => parsed.key_type,
      "key_base64" => parsed.key_base64,
      "name" => parsed.name
    }

    case Users.create_key(scope(socket), attrs, role: role(socket), actor: actor(socket)) do
      {:ok, key} ->
        Entries.key(:create, key, actor(socket))

        socket
        |> assign(paste: "", parsed: nil)
        |> put_flash(:info, "Key #{key_label(key)} added. It reaches its hosts at the next sync.")
        |> reload()

      {:error, :out_of_scope} ->
        put_flash(socket, :error, @read_only)

      {:error, :admin_only_options} ->
        put_flash(socket, :error, @admin_only)

      {:error, %Ecto.Changeset{} = changeset} ->
        assign(socket, parsed: {:error, key_error(changeset)})
    end
  end

  defp parse(paste) do
    if String.trim(paste) == "", do: nil, else: KeyParser.parse(paste)
  end

  defp key_error(changeset) do
    case changeset.errors[:key_base64] do
      {"has already been taken", _} -> "this key is already stored (Keys page shows its owner)"
      {message, _} -> "key material #{message}"
      nil -> "the key could not be saved"
    end
  end

  defp fetch_key(id) when is_binary(id) do
    case Integer.parse(id) do
      {id, ""} when id > 0 -> Users.get_key(id)
      _ -> nil
    end
  end

  defp fetch_key(_id), do: nil

  defp scope(socket), do: Ssm.Scope.of(socket.assigns.current_user)
  defp actor(socket), do: socket.assigns.current_user.actor
  defp role(socket), do: socket.assigns.current_user.role

  defp key_label(%UserKey{name: name}) when is_binary(name) and name != "", do: name
  defp key_label(%UserKey{key_type: type}), do: type

  defp toggle_effect(%Users.User{enabled: true}),
    do: "Their keys reach the hosts at the next sync."

  defp toggle_effect(%Users.User{enabled: false}),
    do: "Their keys leave the hosts at the next sync."

  defp paste_feedback({:ok, %{key_type: type, name: nil}}), do: "Detected #{type}, no comment"

  defp paste_feedback({:ok, %{key_type: type, name: name}}),
    do: "Detected #{type}, comment “#{name}”"

  defp paste_feedback({:error, reason}), do: "Invalid key: #{reason}"

  defp key_line(key), do: Diffs.format_key_line(key.key_type, key.key_base64, key.name)

  defp check_label(nil), do: SsmWeb.StatusText.check_state(nil)
  defp check_label(%HostCheck{state: state}), do: SsmWeb.StatusText.check_state(state)

  defp grant_target(%{customer: %{name: name}}), do: "customer " <> name
  defp grant_target(%{group: %{name: name}}), do: "group " <> name
  defp grant_target(_grant), do: "—"

  @impl true
  def render(assigns) do
    ~H"""
    <Layouts.app
      flash={@flash}
      current_user={@current_user}
      pending_sync={@pending_sync}
      active={:users}
    >
      <div class="space-y-6">
        <.link navigate={~p"/users"} class="btn btn-ghost btn-sm -ml-2">
          <.icon name="hero-arrow-left" class="size-4" /> SSH users
        </.link>

        <.header>
          <span id="user-name">{@user.username}</span>
          <span
            :if={@user.kind == "ca"}
            id="user-ca-badge"
            class="badge badge-info ml-2 align-middle"
            title="Its key is written as a cert-authority line; manage it on the Certificates page"
          >
            certificate authority
          </span>
          <span
            :if={!@user.enabled}
            id="user-disabled-badge"
            class="badge badge-error ml-2 align-middle"
          >
            disabled
          </span>
          <:subtitle>
            {@user.comment || "Public keys, host access and grants for this SSH user."}
          </:subtitle>
          <:actions>
            <button
              :if={@editable}
              id="user-toggle"
              type="button"
              class="btn btn-sm"
              phx-click="toggle-enabled"
              data-confirm={
                if @user.enabled,
                  do: "Disable #{@user.username}? Their keys leave every host at the next sync.",
                  else: nil
              }
            >
              <.icon name={if @user.enabled, do: "hero-no-symbol", else: "hero-power"} class="size-4" />
              {if @user.enabled, do: "Disable", else: "Enable"}
            </button>
            <.link id="user-keys-link" navigate={keys_path(@user.id)} class="btn btn-ghost btn-sm">
              <.icon name="hero-key" class="size-4" /> SSH keys
            </.link>
            <.link id="user-grants-link" navigate={grants_path(@user.id)} class="btn btn-ghost btn-sm">
              <.icon name="hero-squares-2x2" class="size-4" /> Grants
            </.link>
          </:actions>
        </.header>

        <p
          :if={!@editable and @current_user.role != "viewer"}
          id="user-read-only"
          class="alert alert-info text-sm"
        >
          <.icon name="hero-lock-closed" class="size-4" />
          Read-only for you: this SSH user has access outside your customers and host groups, or none
          yet. A change would reach hosts you cannot see.
        </p>

        <section class="space-y-3">
          <h2 class="font-semibold">Keys ({length(@keys)})</h2>
          <p :if={@keys == []} id="user-keys-empty" class="text-sm opacity-70">
            No keys yet.{if @editable and @user.kind != "ca",
              do: " Paste the person's public key below."}
          </p>
          <ul :if={@keys != []} id="user-keys" class="space-y-1">
            <li
              :for={key <- @keys}
              id={"user-key-#{key.id}"}
              class="flex items-center gap-2 rounded-field bg-base-200 px-3 py-1.5"
            >
              <span class="badge badge-ghost badge-sm">{key.key_type}</span>
              <span class="min-w-0 truncate text-sm font-medium">{key.name || "—"}</span>
              <code
                class="hidden min-w-0 truncate font-mono text-xs opacity-70 sm:inline"
                title={key_line(key)}
              >
                {short_base64(key.key_base64)}
              </code>
              <div class="ml-auto flex items-center gap-1">
                <.copy_text
                  id={"copy-user-key-#{key.id}"}
                  text={key_line(key)}
                  title="Copy the full key line"
                />
                <button
                  :if={@editable and @user.kind != "ca"}
                  id={"remove-user-key-#{key.id}"}
                  type="button"
                  class="btn btn-ghost btn-xs text-error"
                  phx-click="key-delete"
                  phx-value-id={key.id}
                  data-confirm={"Remove the key #{key_label(key)} from #{@user.username}? It leaves every host at the next sync."}
                  aria-label={"Remove key #{key_label(key)}"}
                  title="Remove key"
                >
                  <.icon name="hero-trash" class="size-4" />
                </button>
              </div>
            </li>
          </ul>

          <.form
            :if={@editable and @user.kind != "ca"}
            for={%{}}
            as={:key}
            id="user-key-form"
            phx-change="key-paste"
            phx-submit="key-add"
            class="space-y-2 rounded-box border border-base-300 p-3"
          >
            <label for="user-key-paste" class="label text-sm font-medium">Add a key</label>
            <div class="flex flex-col gap-2 sm:flex-row sm:items-start">
              <textarea
                id="user-key-paste"
                name="key[public_key]"
                rows="2"
                class="textarea textarea-sm w-full font-mono text-xs"
                placeholder="ssh-ed25519 AAAA… name@laptop"
                phx-debounce="300"
                aria-describedby="user-key-feedback"
              >{@paste}</textarea>
              <button type="submit" id="user-key-add" class="btn btn-primary btn-sm sm:self-start">
                <.icon name="hero-plus" class="size-4" /> Add key
              </button>
            </div>
            <p
              id="user-key-feedback"
              class={[
                "text-xs",
                match?({:ok, _}, @parsed) && "text-success",
                match?({:error, _}, @parsed) && "text-error",
                is_nil(@parsed) && "opacity-70"
              ]}
              aria-live="polite"
            >
              {if @parsed,
                do: paste_feedback(@parsed),
                else:
                  "Paste the whole line from the person's .pub file; its comment becomes the key's name."}
            </p>
          </.form>
        </section>

        <section class="space-y-2">
          <div class="flex flex-wrap items-center gap-2">
            <h2 class="font-semibold">Access ({length(@auths)})</h2>
            <.link
              :if={@can_grant and @user.kind != "ca"}
              id="user-add-access"
              navigate={~p"/access?user_id=#{@user.id}&new=1"}
              class="btn btn-sm ml-auto"
            >
              <.icon name="hero-plus" class="size-4" /> Add access
            </.link>
            <.link
              :if={@auths != []}
              navigate={~p"/access?user_id=#{@user.id}"}
              class="btn btn-ghost btn-sm"
            >
              Open in Access
            </.link>
          </div>
          <p :if={@auths == []} id="user-access-empty" class="text-sm opacity-70">
            No access on hosts you can see.
            <span :if={@can_grant and @user.kind != "ca"}>
              Use “Add access” to choose a host and login.
            </span>
          </p>
          <div :if={@auths != []} class="overflow-x-auto">
            <table id="user-access" class="table table-sm" phx-hook="StickyHead">
              <thead>
                <tr>
                  <th>Host</th>
                  <th>Login</th>
                  <th>Options</th>
                  <th>Source</th>
                  <th>Host check</th>
                </tr>
              </thead>
              <tbody>
                <tr :for={auth <- @auths} id={"user-auth-#{auth.id}"}>
                  <td><.host_link id={auth.host_id} name={auth.host.name} /></td>
                  <td>
                    <.link
                      navigate={host_path(auth.host_id)}
                      class="link link-hover font-mono text-xs"
                    >
                      {auth.login}
                    </.link>
                  </td>
                  <td class="max-w-xs truncate font-mono text-xs" title={auth.options}>
                    {auth.options}
                  </td>
                  <td>
                    <.link
                      :if={auth.grant_id}
                      navigate={grants_path(@user.id)}
                      class="badge badge-ghost badge-sm"
                    >
                      grant
                    </.link>
                    <span :if={!auth.grant_id} class="text-xs opacity-60">manual</span>
                  </td>
                  <td>
                    <% {label, class} = check_label(@checks[auth.host_id]) %>
                    <.link navigate={host_path(auth.host_id)} class={["badge badge-sm", class]}>
                      {label}
                    </.link>
                  </td>
                </tr>
              </tbody>
            </table>
          </div>
        </section>

        <section class="space-y-2">
          <h2 class="font-semibold">Grants ({length(@grants)})</h2>
          <p :if={@grants == []} class="text-sm opacity-60">No grants you can see.</p>
          <ul id="user-grants" class="space-y-1">
            <li :for={grant <- @grants} id={"user-grant-#{grant.id}"} class="text-sm">
              <.link navigate={grants_path(@user.id)} class="link link-hover">
                {grant_target(grant)}
              </.link>
              <span class="font-mono text-xs opacity-70">→ {grant.login}</span>
            </li>
          </ul>
        </section>
      </div>
    </Layouts.app>
    """
  end
end
