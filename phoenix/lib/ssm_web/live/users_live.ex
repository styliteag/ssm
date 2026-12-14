defmodule SsmWeb.UsersLive do
  @moduledoc """
  Users page: managed key owners with per-user key/authorization counts,
  create/edit modal, enable/disable toggle, delete (cascades keys and
  authorizations), row selection with merge + bulk delete, and per-user
  split-keys — the React UsersPage incl. its SplitKeys/MergeUsers/BulkDelete
  modals. Split copies **all** of the source user's authorizations (the React
  modal's default selection) rather than a hand-picked subset.

  Rows are a plain assign, not a stream: selection state must re-render rows,
  and the page loads all users anyway.
  """

  use SsmWeb, :live_view

  alias Ssm.Activity
  alias Ssm.Activity.{Actions, Entries}
  alias Ssm.Users
  alias Ssm.Users.BulkOps
  alias Ssm.Users.User
  alias SsmWeb.Layouts

  @page_size 100

  @impl true
  def mount(_params, _session, socket) do
    {:ok,
     socket
     |> assign(page_title: "SSH users")
     |> assign(form: nil, editing: nil)
     |> assign(selected: MapSet.new(), splitting: nil, merging: nil, bulk_deleting: false)
     |> assign(sort: nil, view: "list", q: nil, status: nil)
     |> assign(limit: @page_size, page_size: @page_size)
     |> reload_users()}
  end

  @impl true
  def handle_params(params, _uri, socket) do
    status = if params["status"] in ~w(enabled disabled), do: params["status"]

    {:noreply,
     socket |> assign(q: params["q"], status: status, limit: @page_size) |> reload_users()}
  end

  defp row_matches?(row, q, status) do
    matches?(q, [row.user.username, row.user.comment]) and
      (status == nil or status == "enabled" == row.user.enabled)
  end

  defp reload_users(socket) do
    scope = Ssm.Scope.of(socket.assigns.current_user)
    grant_counts = scope |> Ssm.Grants.list_grants() |> Enum.frequencies_by(& &1.ssh_user_id)

    rows =
      Users.list_users_with_counts(scope)
      |> Enum.map(&Map.merge(&1, %{id: &1.user.id, grant_count: grant_counts[&1.user.id] || 0}))
      |> Enum.filter(&row_matches?(&1, socket.assigns.q, socket.assigns.status))
      |> SsmWeb.TableSort.sort(socket.assigns.sort, user_sorters())

    ids = MapSet.new(rows, & &1.id)

    socket
    |> assign(:rows, Enum.take(rows, socket.assigns.limit))
    |> assign(:user_count, length(rows))
    |> update(:selected, &MapSet.intersection(&1, ids))
  end

  defp user_sorters do
    %{
      "username" => &SsmWeb.TableSort.string(&1.user.username),
      "status" => &if(&1.user.enabled, do: 0, else: 1),
      "keys" => & &1.key_count,
      "access" => & &1.authorization_count,
      "grants" => & &1.grant_count
    }
  end

  defp selected_rows(socket), do: selected_rows_from_assigns(socket.assigns)

  defp usernames(socket), do: Enum.map(socket.assigns.rows, & &1.user.username)

  ## Events: create/edit/delete/toggle (unchanged behavior)

  @impl true
  def handle_event("load_more", _params, socket),
    do: {:noreply, socket |> assign(:limit, socket.assigns.limit + @page_size) |> reload_users()}

  def handle_event("sort", %{"key" => key}, socket) do
    sort = SsmWeb.TableSort.toggle(socket.assigns.sort, key)
    {:noreply, socket |> assign(:sort, sort) |> reload_users()}
  end

  def handle_event("view-mode", %{"view" => view}, socket) when view in ~w(list cards) do
    {:noreply, assign(socket, :view, view)}
  end

  def handle_event("search", params, socket) do
    {:noreply, push_patch(socket, to: ~p"/users?#{query_params(params, ~w(q status))}")}
  end

  def handle_event("new", _params, socket) do
    {:noreply, assign(socket, form: to_form(Users.change_user(%User{})), editing: nil)}
  end

  def handle_event("edit", %{"id" => id}, socket) do
    case fetch_user(id) do
      nil ->
        {:noreply, put_flash(socket, :error, "User not found.")}

      user ->
        if Users.writable?(scope(socket), user),
          do: {:noreply, assign(socket, form: to_form(Users.change_user(user)), editing: user)},
          else: {:noreply, put_flash(socket, :error, bulk_error(:out_of_scope))}
    end
  end

  def handle_event("cancel", _params, socket) do
    {:noreply,
     assign(socket, form: nil, editing: nil, splitting: nil, merging: nil, bulk_deleting: false)}
  end

  def handle_event("validate", %{"user" => params}, socket) do
    changeset =
      (socket.assigns.editing || %User{})
      |> Users.change_user(params)
      |> Map.put(:action, :validate)

    {:noreply, assign(socket, form: to_form(changeset))}
  end

  def handle_event("save", %{"user" => params}, socket) do
    result =
      case socket.assigns.editing do
        nil -> Users.create_user(params)
        user -> Users.update_user(scope(socket), user, params)
      end

    case result do
      # a new user has no key yet: its page is where the key is pasted
      {:ok, user} when is_nil(socket.assigns.editing) ->
        log_user_activity(socket, :create, user)

        {:noreply,
         socket
         |> put_flash(:info, "User #{user.username} created. Paste its public key below.")
         |> push_navigate(to: ~p"/users/#{user.id}")}

      {:ok, user} ->
        log_user_activity(socket, :update, user)

        {:noreply,
         socket
         |> assign(form: nil, editing: nil)
         |> put_flash(:info, "User #{user.username} updated.")
         |> reload_users()}

      {:error, :out_of_scope} ->
        {:noreply, put_flash(socket, :error, bulk_error(:out_of_scope))}

      {:error, changeset} ->
        {:noreply, assign(socket, form: to_form(changeset))}
    end
  end

  def handle_event("delete", %{"id" => id}, socket) do
    with %User{} = user <- fetch_user(id),
         {:ok, _} <- Users.delete_user(scope(socket), user) do
      log_user_activity(socket, :delete, user)

      {:noreply,
       socket
       |> put_flash(
         :info,
         "User #{user.username} deleted. Their keys leave the hosts at the next sync."
       )
       |> reload_users()}
    else
      {:error, :out_of_scope} -> {:noreply, put_flash(socket, :error, bulk_error(:out_of_scope))}
      _ -> {:noreply, put_flash(socket, :error, "User not found.")}
    end
  end

  def handle_event("toggle_enabled", %{"id" => id}, socket) do
    with %User{} = user <- fetch_user(id),
         {:ok, updated} <- Users.update_user(scope(socket), user, %{enabled: !user.enabled}) do
      action = if updated.enabled, do: :enable, else: :disable
      log_user_activity(socket, action, updated)

      {:noreply,
       socket
       |> put_flash(:info, "User #{updated.username} #{action}d. #{toggle_effect(updated)}")
       |> reload_users()}
    else
      {:error, :out_of_scope} -> {:noreply, put_flash(socket, :error, bulk_error(:out_of_scope))}
      _ -> {:noreply, put_flash(socket, :error, "User not found.")}
    end
  end

  ## Events: selection

  def handle_event("toggle-select", %{"id" => id}, socket) do
    case parse_id(id) do
      nil -> {:noreply, socket}
      id -> toggle_select(socket, id)
    end
  end

  def handle_event("split-toggle-key", %{"id" => id}, socket) do
    case parse_id(id) do
      nil -> {:noreply, socket}
      id -> split_toggle_key(socket, id)
    end
  end

  def handle_event("toggle-select-all", _params, socket) do
    all = MapSet.new(socket.assigns.rows, & &1.id)

    selected =
      if MapSet.equal?(socket.assigns.selected, all), do: MapSet.new(), else: all

    {:noreply, assign(socket, :selected, selected)}
  end

  def handle_event("clear-selection", _params, socket) do
    {:noreply, assign(socket, :selected, MapSet.new())}
  end

  ## Events: split keys

  def handle_event("split-open", %{"id" => id}, socket) do
    user = fetch_user(id)

    cond do
      is_nil(user) ->
        {:noreply, put_flash(socket, :error, "User not found.")}

      not Users.writable?(scope(socket), user) ->
        {:noreply, put_flash(socket, :error, bulk_error(:out_of_scope))}

      true ->
        {:noreply,
         assign(socket, :splitting, %{
           user: user,
           keys: Users.list_keys(user_id: user.id),
           username: BulkOps.suggest_split_username(user.username, usernames(socket)),
           selected_keys: MapSet.new()
         })}
    end
  end

  def handle_event("split-change", %{"split" => %{"username" => username}}, socket) do
    {:noreply, assign(socket, :splitting, %{socket.assigns.splitting | username: username})}
  end

  def handle_event("split-save", _params, socket) do
    %{user: user, username: username, selected_keys: selected_keys} = socket.assigns.splitting

    case BulkOps.split_user(
           scope(socket),
           user,
           String.trim(username),
           MapSet.to_list(selected_keys),
           role_opts(socket)
         ) do
      {:ok, result} ->
        log_split(socket, user, result)

        {:noreply,
         socket
         |> assign(:splitting, nil)
         |> put_flash(:info, split_summary(result))
         |> reload_users()}

      {:error, reason} ->
        {:noreply, put_flash(socket, :error, bulk_error(reason))}
    end
  end

  ## Events: merge

  def handle_event("merge-open", _params, socket) do
    case selected_rows(socket) do
      rows when length(rows) < 2 ->
        {:noreply, put_flash(socket, :error, "Select at least two users to merge.")}

      rows ->
        first = hd(rows).user

        {:noreply,
         assign(socket, :merging, %{
           rows: rows,
           mode: "existing",
           target_id: first.id,
           username: BulkOps.suggest_merge_username(first.username, usernames(socket)),
           enabled: true,
           comment: ""
         })}
    end
  end

  def handle_event("merge-change", %{"merge" => params}, socket) do
    merging = %{
      socket.assigns.merging
      | mode: params["mode"] || "existing",
        target_id: parse_id(params["target_id"]) || socket.assigns.merging.target_id,
        username: params["username"] || socket.assigns.merging.username,
        enabled: params["enabled"] in [nil, "true"],
        comment: params["comment"] || ""
    }

    {:noreply, assign(socket, :merging, merging)}
  end

  def handle_event("merge-save", _params, socket) do
    merging = socket.assigns.merging
    users = Enum.map(merging.rows, & &1.user)

    case BulkOps.merge_users(
           scope(socket),
           users,
           merge_target(merging, users),
           role_opts(socket)
         ) do
      {:ok, result} ->
        log_merge(socket, result)

        {:noreply,
         socket
         |> assign(merging: nil, selected: MapSet.new())
         |> put_flash(:info, merge_summary(result))
         |> reload_users()}

      {:error, reason} ->
        {:noreply, put_flash(socket, :error, bulk_error(reason))}
    end
  end

  ## Events: bulk delete

  def handle_event("bulk-delete-open", _params, socket) do
    case selected_rows(socket) do
      [] -> {:noreply, put_flash(socket, :error, "Select at least one user to delete.")}
      _rows -> {:noreply, assign(socket, :bulk_deleting, true)}
    end
  end

  def handle_event("bulk-delete-confirm", _params, socket) do
    result =
      socket
      |> selected_rows()
      |> Enum.map(& &1.user)
      |> then(&BulkOps.bulk_delete(scope(socket), &1))

    Enum.each(result.deleted, &log_user_activity(socket, :delete, &1))

    socket =
      socket
      |> assign(bulk_deleting: false, selected: MapSet.new())
      |> put_flash(
        :info,
        "#{length(result.deleted)} user(s) deleted. Their keys leave the hosts at the next sync."
      )
      |> reload_users()

    socket =
      case result.failed do
        [] -> socket
        failed -> put_flash(socket, :error, "#{length(failed)} user(s) could not be deleted.")
      end

    {:noreply, socket}
  end

  defp selected_rows_from_assigns(%{rows: rows, selected: selected}) do
    Enum.filter(rows, &MapSet.member?(selected, &1.id))
  end

  ## Helpers

  defp toggle_effect(%User{enabled: true}), do: "Their keys reach the hosts at the next sync."
  defp toggle_effect(%User{enabled: false}), do: "Their keys leave the hosts at the next sync."

  # The SSH user catalog is readable in full; writes need a user whose
  # authorizations are all in the user's scope (ADR-0012 §3, `Users.writable?/2`).
  defp scope(socket), do: Ssm.Scope.of(socket.assigns.current_user)

  # keys meeting grants with admin-only options: admins only
  defp role_opts(socket),
    do: [role: socket.assigns.current_user.role, actor: socket.assigns.current_user.actor]

  # ids from client events: a positive 64-bit row id, anything else is "not found"
  @max_id 9_223_372_036_854_775_807
  defp parse_id(value) when is_binary(value) do
    case Integer.parse(value) do
      {id, ""} when id in 1..@max_id -> id
      _ -> nil
    end
  end

  defp parse_id(_value), do: nil

  defp fetch_user(id) do
    case parse_id(id) do
      nil -> nil
      id -> Users.get_user(id)
    end
  end

  defp toggle_select(socket, id) do
    selected =
      if MapSet.member?(socket.assigns.selected, id) do
        MapSet.delete(socket.assigns.selected, id)
      else
        MapSet.put(socket.assigns.selected, id)
      end

    {:noreply, assign(socket, :selected, selected)}
  end

  defp split_toggle_key(socket, id) do
    splitting = socket.assigns.splitting

    selected_keys =
      if MapSet.member?(splitting.selected_keys, id) do
        MapSet.delete(splitting.selected_keys, id)
      else
        MapSet.put(splitting.selected_keys, id)
      end

    {:noreply, assign(socket, :splitting, %{splitting | selected_keys: selected_keys})}
  end

  defp merge_target(%{mode: "existing", target_id: target_id}, users) do
    Enum.find(users, &(&1.id == target_id)) || hd(users)
  end

  defp merge_target(%{mode: "new"} = merging, _users) do
    %{
      username: String.trim(merging.username),
      enabled: merging.enabled,
      comment: presence(merging.comment)
    }
  end

  defp presence(value) do
    case String.trim(value) do
      "" -> nil
      trimmed -> trimmed
    end
  end

  defp split_summary(result) do
    "Created #{result.new_user.username} with #{result.moved_keys} key(s) " <>
      "and #{access_entries(result.copied_authorizations)} copied."
  end

  defp merge_summary(result) do
    "Merged #{length(result.deleted_users)} user(s) into #{result.target.username}: " <>
      "#{result.moved_keys} key(s) moved, #{access_entries(result.copied_authorizations)} " <>
      "copied, #{result.skipped_authorizations} duplicate(s) skipped."
  end

  defp bulk_error(:out_of_scope),
    do:
      "Read-only: this SSH user has access outside your scope (customers and host groups), " <>
        "so its keys and settings can only be changed by an account that sees all its hosts."

  defp bulk_error(:admin_only_options),
    do:
      "Only an admin may split or merge this SSH user: it holds key options only an " <>
        "admin may set (forwarding, environment, …)."

  defp bulk_error(:cert_authority),
    do: "A certificate authority cannot be split or merged."

  defp bulk_error(:no_keys_selected), do: "Select at least one key to move."
  defp bulk_error(:keys_not_owned), do: "Selected keys no longer belong to this user."
  defp bulk_error(:must_keep_one_key), do: "The original user must keep at least one key."
  defp bulk_error(:nothing_to_merge), do: "Select at least one other user to merge."

  defp bulk_error({:conflicting_options, pairs}) do
    places = Enum.map_join(pairs, ", ", fn {host, login} -> "#{login}@#{host}" end)

    "Not merged: the users have different key options for the same host and login " <>
      "(#{places}). Merging would give the other user's keys those options; make the " <>
      "options equal or remove one of the access entries first."
  end

  defp bulk_error({:user_not_found, username}),
    do: "User #{username} disappeared before the merge finished."

  defp bulk_error(%Ecto.Changeset{} = changeset) do
    case changeset.errors[:username] do
      {"has already been taken", _} -> "That username is already taken."
      {message, _} -> "Username #{message}."
      nil -> "Could not save — check the form fields."
    end
  end

  defp log_split(socket, user, result) do
    Activity.log(%{
      activity_type: "user",
      action: Actions.name(:split),
      target: result.new_user.username,
      actor_username: socket.assigns.current_user.actor,
      user_id: result.new_user.id,
      details: %{
        from: user.username,
        moved_keys: result.moved_keys,
        copied_authorizations: result.copied_authorizations
      }
    })
  end

  defp log_merge(socket, result) do
    Activity.log(%{
      activity_type: "user",
      action: Actions.name(:merge),
      target: result.target.username,
      actor_username: socket.assigns.current_user.actor,
      user_id: result.target.id,
      details: %{
        merged_users: Enum.join(result.deleted_users, ", "),
        moved_keys: result.moved_keys,
        copied_authorizations: result.copied_authorizations,
        skipped_authorizations: result.skipped_authorizations
      }
    })
  end

  # :delete does not reference the just-removed row (Ssm.Activity.Entries.user/4).
  defp log_user_activity(socket, action, user),
    do: Entries.user(action, user, socket.assigns.current_user.actor)

  ## Render

  @impl true
  def render(assigns) do
    ~H"""
    <Layouts.app
      flash={@flash}
      current_user={@current_user}
      pending_sync={@pending_sync}
      active={:users}
    >
      <.header>
        SSH users
        <:subtitle>
          Open a person or service to manage public keys. Choose their host logins in Access.
        </:subtitle>
        <:actions :if={@user_count > 0 || @q || @status}>
          <.button id="new-user" variant="primary" phx-click="new">
            <.icon name="hero-plus" class="size-4" /> New SSH user
          </.button>
        </:actions>
      </.header>

      <div
        :if={@user_count > 0 || @q || @status}
        class="flex flex-wrap items-center justify-between gap-3"
      >
        <.list_search
          id="users-search"
          q={@q}
          placeholder="Search user or comment"
          filters={[
            {"status", @status, [{"All", ""}, {"Enabled", "enabled"}, {"Disabled", "disabled"}]}
          ]}
        />

        <div :if={@user_count > 0} class="flex items-center gap-3">
          <span id="users-count" class="text-sm opacity-70" role="status">
            {@user_count} {if @user_count == 1, do: "SSH user", else: "SSH users"}
          </span>
          <.view_toggle id="users-view" view={@view} />
        </div>
      </div>
      <.empty_state :if={@user_count == 0} id="users-empty" icon="hero-users">
        <%= cond do %>
          <% @q || @status -> %>
            No matching SSH users.
          <% @current_user.role == "viewer" -> %>
            No SSH users yet.
          <% true -> %>
            Add your first SSH user, then add a public key to their profile.
        <% end %>
        <:action>
          <.button :if={@q || @status} patch={~p"/users"}>Clear filters</.button>
          <.button :if={!(@q || @status)} id="new-user" variant="primary" phx-click="new">
            <.icon name="hero-plus" class="size-4" /> New SSH user
          </.button>
        </:action>
      </.empty_state>

      <div
        :if={MapSet.size(@selected) > 0}
        id="bulk-toolbar"
        class="sticky bottom-2 z-20 flex flex-wrap items-center gap-2 rounded-box border border-base-300 bg-base-200 px-3 py-2 shadow-lg"
      >
        <span class="text-sm">{MapSet.size(@selected)} selected</span>
        <button
          id="bulk-merge"
          class="btn btn-sm"
          phx-click="merge-open"
          disabled={MapSet.size(@selected) < 2}
        >
          <.icon name="hero-arrows-pointing-in" class="size-4" /> Merge
        </button>
        <button id="bulk-delete" class="btn btn-sm btn-error" phx-click="bulk-delete-open">
          <.icon name="hero-trash" class="size-4" /> Delete ({MapSet.size(@selected)})
        </button>
        <button class="btn btn-ghost btn-sm" phx-click="clear-selection">Clear</button>
      </div>

      <ul
        :if={@view == "cards" and @user_count > 0}
        class="grid gap-2 sm:grid-cols-2 lg:grid-cols-3"
      >
        <li
          :for={row <- @rows}
          id={"user-card-#{row.id}"}
          class="rounded-box bg-base-200 px-4 py-3"
        >
          <div class="flex items-center gap-2">
            <input
              type="checkbox"
              id={"select-user-#{row.id}"}
              class="checkbox checkbox-sm flex-none"
              checked={MapSet.member?(@selected, row.id)}
              phx-click="toggle-select"
              phx-value-id={row.id}
              aria-label={"Select #{row.user.username}"}
            />
            <.user_link
              id={row.id}
              name={row.user.username}
              class="min-w-0 flex-1 truncate font-medium"
            />
            <span :if={row.user.kind == "ca"} class="badge badge-info badge-sm flex-none">CA</span>
            <span class={[
              "badge badge-sm flex-none",
              (row.user.enabled && "badge-success") || "badge-error"
            ]}>
              {if row.user.enabled, do: "enabled", else: "disabled"}
            </span>
          </div>
          <div class="mt-1 flex flex-wrap gap-x-3 text-xs opacity-70">
            <.link navigate={~p"/keys?user_id=#{row.id}"} class="link link-hover">
              {row.key_count} key(s)
            </.link>
            <.link navigate={~p"/access?user_id=#{row.id}"} class="link link-hover">
              {row.authorization_count} access entr{if row.authorization_count == 1,
                do: "y",
                else: "ies"}
            </.link>
            <.link navigate={~p"/grants?user_id=#{row.id}"} class="link link-hover">
              {row.grant_count} customer/group grant(s)
            </.link>
          </div>
          <p :if={row.user.comment} class="mt-1 truncate text-xs opacity-60">{row.user.comment}</p>
          <div class="mt-2 flex gap-1">
            <.user_actions row={row} />
          </div>
        </li>
      </ul>

      <div :if={@view == "list" and @user_count > 0} class="overflow-x-auto">
        <.table
          id="users"
          rows={@rows}
          sort={@sort}
          row_id={&"users-#{&1.id}"}
          row_item={&Function.identity/1}
        >
          <:col :let={row} label="">
            <input
              type="checkbox"
              id={"select-user-#{row.id}"}
              class="checkbox checkbox-sm align-middle"
              checked={MapSet.member?(@selected, row.id)}
              phx-click="toggle-select"
              phx-value-id={row.id}
              aria-label={"Select #{row.user.username}"}
            />
          </:col>
          <:col :let={row} label="Username" sort="username">
            <.user_link id={row.id} name={row.user.username} class="font-medium" />
            <span :if={row.user.kind == "ca"} class="badge badge-info badge-sm flex-none">CA</span>
            <p :if={row.user.comment} class="text-xs opacity-60">{row.user.comment}</p>
          </:col>
          <:col :let={row} label="Status" sort="status">
            <span class={["badge badge-sm", (row.user.enabled && "badge-success") || "badge-error"]}>
              {if row.user.enabled, do: "enabled", else: "disabled"}
            </span>
          </:col>
          <:col :let={row} label="SSH keys" sort="keys">
            <.link navigate={~p"/keys?user_id=#{row.user.id}"} class="link link-hover">
              {row.key_count}
            </.link>
          </:col>
          <:col :let={row} label="Access" sort="access">
            <.link navigate={~p"/access?user_id=#{row.user.id}"} class="link link-hover">
              {row.authorization_count}
            </.link>
          </:col>
          <:col :let={row} label="Grants" sort="grants">
            <.link
              id={"user-grants-#{row.user.id}"}
              navigate={~p"/grants?user_id=#{row.user.id}"}
              class="link link-hover"
              title="Grants per customer or host group"
              aria-label="Grants per customer or host group"
            >
              {row.grant_count}
            </.link>
          </:col>
          <:action :let={row}>
            <.user_actions row={row} align />
          </:action>
        </.table>
      </div>

      <div :if={@user_count > @page_size} class="flex items-center gap-3 text-sm">
        <span id="users-position" class="opacity-70">{length(@rows)} of {@user_count}</span>
        <.button :if={length(@rows) < @user_count} id="users-more" phx-click="load_more">
          Show {min(@page_size, @user_count - length(@rows))} more
        </.button>
      </div>

      <.modal :if={@form} id="user-modal" on_cancel={JS.push("cancel")}>
        <:title>{if @editing, do: "Edit SSH user", else: "New SSH user"}</:title>

        <.form for={@form} id="user-form" phx-change="validate" phx-submit="save" class="space-y-2">
          <.input field={@form[:username]} type="text" label="Username" required />
          <.input field={@form[:comment]} type="text" label="Comment" />
          <.input field={@form[:enabled]} type="checkbox" label="Enabled" />

          <div class="modal-action">
            <button type="button" class="btn btn-ghost" phx-click="cancel">Cancel</button>
            <button type="submit" class="btn btn-primary">
              {if @editing, do: "Save changes", else: "Create user"}
            </button>
          </div>
        </.form>
      </.modal>

      <.split_modal :if={@splitting} splitting={@splitting} />
      <.merge_modal :if={@merging} merging={@merging} />
      <.bulk_delete_modal :if={@bulk_deleting} rows={selected_rows_from_assigns(assigns)} />
    </Layouts.app>
    """
  end

  attr :row, :map, required: true
  attr :align, :boolean, default: false, doc: "table rows: keep each action in its column"

  defp user_actions(assigns) do
    ~H"""
    <button
      :if={@row.key_count > 1}
      id={"split-user-#{@row.id}"}
      class="btn btn-ghost btn-xs"
      phx-click="split-open"
      phx-value-id={@row.id}
      title="Split keys to a new user"
      aria-label="Split keys to a new user"
    >
      <.icon name="hero-scissors" class="size-4" />
    </button>
    <%!-- keeps the other actions in their columns when there is nothing to split --%>
    <span
      :if={@align and @row.key_count <= 1}
      class="btn btn-ghost btn-xs invisible"
      aria-hidden="true"
    >
      <.icon name="hero-scissors" class="size-4" />
    </span>
    <button
      id={"toggle-user-#{@row.id}"}
      class="btn btn-ghost btn-xs"
      phx-click="toggle_enabled"
      phx-value-id={@row.id}
      title={if @row.user.enabled, do: "Disable user", else: "Enable user"}
      aria-label={if @row.user.enabled, do: "Disable user", else: "Enable user"}
    >
      <.icon name={if @row.user.enabled, do: "hero-pause", else: "hero-play"} class="size-4" />
    </button>
    <button
      id={"edit-user-#{@row.id}"}
      class="btn btn-ghost btn-xs"
      phx-click="edit"
      phx-value-id={@row.id}
      title="Edit user"
      aria-label="Edit user"
    >
      <.icon name="hero-pencil-square" class="size-4" />
    </button>
    <button
      id={"delete-user-#{@row.id}"}
      class="btn btn-ghost btn-xs text-error"
      phx-click="delete"
      phx-value-id={@row.id}
      data-confirm={"Delete user #{@row.user.username}? Their keys and access entries go with them; the keys leave the hosts at the next sync."}
      title="Delete user"
      aria-label="Delete user"
    >
      <.icon name="hero-trash" class="size-4" />
    </button>
    """
  end

  attr :splitting, :map, required: true

  defp split_modal(assigns) do
    ~H"""
    <.modal id="split-modal" on_cancel={JS.push("cancel")}>
      <:title>Split keys from {@splitting.user.username}</:title>

      <p class="mb-2 text-sm opacity-70">
        Moves the selected keys to a new user and copies all of {@splitting.user.username}'s access entries to it. The original user keeps
        the unselected keys.
      </p>

      <form id="split-form" phx-change="split-change" phx-submit="split-save" class="space-y-2">
        <.input
          type="text"
          name="split[username]"
          value={@splitting.username}
          label="New username"
          required
        />

        <fieldset class="fieldset">
          <span class="label mb-1">
            Keys to move ({MapSet.size(@splitting.selected_keys)} of {length(@splitting.keys)} selected)
          </span>
          <label
            :for={key <- @splitting.keys}
            class="flex cursor-pointer items-center gap-2 rounded px-1 py-0.5 hover:bg-base-200"
          >
            <input
              type="checkbox"
              id={"split-key-#{key.id}"}
              class="checkbox checkbox-sm"
              checked={MapSet.member?(@splitting.selected_keys, key.id)}
              phx-click="split-toggle-key"
              phx-value-id={key.id}
            />
            <span class="text-sm">{key.name || key.key_type}</span>
            <span class="badge badge-ghost badge-xs font-mono">{key.key_type}</span>
          </label>
        </fieldset>

        <p
          :if={MapSet.size(@splitting.selected_keys) >= length(@splitting.keys)}
          class="text-xs text-warning"
        >
          The original user must keep at least one key.
        </p>

        <div class="modal-action">
          <button type="button" class="btn btn-ghost" phx-click="cancel">Cancel</button>
          <button type="submit" class="btn btn-primary">Split</button>
        </div>
      </form>
    </.modal>
    """
  end

  attr :merging, :map, required: true

  defp merge_modal(assigns) do
    assigns = assign(assigns, :preview, merge_preview(assigns.merging))

    ~H"""
    <.modal id="merge-modal" on_cancel={JS.push("cancel")}>
      <:title>Merge {length(@merging.rows)} SSH users</:title>

      <ul id="merge-preview" class="mb-3 space-y-1 rounded-box bg-base-200 p-3 text-sm">
        <li>
          Deletes {count(length(@preview.deleted), "SSH user")}: {Enum.join(@preview.deleted, ", ")}
        </li>
        <li>Moves {count(@preview.keys, "key")} to {@preview.target}</li>
        <li>
          Copies up to {count(@preview.entries, "access entry", "access entries")} to {@preview.target}
          <span class="opacity-70">
            (what {@preview.target} already has, and access that comes from grants, is skipped)
          </span>
        </li>
        <li :if={@preview.grants > 0} id="merge-lost-grants" class="font-medium text-warning">
          Drops {count(@preview.grants, "customer/group grant")} of the deleted users —
          create them again for {@preview.target} if they are still needed
        </li>
      </ul>

      <form id="merge-form" phx-change="merge-change" phx-submit="merge-save" class="space-y-2">
        <div class="flex gap-4">
          <label class="flex cursor-pointer items-center gap-2 text-sm">
            <input
              type="radio"
              name="merge[mode]"
              value="existing"
              class="radio radio-sm"
              checked={@merging.mode == "existing"}
            /> Into an existing user
          </label>
          <label class="flex cursor-pointer items-center gap-2 text-sm">
            <input
              type="radio"
              name="merge[mode]"
              value="new"
              class="radio radio-sm"
              checked={@merging.mode == "new"}
            /> Into a new user
          </label>
        </div>

        <.input
          :if={@merging.mode == "existing"}
          type="select"
          id="merge-target"
          searchable
          name="merge[target_id]"
          value={@merging.target_id}
          label="Target user"
          options={Enum.map(@merging.rows, &{&1.user.username, &1.user.id})}
        />

        <%= if @merging.mode == "new" do %>
          <.input
            type="text"
            name="merge[username]"
            value={@merging.username}
            label="New username"
            required
          />
          <.input type="text" name="merge[comment]" value={@merging.comment} label="Comment" />
          <.input type="checkbox" name="merge[enabled]" checked={@merging.enabled} label="Enabled" />
        <% end %>

        <div class="modal-action">
          <button type="button" class="btn btn-ghost" phx-click="cancel">Cancel</button>
          <button type="submit" class="btn btn-primary">Merge</button>
        </div>
      </form>
    </.modal>
    """
  end

  # What a merge does with the selected rows: the sources are deleted, their
  # keys move, their manual access entries are copied (at most), their grants
  # go with them (FK cascade, Ssm.Users.BulkOps.merge_users/2).
  defp merge_preview(%{mode: mode, rows: rows} = merging) do
    {target, sources} =
      case mode do
        "new" ->
          {(merging.username in [nil, ""] && "the new user") || merging.username, rows}

        _existing ->
          {target_rows, sources} = Enum.split_with(rows, &(&1.user.id == merging.target_id))
          {target_name(target_rows), sources}
      end

    sum = fn field -> sources |> Enum.map(&Map.get(&1, field, 0)) |> Enum.sum() end

    %{
      target: target,
      deleted: Enum.map(sources, & &1.user.username),
      keys: sum.(:key_count),
      entries: sum.(:authorization_count),
      grants: sum.(:grant_count)
    }
  end

  defp target_name([row | _]), do: row.user.username
  defp target_name([]), do: "the target"

  defp count(n, singular, plural \\ nil)
  defp count(1, singular, _plural), do: "1 #{singular}"
  defp count(n, singular, plural), do: "#{n} #{plural || singular <> "s"}"

  attr :rows, :list, required: true

  defp bulk_delete_modal(assigns) do
    assigns =
      assign(assigns,
        key_total: assigns.rows |> Enum.map(& &1.key_count) |> Enum.sum(),
        auth_total: assigns.rows |> Enum.map(& &1.authorization_count) |> Enum.sum()
      )

    ~H"""
    <.modal id="bulk-delete-modal" on_cancel={JS.push("cancel")}>
      <:title>Delete {length(@rows)} users</:title>

      <p class="mb-2 text-sm">
        This permanently removes <strong>{length(@rows)} user(s)</strong>, <strong>{@key_total} SSH key(s)</strong>, and <strong>{access_entries(@auth_total)}</strong>.
      </p>

      <ul class="mb-2 max-h-40 list-inside list-disc overflow-auto text-sm opacity-80">
        <li :for={row <- @rows}>
          {row.user.username} — {row.key_count} key(s), {access_entries(row.authorization_count)}
        </li>
      </ul>

      <div class="modal-action">
        <button type="button" class="btn btn-ghost" phx-click="cancel">Cancel</button>
        <button id="bulk-delete-confirm" class="btn btn-error" phx-click="bulk-delete-confirm">
          Delete all
        </button>
      </div>
    </.modal>
    """
  end
end
