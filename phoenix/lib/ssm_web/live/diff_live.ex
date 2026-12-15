defmodule SsmWeb.DiffLive do
  @moduledoc """
  Unified Hosts workspace. HostList owns filtering, creation and connection tests.
  This LiveView owns key checks, sync and host details, including per-host comparison of the DB's expected authorized_keys
  against what is on the host. Disabled hosts are marked and never touched
  (non-negotiable rule #4); readonly logins surface as badges. A host-wide
  readonly marker stops a sync before any write; a login's own
  `user_readonly` skips only that login, the others are written and the
  sync reports as failed naming the skipped logins (a partial sync,
  `Ssm.Diffs.sync_host/2`). Syncs run in `Ssm.Diffs.SyncRunner`, unlinked
  from the page, which audit-logs every outcome (`Ssm.Diffs.SyncAudit`) even
  when the page is closed mid-sync and refuses a host that is already
  syncing.

  Unauthorized keys found on a host can be legitimized in place (database
  writes only, the host itself is untouched until the next sync): a key
  belonging to a known user gets an "Allow" button that grants that user the
  login; an unknown key can be assigned to a user, which also grants the
  login if missing.

  Only the "Sync" buttons write to a host, and each asks first with what the
  write adds and removes (`SsmWeb.SyncConfirm`). Every other action here (Allow,
  Add key, Remove <user>) changes the database and reloads the diff; the
  host follows at the next sync.
  """

  use SsmWeb, :live_view

  alias Ssm.Activity
  alias Ssm.Activity.Actions
  alias Ssm.Authorizations
  alias Ssm.Diffs
  alias Ssm.Diffs.HostCheck
  alias Ssm.Diffs.HostChecks
  alias Ssm.Diffs.HostDiff
  alias Ssm.Diffs.StatusCache
  alias Ssm.Diffs.SyncCheck
  alias Ssm.Diffs.SyncRunner
  alias SsmWeb.SyncProgress
  alias Ssm.Hosts
  alias Ssm.Hosts.Host
  alias Ssm.Hosts.ManagedLogins
  alias Ssm.HostStatus
  alias Ssm.Users
  alias Ssm.Users.KeyAssignment
  alias Ssm.Users.KeyParser
  alias Ssm.Users.UserKey
  alias SsmWeb.AddAccessDialog
  alias SsmWeb.ErrorText
  alias SsmWeb.HostForm
  alias SsmWeb.HostKeyDialog
  alias SsmWeb.Layouts
  alias SsmWeb.StatusText
  alias SsmWeb.SyncConfirm

  alias SsmWeb.HostList

  # Opening the page never opens an SSH connection: every host shows its last
  # known result (`Ssm.HostStatus.derive/3`: this node's status cache, else
  # the stored check in `host_checks`); `:loading` while a check runs. Hosts are read only on an explicit action: "Check" on a
  # row, "Check all" (asks first), or the detail view of one selected host.
  @impl true
  # Only hosts in the user's scope (ADR-0012) are listed, and every action
  # picks its host from that list: an out-of-scope id acts as a missing one.
  def mount(_params, _session, socket) do
    scope = scope(socket)
    hosts = Hosts.list_hosts(scope)
    cached = StatusCache.all()
    checks = HostChecks.stored(scope)

    statuses = Map.new(hosts, &{&1.id, HostStatus.derive(&1, cached[&1.id], checks[&1.id])})

    socket =
      socket
      |> assign(page_title: "Hosts")
      |> assign(hosts: hosts, statuses: statuses, checks: checks, syncing: false)
      |> assign(sync_progress: nil)
      |> assign(detail: nil, detail_error: nil, detail_loading: false)
      |> assign(key_owners: %{}, host_auths: %{}, keyfiles: %{}, unknown_key: nil)
      |> assign(remove_user: nil, host_key: nil, host_key_busy: false)
      |> assign(host_form: nil, managed: nil, add_access: nil)
      |> HostList.init()
      |> SsmWeb.PostureCheckAll.init()

    {:ok, socket}
  end

  # Viewers get what is already known; anything that would open an SSH
  # connection to a host is for operators and admins.
  defp read_only?(socket), do: socket.assigns.current_user.role == "viewer"

  # the stored login posture and its rating with the host's acknowledgements
  # (both in the assign, so an acknowledgement change re-renders the section)
  defp posture_of(_socket, nil), do: nil

  defp posture_of(socket, host_id) do
    row = Ssm.Posture.get(Ssm.Scope.of(socket.assigns.current_user), host_id)
    %{row: row, rated: Ssm.Posture.rated(row)}
  end

  defp save_ack(scope, host_id, _login, "all", comment, actor) do
    with {:ok, count} <- Ssm.Posture.ack_all(scope, host_id, comment, actor) do
      {:ok,
       "Acknowledged #{count} #{if count == 1, do: "finding", else: "findings"}: " <>
         "each counts again when it changes."}
    end
  end

  defp save_ack(scope, host_id, login, check, comment, actor) do
    with {:ok, _ack} <- Ssm.Posture.ack(scope, host_id, login, check, comment, actor) do
      {:ok, "Acknowledged: it no longer counts until the finding changes."}
    end
  end

  defp ack_error(:no_finding), do: "Nothing to acknowledge: the finding is gone."
  defp ack_error(_not_found), do: "This finding no longer exists. Check the host again."

  @impl true
  def handle_params(params, _uri, socket) do
    selected = if socket.assigns.live_action == :diff, do: fresh_host(socket, params["host_id"])
    tab = host_tab(selected, params["tab"])

    if same_host?(socket, selected) do
      {:noreply, show_tab(socket, tab)}
    else
      {:noreply, open_host(socket, params, selected, tab)}
    end
  end

  # the host page's tabs: "SSH keys" (the live diff, read over SSH) and
  # "Login security" (stored posture, no SSH read on opening it); a disabled
  # host has only the first
  defp host_tab(%Host{disabled: false}, "security"), do: :security
  defp host_tab(_host, _tab), do: :keys

  defp same_host?(%{assigns: %{selected: %Host{id: id}}}, %Host{id: id}), do: true
  defp same_host?(_socket, _selected), do: false

  # switching tabs keeps what was read; the keys are read the first time
  # their tab opens
  defp show_tab(socket, tab) do
    socket = assign(socket, :tab, tab)
    %{selected: host, detail: detail, detail_loading: loading} = socket.assigns

    if tab == :keys and is_nil(detail) and !loading and !read_only?(socket) and connected?(socket),
      do: start_detail_async(socket, host),
      else: socket
  end

  defp open_host(socket, params, selected, tab) do
    socket = if selected, do: socket, else: HostList.params(socket, params)

    socket =
      assign(socket,
        selected: selected,
        tab: tab,
        posture: posture_of(socket, selected && selected.id),
        posture_checking: false,
        posture_ack: nil,
        detail: nil,
        detail_error: nil
      )

    cond do
      selected && read_only?(socket) ->
        assign(socket, :detail_error, "Live diffs need an operator account (read-only access).")

      (connected?(socket) and selected) && !selected.disabled && tab == :keys ->
        start_detail_async(socket, selected)

      true ->
        socket
    end
  end

  ## Async work

  # Each host's result streams back the moment it is known (`{:host_status,
  # id, status}` messages) instead of one all-or-nothing batch — with dozens
  # of hosts and a 120s timeout on dead ones, a single batch kept every badge
  # on "checking…" for minutes.
  # Every result is stored as the host's check (`HostChecks.check_host/2`), so
  # the page shows it again after a reload without a new SSH connection.
  defp start_statuses_async(socket, hosts) do
    ids = Enum.map(hosts, & &1.id)
    parent = self()

    concurrency = check_concurrency()

    start_async(socket, {:statuses, ids}, fn ->
      owners = HostChecks.owners()

      ids
      |> Task.async_stream(
        fn id -> send(parent, {:host_check, id, check(id, owners)}) end,
        max_concurrency: concurrency,
        ordered: false,
        timeout: :infinity
      )
      |> Stream.run()
    end)
  end

  defp check(id, owners) do
    HostChecks.check_host(id, owners: owners)
  rescue
    e -> {:error, {:crashed, Exception.message(e)}}
  end

  # SSH_CONCURRENCY (default 32) — how many hosts are checked in parallel.
  defp check_concurrency do
    Application.get_env(:ssm, :ssh, [])
    |> Keyword.get(:check_concurrency, 32)
  end

  defp start_detail_async(socket, %Host{id: id}) do
    socket
    |> assign(:detail_loading, true)
    |> start_async(:detail, fn -> Diffs.host_diff(id) end)
  end

  defp summarize(%HostDiff{} = diff), do: HostStatus.from_sync_status(SyncCheck.status(diff))

  # the "Connect" checklist replaces the error alerts while it shows
  defp setup?(%Host{disabled: true}, _statuses), do: false
  defp setup?(host, statuses), do: SsmWeb.HostSetup.needed?(host, statuses[host.id])

  # the host key entry's hint: changed, not pinned, not confirmed by a connection yet
  defp host_key_hint({:host_key_changed, _}, _host), do: {"changed", "badge-error"}

  defp host_key_hint(_status, host) do
    case Ssm.Hosts.PinState.of(host) do
      :unpinned -> {"not pinned", "badge-warning"}
      :preseeded -> {"unconfirmed", "badge-ghost"}
      :confirmed -> nil
    end
  end

  # A login whose home does not exist on the host (an inactive HA node, an
  # unmounted pool) has nothing to compare; the page puts it aside.
  defp available_logins(nil), do: []
  defp available_logins(diff), do: Enum.reject(diff.logins, &home_missing?/1)

  defp unavailable_logins(nil), do: []
  defp unavailable_logins(diff), do: Enum.filter(diff.logins, &home_missing?/1)

  defp home_missing?(login), do: login.home_state == "home_missing"

  defp host_read_error(%HostDiff{read_error: error}), do: error
  defp host_read_error(_detail), do: nil

  defp unavailable_summary([_one] = logins),
    do: unavailable_summary(logins, "login without its home")

  defp unavailable_summary(logins), do: unavailable_summary(logins, "logins without their home")

  defp unavailable_summary(logins, noun) do
    "#{length(logins)} #{noun} on this host (not mounted? inactive HA node?): " <>
      Enum.map_join(logins, ", ", & &1.login) <> " - nothing to compare, a sync skips them"
  end

  # the page shows root first, then admin (root's name on some appliances),
  # then the rest by name; Ssm.Diffs keeps its plain name order (API, sync)
  defp display_order(logins), do: Enum.sort_by(logins, &{login_rank(&1.login), &1.login})

  defp login_rank("root"), do: 0
  defp login_rank("admin"), do: 1
  defp login_rank(_login), do: 2

  @impl true
  def handle_async(name, result, socket)
      when name in [:refresh_all, :pin_host_keys, :test_connection],
      do: HostList.handle_async(name, result, socket)

  # Overlapping row checks must finish independently. If a worker exits
  # without a result, clear its busy state and offer a retry.
  def handle_async({:statuses, ids}, result, socket) do
    pending = Enum.filter(ids, &(socket.assigns.statuses[&1] == :loading))

    socket =
      update(socket, :statuses, fn statuses ->
        Enum.reduce(pending, statuses, &Map.put(&2, &1, :unchecked))
      end)

    socket = HostList.refresh_pending(socket)

    case result do
      {:exit, reason} ->
        {:noreply, put_flash(socket, :error, ErrorText.crashed("The status check", reason))}

      {:ok, _} when pending != [] ->
        {:noreply,
         put_flash(socket, :error, "Some checks did not finish. Check those hosts again.")}

      {:ok, _} ->
        {:noreply, socket}
    end
  end

  def handle_async(:detail, {:ok, result}, socket) do
    socket = assign(socket, :detail_loading, false)

    case result do
      {:ok, %HostDiff{} = diff} ->
        statuses = Map.put(socket.assigns.statuses, diff.host_id, summarize(diff))
        # key base64 -> %UserKey{user: …}: who owns a line (links, Allow)
        owners = Map.new(Users.list_keys(), &{&1.key_base64, &1})

        # the explicit read of this host is stored as its check
        checks =
          case HostChecks.record(diff.host_id, diff) do
            {:ok, check} -> Map.put(socket.assigns.checks, diff.host_id, check)
            {:error, _} -> socket.assigns.checks
          end

        {:noreply,
         assign(socket,
           detail: %{diff | logins: display_order(diff.logins)},
           detail_error: nil,
           statuses: statuses,
           checks: checks,
           key_owners: owners,
           host_auths: host_auths(socket, diff),
           keyfiles: keyfiles(socket, diff)
         )}

      {:error, reason} ->
        {:noreply, assign(socket, detail: nil, detail_error: format_reason(reason))}
    end
  end

  def handle_async(:detail, {:exit, {:shutdown, :cancel}}, socket), do: {:noreply, socket}

  def handle_async(:detail, {:exit, reason}, socket) do
    {:noreply,
     socket
     |> assign(detail_loading: false, detail_error: ErrorText.crashed("Reading the host", reason))}
  end

  def handle_async(:forget_login, {:ok, {host, login, result}}, socket) do
    socket = update(socket, :managed, &(&1 && %{&1 | busy: false}))

    case result do
      {:ok, _} ->
        {:noreply,
         socket
         |> put_flash(:info, "Forgot login #{login} on #{host.name}.")
         |> assign(:managed, HostForm.managed(host))}

      {:error, reason} ->
        {:noreply,
         put_flash(socket, :error, "Login #{login} kept: #{HostForm.forget_error(reason)}")}
    end
  end

  def handle_async(:forget_login, {:exit, reason}, socket) do
    {:noreply,
     socket
     |> update(:managed, &(&1 && %{&1 | busy: false}))
     |> put_flash(:error, ErrorText.crashed("Forgetting the login", reason))}
  end

  # host key dialog: the probe, the pin and the accept run here; the state
  # transitions are SsmWeb.HostKeyDialog's
  def handle_async(:host_key_probe, {:ok, result}, socket),
    do: {:noreply, update_host_key(socket, &HostKeyDialog.after_probe(&1, key_text(result)))}

  def handle_async(:host_key_pin, {:ok, result}, socket),
    do:
      {:noreply,
       finish_host_key(socket, HostKeyDialog.after_pin(socket.assigns.host_key, key_text(result)))}

  def handle_async(:host_key_accept, {:ok, result}, socket) do
    case HostKeyDialog.after_accept(socket.assigns.host_key, key_text(result)) do
      {:done, _message} = done ->
        socket = finish_host_key(socket, done)
        host = fresh_selected(socket)
        {:noreply, if(host, do: start_detail_async(socket, host), else: socket)}

      dialog ->
        {:noreply, finish_host_key(socket, dialog)}
    end
  end

  def handle_async(name, {:exit, reason}, socket)
      when name in [:host_key_probe, :host_key_pin, :host_key_accept] do
    text = ErrorText.crashed("Asking the host for its key", reason)
    {:noreply, update_host_key(socket, &%{&1 | state: {:error, text}})}
  end

  def handle_async(:posture, {:ok, {id, result}}, socket) do
    socket = assign(socket, :posture_checking, false)

    case {socket.assigns.selected, result} do
      {%Host{id: ^id}, {:ok, _row}} ->
        {:noreply, assign(socket, :posture, posture_of(socket, id))}

      {_selected, {:error, :disabled}} ->
        {:noreply, put_flash(socket, :error, "The host is disabled: ssm does not connect to it.")}

      _other ->
        {:noreply, socket}
    end
  end

  def handle_async(:posture, {:exit, reason}, socket) do
    {:noreply,
     socket
     |> assign(:posture_checking, false)
     |> put_flash(:error, ErrorText.crashed("Checking login security", reason))}
  end

  # "Check login security" of all hosts; a host opened meanwhile shows its new read
  def handle_async(:posture_check_all, result, socket) do
    socket = SsmWeb.PostureCheckAll.finish(socket, result)

    if host = socket.assigns.selected do
      {:noreply, assign(socket, :posture, posture_of(socket, host.id))}
    else
      {:noreply, socket |> HostList.load_metadata() |> HostList.refilter()}
    end
  end

  def handle_async(:remove_login, {:ok, {host, login, result}}, socket) do
    socket =
      case result do
        {:ok, _} ->
          put_flash(socket, :info, "Removed login #{login} from #{host.name}.")

        {:error, reason} ->
          put_flash(
            socket,
            :error,
            "Access of #{login} removed, but ssm still manages the login: " <>
              ErrorText.reason(reason)
          )
      end

    {:noreply, refresh_detail(socket)}
  end

  def handle_async(:remove_login, {:exit, reason}, socket) do
    {:noreply, put_flash(socket, :error, ErrorText.crashed("Removing the login", reason))}
  end

  # the runner (Ssm.Diffs.SyncRunner) has audited the outcome already
  def handle_async(:sync, {:ok, {host, run}}, socket) do
    socket = assign(socket, :syncing, false)

    case sync_outcome(run) do
      :busy ->
        {:noreply, put_flash(socket, :error, already_running(host))}

      {:ok, synced} ->
        keys = synced |> Enum.map(& &1.written_keys) |> Enum.sum()

        socket =
          socket
          |> put_flash(
            :info,
            "Synced #{host.name}: #{length(synced)} logins, #{keys} keys written."
          )
          |> refresh_after_sync(host)

        {:noreply, socket}

      {:error, reason} ->
        if Ssm.Diffs.partial_sync?(reason) do
          {:noreply,
           socket
           |> put_flash(
             :warning,
             "Sync of #{host.name} partly done: #{format_reason(reason)}"
           )
           |> refresh_after_sync(host)}
        else
          {:noreply,
           put_flash(socket, :error, "Sync of #{host.name} failed: #{format_reason(reason)}")}
        end
    end
  end

  def handle_async(:sync, {:exit, reason}, socket) do
    {:noreply,
     socket
     |> assign(:syncing, false)
     |> put_flash(:error, ErrorText.crashed("Sync", reason))}
  end

  def handle_async(:sync_all, {:ok, {:error, reason}}, socket) do
    {:noreply,
     socket
     |> sync_all_ended()
     |> put_flash(:error, ErrorText.crashed("Sync all", reason))}
  end

  def handle_async(:sync_all, {:ok, {:ok, %{results: results, busy: busy}}}, socket) do
    socket = sync_all_ended(socket)

    ok = Enum.count(results, fn {_host, result} -> match?({:ok, _}, result) end)
    failed = length(results) - ok

    # re-check only the hosts that were synced, not the whole fleet
    hosts = Enum.map(results, fn {host, _result} -> host end)

    message =
      if failed == 0 do
        "Sync all done: #{ok} hosts synced."
      else
        failed_names =
          for {host, result} <- results, not match?({:ok, _}, result), do: host.name

        "Sync all done: #{ok} synced, #{failed} failed: #{SsmWeb.Names.short_list(failed_names)}. " <>
          "Each failure is in Activity."
      end

    message = if busy == [], do: message, else: message <> " #{length(busy)} already running."

    kind = if failed == 0, do: :info, else: :error

    {:noreply,
     socket
     |> put_flash(kind, message)
     |> start_statuses_async(hosts)}
  end

  def handle_async(:sync_all, {:exit, reason}, socket) do
    {:noreply,
     socket
     |> sync_all_ended()
     |> put_flash(:error, ErrorText.crashed("Sync all", reason))}
  end

  defp sync_all_ended(socket), do: assign(socket, syncing: false, sync_progress: nil)

  @impl true
  # "Sync all" progress from Ssm.Diffs.SyncRunner; late messages after the run are dropped
  def handle_info({SyncRunner, :progress, event}, %{assigns: %{sync_progress: %{} = p}} = socket),
    do: {:noreply, assign(socket, :sync_progress, SyncProgress.step(p, event))}

  def handle_info({SyncRunner, :progress, _event}, socket), do: {:noreply, socket}

  def handle_info({:refresh_result, _, _} = message, socket),
    do: HostList.handle_info(message, socket)

  def handle_info(:refilter, socket), do: HostList.handle_info(:refilter, socket)

  def handle_info(:posture_result, socket),
    do: {:noreply, SsmWeb.PostureCheckAll.progress(socket)}

  def handle_info({:host_check, host_id, {:ok, %HostCheck{} = check}}, socket) do
    {:noreply,
     socket
     |> HostList.checked(host_id)
     |> update(:checks, &Map.put(&1, host_id, check))
     |> update(:statuses, &Map.put(&1, host_id, HostStatus.from_check(check)))}
  end

  def handle_info({:host_check, host_id, {:error, :disabled}}, socket) do
    {:noreply,
     socket
     |> HostList.checked(host_id)
     |> update(:checks, &Map.delete(&1, host_id))
     |> update(:statuses, &Map.put(&1, host_id, :disabled))}
  end

  def handle_info({:host_check, host_id, {:error, reason}}, socket) do
    status = HostStatus.from_error(format_reason(reason))

    {:noreply,
     socket |> HostList.checked(host_id) |> update(:statuses, &Map.put(&1, host_id, status))}
  end

  defp refresh_after_sync(socket, host) do
    if socket.assigns.selected && socket.assigns.selected.id == host.id do
      start_detail_async(socket, host)
    else
      start_statuses_async(socket, [host])
    end
  end

  ## Events

  @impl true
  def handle_event("select", %{"id" => id}, socket) do
    {:noreply, push_navigate(socket, to: ~p"/diff?host_id=#{id}")}
  end

  def handle_event("deselect", _params, socket) do
    {:noreply, push_navigate(socket, to: ~p"/hosts")}
  end

  # stop waiting for a slow host; the read itself is time-bounded on the host
  def handle_event("cancel-read", _params, socket) do
    {:noreply,
     socket
     |> cancel_async(:detail)
     |> assign(detail_loading: false, detail_error: "Reading the host was cancelled.")}
  end

  # Edit, enable/disable and managed logins of the selected host, as on the
  # hosts page (SsmWeb.HostForm); the host is re-read through the scope.
  def handle_event("host-edit-open", _params, socket) do
    with %Host{} = host <- fresh_selected(socket),
         false <- read_only?(socket),
         {:ok, edit} <- HostForm.edit(scope(socket), host) do
      {:noreply, assign(socket, :host_form, edit)}
    else
      {:error, text} -> {:noreply, put_flash(socket, :error, text)}
      _ -> {:noreply, socket}
    end
  end

  def handle_event(
        "host-validate",
        %{"host" => params},
        %{assigns: %{host_form: %{} = f}} = socket
      ),
      do:
        {:noreply, assign(socket, :host_form, %{f | form: HostForm.validate(f.editing, params)})}

  def handle_event("host-save", %{"host" => params}, %{assigns: %{host_form: %{} = f}} = socket) do
    case fresh_host(socket, f.editing.id) do
      %Host{} = host -> {:noreply, save_host(socket, host, params)}
      nil -> {:noreply, socket |> assign(:host_form, nil) |> put_flash(:error, "Host not found.")}
    end
  end

  def handle_event("host-cancel", _params, socket),
    do: {:noreply, assign(socket, :host_form, nil)}

  def handle_event("host-toggle", _params, socket) do
    with %Host{} = host <- fresh_selected(socket),
         false <- read_only?(socket),
         {:ok, updated, action} <- HostForm.toggle_disabled(scope(socket), host, actor(socket)) do
      {:noreply,
       socket
       |> put_flash(:info, "Host #{updated.name} #{action}d.")
       |> host_changed(host, updated)}
    else
      {:error, reason} -> {:noreply, put_flash(socket, :error, HostForm.error_text(reason))}
      _ -> {:noreply, socket}
    end
  end

  def handle_event("host-delete", _params, socket) do
    with %Host{} = host <- fresh_selected(socket),
         false <- read_only?(socket),
         {:ok, _} <- Hosts.delete_host(scope(socket), host) do
      Ssm.Activity.Entries.host(:delete, host, actor(socket))

      {:noreply,
       socket
       |> put_flash(:info, "Host #{host.name} deleted.")
       |> push_navigate(to: ~p"/hosts")}
    else
      {:error, reason} -> {:noreply, put_flash(socket, :error, HostForm.delete_error(reason))}
      _ -> {:noreply, socket}
    end
  end

  def handle_event("managed-logins-open", _params, socket) do
    case fresh_selected(socket) do
      %Host{} = host ->
        if admin?(socket),
          do: {:noreply, assign(socket, :managed, HostForm.managed(host))},
          else: {:noreply, socket}

      nil ->
        {:noreply, socket}
    end
  end

  def handle_event("managed-logins-close", _params, socket),
    do: {:noreply, assign(socket, :managed, nil)}

  def handle_event("forget-login", %{"host-id" => id, "login" => login}, socket)
      when is_binary(login) do
    case fresh_host(socket, id) do
      %Host{} = host ->
        if admin?(socket),
          do: {:noreply, start_forget_login(socket, host, login)},
          else: {:noreply, socket}

      nil ->
        {:noreply, put_flash(socket, :error, "Host not found.")}
    end
  end

  def handle_event("host-key-open", _params, socket) do
    case fresh_selected(socket) do
      %Host{disabled: false} = host ->
        if admin?(socket), do: {:noreply, open_host_key(socket, host)}, else: {:noreply, socket}

      _ ->
        {:noreply, socket}
    end
  end

  def handle_event("host-key-pin", _params, socket) do
    case host_key_host(socket) do
      nil ->
        {:noreply, socket}

      host ->
        actor = socket.assigns.current_user.actor

        {:noreply,
         socket
         |> assign(:host_key_busy, true)
         |> start_async(:host_key_pin, fn -> Hosts.pin_host_key(host, actor: actor) end)}
    end
  end

  def handle_event("host-key-accept", _params, socket) do
    with %Host{} = host <- host_key_host(socket),
         {:changed, offered} <- socket.assigns.host_key.state do
      actor = socket.assigns.current_user.actor
      fingerprint = offered.fingerprint

      {:noreply,
       socket
       |> assign(:host_key_busy, true)
       |> start_async(:host_key_accept, fn ->
         Hosts.accept_host_key(host, fingerprint, actor: actor)
       end)}
    else
      _ -> {:noreply, socket}
    end
  end

  def handle_event("host-key-close", _params, socket),
    do:
      {:noreply,
       socket |> cancel_async(:host_key_probe) |> assign(host_key: nil, host_key_busy: false)}

  # Login security (Ssm.Posture): read the host again, read only
  def handle_event("posture-check", _params, socket) do
    case {fresh_selected(socket), read_only?(socket)} do
      {%Host{disabled: false, id: id}, false} ->
        {:noreply,
         socket
         |> assign(:posture_checking, true)
         |> start_async(:posture, fn -> {id, Ssm.Posture.check_host(id)} end)}

      _other ->
        {:noreply, socket}
    end
  end

  # acknowledge a login security finding (Ssm.Posture.ack/6): a comment, then save
  def handle_event("posture-ack-open", %{"login" => login, "check" => check}, socket) do
    form = to_form(%{"comment" => ""}, as: :ack)
    {:noreply, assign(socket, :posture_ack, %{login: login, check: check, form: form})}
  end

  # one comment for every open finding of the host (Ssm.Posture.ack_all/4)
  def handle_event("posture-ack-all-open", _params, socket) do
    form = to_form(%{"comment" => ""}, as: :ack)
    {:noreply, assign(socket, :posture_ack, %{login: nil, check: "all", form: form})}
  end

  def handle_event("posture-ack-cancel", _params, socket),
    do: {:noreply, assign(socket, :posture_ack, nil)}

  def handle_event("posture-ack-save", %{"ack" => %{"comment" => comment}}, socket) do
    with %{login: login, check: check} <- socket.assigns.posture_ack,
         %Host{id: id} <- fresh_selected(socket) do
      user = socket.assigns.current_user
      scope = Ssm.Scope.of(user)

      case save_ack(scope, id, login, check, comment, user.actor) do
        {:ok, message} ->
          {:noreply,
           socket
           |> assign(posture_ack: nil, posture: posture_of(socket, id))
           |> put_flash(:info, message)}

        {:error, %Ecto.Changeset{} = changeset} ->
          form = to_form(changeset |> Map.put(:action, :insert), as: :ack)
          {:noreply, update(socket, :posture_ack, &%{&1 | form: form})}

        {:error, reason} ->
          {:noreply,
           socket
           |> assign(posture_ack: nil, posture: posture_of(socket, id))
           |> put_flash(:error, ack_error(reason))}
      end
    else
      _none -> {:noreply, assign(socket, :posture_ack, nil)}
    end
  end

  def handle_event("posture-unack", %{"login" => login, "check" => check}, socket) do
    with %Host{id: id} <- fresh_selected(socket) do
      user = socket.assigns.current_user
      scope = Ssm.Scope.of(user)
      _ = Ssm.Posture.unack(scope, id, login, check, user.actor)
      {:noreply, assign(socket, :posture, posture_of(socket, id))}
    else
      _none -> {:noreply, socket}
    end
  end

  def handle_event("refresh", _params, socket) do
    case fresh_selected(socket) do
      %Host{disabled: false} = host -> {:noreply, start_detail_async(socket, host)}
      _ -> {:noreply, socket}
    end
  end

  def handle_event(event, params, %{assigns: %{selected: nil}} = socket)
      when event in ~w(filter diff-filter search diff-search load_more sort view-mode new cancel validate save test_connection refresh_all pin_host_keys posture_check_all),
      do: HostList.handle_event(event, params, socket)

  def handle_event("recheck-row", %{"id" => id}, socket) do
    case fresh_host(socket, id) do
      %Host{disabled: false} = host ->
        {:noreply,
         socket
         |> update(:statuses, &Map.put(&1, host.id, :loading))
         |> start_statuses_async([host])}

      _ ->
        {:noreply, socket}
    end
  end

  def handle_event("sync-row", %{"id" => id}, socket) do
    case fresh_host(socket, id) do
      %Host{disabled: false} = host ->
        {:noreply, start_sync(socket, host)}

      %Host{disabled: true} = host ->
        {:noreply, put_flash(socket, :error, "Host #{host.name} is disabled.")}

      nil ->
        {:noreply, socket}
    end
  end

  # "Check all" (asks first in the page): reads every enabled host over SSH.
  def handle_event("recheck", _params, socket) do
    hosts = socket |> fresh_hosts() |> Enum.reject(& &1.disabled)

    statuses =
      Enum.reduce(hosts, socket.assigns.statuses, &Map.put(&2, &1.id, :loading))

    {:noreply,
     socket
     |> assign(:statuses, statuses)
     |> start_statuses_async(hosts)}
  end

  def handle_event("sync", _params, socket) do
    case fresh_selected(socket) do
      %Host{disabled: false} = host ->
        {:noreply, start_sync(socket, host)}

      %Host{disabled: true} = host ->
        {:noreply, put_flash(socket, :error, "Host #{host.name} is disabled.")}

      nil ->
        {:noreply, socket}
    end
  end

  def handle_event("allow-key", %{"login" => login, "index" => index}, socket) do
    with %Host{disabled: false} = host <- fresh_selected(socket),
         {:ok, item} <- find_extra_item(socket, login, index),
         {:ok, parsed} <- KeyParser.parse_authorized_line(item.line),
         %UserKey{} = key <- Users.get_key_by_base64(parsed.key_base64) do
      allow_grant(socket, host, key.user, login)
    else
      _ -> {:noreply, put_flash(socket, :error, "Cannot authorize this key.")}
    end
  end

  # "Remove login from host" (admin, a login the host does not know): delete
  # the login's manual authorizations here, then forget the managed login
  # even though the host cannot confirm there is no file
  # (`ManagedLogins.forget/5`, `unknown_login: :forget`).
  def handle_event("remove-login", %{"login" => login}, socket) do
    with false <- read_only?(socket),
         true <- socket.assigns.current_user.role == "admin",
         %Host{disabled: false} = host <- fresh_selected(socket),
         :ok <- delete_login_authorizations(socket, host, login) do
      actor = socket.assigns.current_user.actor

      {:noreply,
       start_async(socket, :remove_login, fn ->
         {host, login, ManagedLogins.forget(Ssm.Ssh, host, login, actor, unknown_login: :forget)}
       end)}
    else
      {:error, message} when is_binary(message) -> {:noreply, put_flash(socket, :error, message)}
      _ -> {:noreply, put_flash(socket, :error, "Cannot remove this login.")}
    end
  end

  # "Add access" on a login: an SSH user or (admin) a certificate authority
  # gets an access entry for that login here; host and login come from the
  # dialog, never from the form (`SsmWeb.AddAccessDialog`).
  def handle_event("add-access-open", %{"login" => login}, socket) do
    with false <- read_only?(socket),
         %Host{disabled: false} = host <- fresh_selected(socket),
         true <- shown_login?(socket, login) do
      taken =
        for auth <- Authorizations.list_authorizations(scope(socket), host_id: host.id),
            auth.login == login,
            into: MapSet.new(),
            do: auth.user_id

      dialog =
        AddAccessDialog.open(host, login, Users.list_users(), taken, admin?(socket))

      {:noreply, assign(socket, :add_access, dialog)}
    else
      _ -> {:noreply, put_flash(socket, :error, "Cannot add access to this login.")}
    end
  end

  def handle_event("add-access-validate", %{"access" => params}, socket) do
    case socket.assigns.add_access do
      %{} = dialog ->
        {:noreply, assign(socket, :add_access, AddAccessDialog.change(dialog, params))}

      nil ->
        {:noreply, socket}
    end
  end

  def handle_event(
        "add-access-save",
        %{"access" => params},
        %{assigns: %{add_access: %{} = d}} = socket
      ) do
    with false <- read_only?(socket),
         %Host{id: id, disabled: false} = host when id == d.host_id <- fresh_selected(socket) do
      attrs = AddAccessDialog.attrs(d, params)
      role = [role: socket.assigns.current_user.role]
      add_access(socket, host, d, Authorizations.create_authorization(scope(socket), attrs, role))
    else
      _ ->
        {:noreply,
         socket
         |> assign(:add_access, nil)
         |> put_flash(:error, "Cannot add access to this login.")}
    end
  end

  def handle_event("add-access-save", _params, socket), do: {:noreply, socket}

  def handle_event("add-access-cancel", _params, socket),
    do: {:noreply, assign(socket, :add_access, nil)}

  # "Remove <user>": a dialog lists the login's lines and marks every key of
  # that SSH user (a user can hold several); confirming deletes the manual
  # authorization (a grant row only through its grant), optionally syncs
  def handle_event("remove-user-open", %{"id" => id}, socket) do
    with false <- read_only?(socket),
         {id, ""} <- Integer.parse(to_string(id)),
         %Authorizations.Authorization{grant_id: nil} = auth <-
           Authorizations.get_authorization(scope(socket), id),
         %Users.User{} = user <- Users.get_user(auth.user_id) do
      {:noreply,
       assign(socket, :remove_user, %{
         auth_id: auth.id,
         user_id: auth.user_id,
         username: user.username,
         login: auth.login
       })}
    else
      _ -> {:noreply, put_flash(socket, :error, "Cannot remove this access.")}
    end
  end

  def handle_event("remove-user-cancel", _params, socket),
    do: {:noreply, assign(socket, :remove_user, nil)}

  def handle_event("remove-user-confirm", _params, %{assigns: %{remove_user: %{} = r}} = socket) do
    socket = assign(socket, :remove_user, nil)

    with false <- read_only?(socket),
         %Authorizations.Authorization{} = auth <-
           Authorizations.get_authorization(scope(socket), r.auth_id),
         {:ok, _} <- Authorizations.delete_authorization(scope(socket), auth) do
      Ssm.Activity.Entries.authorization(:delete, auth, socket.assigns.current_user.actor)
      host = fresh_selected(socket)

      cond do
        host ->
          {:noreply,
           socket
           |> put_flash(:info, "Removed #{r.username} from #{r.login}. Sync to update the host.")
           |> start_detail_async(host)}

        true ->
          {:noreply, socket}
      end
    else
      {:error, {:grant_takeover, _}} ->
        {:noreply,
         put_flash(
           socket,
           :error,
           "A grant covers this user and login without this row's restrictions; " <>
             "remove the restrictions first or delete the grant."
         )}

      {:error, :grant_row} ->
        {:noreply, put_flash(socket, :error, "This access comes from a grant; delete the grant.")}

      _ ->
        {:noreply, put_flash(socket, :error, "Cannot remove this access.")}
    end
  end

  def handle_event("remove-user-confirm", _params, socket), do: {:noreply, socket}

  def handle_event("unknown-key-open", %{"login" => login, "index" => index}, socket) do
    with %Host{disabled: false} <- fresh_selected(socket),
         {:ok, item} <- find_extra_item(socket, login, index),
         {:ok, parsed} <- KeyParser.parse_authorized_line(item.line) do
      {:noreply,
       assign(socket, :unknown_key, %{
         login: login,
         line: item.line,
         parsed: parsed,
         users: Users.list_users(),
         # "Create user" is the default, prefilled from the key comment
         user_id: "new",
         username: KeyAssignment.suggest_username(parsed.name),
         key_name: parsed.name || "",
         error: nil
       })}
    else
      _ -> {:noreply, put_flash(socket, :error, "Cannot assign this key.")}
    end
  end

  def handle_event("unknown-key-cancel", _params, socket) do
    {:noreply, assign(socket, :unknown_key, nil)}
  end

  def handle_event("unknown-key-change", %{"assign" => params}, socket) do
    case socket.assigns.unknown_key do
      %{} = unknown -> {:noreply, assign(socket, :unknown_key, put_form(unknown, params))}
      _ -> {:noreply, socket}
    end
  end

  def handle_event("unknown-key-assign", %{"assign" => params}, socket) do
    with %Host{disabled: false} = host <- fresh_selected(socket),
         %{} = unknown <- socket.assigns.unknown_key,
         {:ok, user} <- assign_target(params["user_id"]) do
      assign_unknown_key(socket, host, user, put_form(unknown, params))
    else
      _ -> {:noreply, put_flash(socket, :error, "Select a user to assign this key to.")}
    end
  end

  def handle_event("sync_all", %{}, %{assigns: %{syncing: true}} = socket) do
    {:noreply, put_flash(socket, :error, "A sync is already running.")}
  end

  def handle_event("sync_all", _params, socket) do
    actor = socket.assigns.current_user.actor

    to_sync =
      socket
      |> fresh_hosts()
      |> Enum.reject(& &1.disabled)
      |> Enum.filter(fn host ->
        match?({:drift, _, _}, socket.assigns.statuses[host.id])
      end)

    if to_sync == [] do
      {:noreply, put_flash(socket, :info, "Nothing to sync.")}
    else
      page = self()

      {:noreply,
       socket
       |> assign(syncing: true, sync_progress: SyncProgress.new(length(to_sync)))
       |> start_async(:sync_all, fn -> SyncRunner.run(to_sync, actor, progress: page) end)}
    end
  end

  # The sync and its audit entry run in Ssm.Diffs.SyncRunner, not in this
  # page's task: closing the page only stops the waiting. The runner refuses
  # a host that is already syncing (another page, another tab); this page
  # also refuses a second start while it waits for one.
  defp start_sync(%{assigns: %{syncing: true}} = socket, host),
    do: put_flash(socket, :error, already_running(host))

  defp start_sync(socket, host) do
    actor = socket.assigns.current_user.actor

    socket
    |> assign(:syncing, true)
    |> start_async(:sync, fn -> {host, SyncRunner.run([host], actor)} end)
  end

  defp already_running(host), do: "A sync of #{host.name} is already running."

  defp sync_outcome({:ok, %{results: [{_host, outcome}]}}), do: outcome
  defp sync_outcome({:ok, %{results: [], busy: [_ | _]}}), do: :busy
  defp sync_outcome({:error, _} = error), do: error

  ## Scope: every event re-reads its host through the user's scope (ADR-0012),
  ## never from the mount-time list, so a host that left the scope is missing.

  defp scope(socket), do: Ssm.Scope.of(socket.assigns.current_user)

  defp fresh_hosts(socket), do: Hosts.list_hosts(scope(socket))

  defp fresh_host(socket, id) when is_integer(id), do: Hosts.get_host(scope(socket), id)

  defp fresh_host(socket, id) when is_binary(id) do
    case parse_id(id) do
      {:ok, id} -> fresh_host(socket, id)
      :error -> nil
    end
  end

  defp fresh_host(_socket, _id), do: nil

  defp fresh_selected(%{assigns: %{selected: %Host{id: id}}} = socket), do: fresh_host(socket, id)
  defp fresh_selected(_socket), do: nil

  ## Host edit helpers

  defp actor(socket), do: socket.assigns.current_user.actor

  defp save_host(socket, host, params) do
    case HostForm.update(scope(socket), host, params, admin?(socket), actor(socket)) do
      {:ok, updated} ->
        socket
        |> assign(:host_form, nil)
        |> put_flash(:info, "Host #{updated.name} updated.")
        |> host_changed(host, updated)

      {:error, %Ecto.Changeset{} = changeset} ->
        update(socket, :host_form, &%{&1 | form: to_form(changeset)})

      {:error, reason} ->
        socket |> assign(:host_form, nil) |> put_flash(:error, HostForm.error_text(reason))
    end
  end

  # The host changed: refresh its list entry and status. Disabling stops a
  # read and empties the detail; enabling reads the host as opening it does.
  defp host_changed(socket, old, updated) do
    socket =
      socket
      |> update(:hosts, fn hosts ->
        Enum.map(hosts, &if(&1.id == updated.id, do: updated, else: &1))
      end)
      |> update(:checks, &if(updated.disabled, do: Map.delete(&1, updated.id), else: &1))
      |> assign(:selected, updated)

    socket =
      update(socket, :statuses, fn statuses ->
        cached = StatusCache.all()[updated.id]

        Map.put(
          statuses,
          updated.id,
          HostStatus.derive(updated, cached, socket.assigns.checks[updated.id])
        )
      end)

    cond do
      old.disabled == updated.disabled ->
        socket

      updated.disabled ->
        socket
        |> cancel_async(:detail)
        |> assign(detail: nil, detail_error: nil, detail_loading: false, host_key: nil)

      true ->
        start_detail_async(socket, updated)
    end
  end

  defp start_forget_login(socket, host, login) do
    actor = actor(socket)

    socket
    |> update(:managed, &(&1 && %{&1 | busy: true}))
    |> start_async(:forget_login, fn ->
      {host, login, ManagedLogins.forget(host, login, actor)}
    end)
  end

  ## Host key dialog helpers

  defp open_host_key(socket, host) do
    dialog = HostKeyDialog.open(host)
    socket = assign(socket, host_key: dialog, host_key_busy: false)

    if dialog.state == :loading,
      do: start_async(socket, :host_key_probe, fn -> Hosts.offered_host_key(host) end),
      else: socket
  end

  defp admin?(socket), do: socket.assigns.current_user.role == "admin"

  # the selected host, re-read, for an admin and the dialog that is open on it
  defp host_key_host(%{assigns: %{host_key: %{host_id: id}}} = socket) do
    case fresh_selected(socket) do
      %Host{id: ^id, disabled: false} = host -> if(admin?(socket), do: host)
      _ -> nil
    end
  end

  defp host_key_host(_socket), do: nil

  # a changed key keeps its structure, every other failure becomes text
  defp key_text({:error, {:host_key_changed, _}} = changed), do: changed
  defp key_text({:error, reason}), do: {:error, format_reason(reason)}
  defp key_text(ok), do: ok

  defp update_host_key(%{assigns: %{host_key: %{} = dialog}} = socket, fun),
    do: assign(socket, host_key: fun.(dialog), host_key_busy: false)

  defp update_host_key(socket, _fun), do: socket

  defp finish_host_key(socket, {:done, message}) do
    socket
    |> assign(host_key: nil, host_key_busy: false, selected: fresh_selected(socket))
    |> put_flash(:info, message)
  end

  defp finish_host_key(socket, dialog), do: assign(socket, host_key: dialog, host_key_busy: false)

  ## Allow / assign helpers (database-only; the host is untouched until sync)

  defp find_extra_item(socket, login_name, index) do
    with %HostDiff{} = detail <- socket.assigns.detail,
         {:ok, position} <- parse_id(index),
         %{items: items} <- Enum.find(detail.logins, &(&1.login == login_name)),
         %{status: :extra_on_host} = item <- Enum.at(items, position) do
      {:ok, item}
    else
      _ -> :error
    end
  end

  # Event params are integers in our own markup; a malformed value must yield
  # a flash, not a crashed LiveView.
  defp parse_id(value) when is_binary(value) do
    case Integer.parse(value) do
      {id, ""} -> {:ok, id}
      _ -> :error
    end
  end

  defp parse_id(_value), do: :error

  defp add_access(socket, host, dialog, {:ok, auth}) do
    Ssm.Activity.Entries.authorization(:create, auth, actor(socket))
    user = Users.get_user(auth.user_id)

    {:noreply,
     socket
     |> assign(:add_access, nil)
     |> put_flash(:info, "#{user.username} now has access as #{dialog.login} on #{host.name}.")
     |> start_detail_async(host)}
  end

  defp add_access(socket, _host, dialog, {:error, %Ecto.Changeset{} = changeset}),
    do: {:noreply, assign(socket, :add_access, AddAccessDialog.refused(dialog, changeset))}

  defp add_access(socket, _host, _dialog, _error) do
    {:noreply,
     socket |> assign(:add_access, nil) |> put_flash(:error, "Could not create the access entry.")}
  end

  # a login of the host's current diff (the page only offers those)
  defp shown_login?(%{assigns: %{detail: %HostDiff{logins: logins}}}, login),
    do: Enum.any?(logins, &(&1.login == login))

  defp shown_login?(_socket, _login), do: false

  defp allow_grant(socket, host, user, login) do
    if Authorizations.exists?(user.id, host.id, login) do
      {:noreply, put_flash(socket, :info, "#{user.username} already holds this grant.")}
    else
      case Authorizations.create_authorization(Ssm.Scope.of(socket.assigns.current_user), %{
             user_id: user.id,
             host_id: host.id,
             login: login
           }) do
        {:ok, _auth} ->
          log_allow(socket, user, host, login)

          {:noreply,
           socket
           |> put_flash(:info, "#{user.username} now has access as #{login} on #{host.name}.")
           |> start_detail_async(host)}

        {:error, _changeset} ->
          {:noreply, put_flash(socket, :error, "Could not create the access entry.")}
      end
    end
  end

  # "new" creates a user in the same transaction; otherwise an existing one
  defp assign_target("new"), do: {:ok, :new}

  defp assign_target(user_id) do
    with {:ok, id} <- parse_id(user_id),
         %Ssm.Users.User{} = user <- Users.get_user(id) do
      {:ok, user}
    else
      _ -> :error
    end
  end

  defp put_form(unknown, params) do
    %{
      unknown
      | user_id: Map.get(params, "user_id", unknown.user_id),
        username: Map.get(params, "username", unknown.username),
        key_name: Map.get(params, "key_name", unknown.key_name)
    }
  end

  # User (when new), key and grant in one transaction (Ssm.Users.KeyAssignment);
  # an error keeps the dialog open with the message.
  defp assign_unknown_key(socket, host, user, unknown) do
    result =
      KeyAssignment.assign(%{
        user: user,
        username: unknown.username,
        key_name: unknown.key_name,
        parsed: unknown.parsed,
        host_id: host.id,
        login: unknown.login,
        scope: Ssm.Scope.of(socket.assigns.current_user),
        role: socket.assigns.current_user.role,
        actor: socket.assigns.current_user.actor
      })

    case result do
      {:ok, %{user: user, key: key} = done} ->
        if done.user_created?, do: log_user_create(socket, user)
        log_key_assign(socket, user, key)
        if done.granted?, do: log_allow(socket, user, host, unknown.login)

        {:noreply,
         socket
         |> assign(:unknown_key, nil)
         |> put_flash(
           :info,
           "Assigned the key to #{user.username} for #{unknown.login} on #{host.name}."
         )
         |> start_detail_async(host)}

      {:error, {_field, message}} ->
        {:noreply, assign(socket, :unknown_key, %{unknown | error: message})}
    end
  end

  defp log_allow(socket, user, host, login) do
    Activity.log(%{
      activity_type: "auth",
      action: Actions.name(:create),
      target: "#{user.username}@#{host.name}:#{login}",
      host_id: host.id,
      actor_username: socket.assigns.current_user.actor,
      user_id: user.id
    })
  end

  defp log_user_create(socket, user) do
    Activity.log(%{
      activity_type: "user",
      action: Actions.name(:create),
      target: user.username,
      actor_username: socket.assigns.current_user.actor,
      user_id: user.id,
      details: %{via: "assign unknown key"}
    })
  end

  defp log_key_assign(socket, user, key) do
    Activity.log(%{
      activity_type: "key",
      action: Actions.name(:create),
      target: key.name || key.key_type,
      actor_username: socket.assigns.current_user.actor,
      user_id: user.id,
      details: %{key_type: key.key_type}
    })
  end

  # {:known, user} | :unknown | :invalid for an extra_on_host line.
  # {user_id, login} -> %Authorization{} of the shown host (in scope)
  defp host_auths(socket, %HostDiff{host_id: id}) do
    socket
    |> scope()
    |> Authorizations.list_authorizations(host_id: id)
    |> Map.new(&{{&1.user_id, &1.login}, &1})
  end

  # login -> the authorized_keys a full sync would write (copy button)
  defp keyfiles(socket, %HostDiff{} = diff) do
    case socket.assigns.selected do
      %Host{id: id} = host when id == diff.host_id ->
        Map.new(diff.logins, fn login ->
          host_lines = for i <- login.items, i.status != :missing_on_host, do: i.line
          {login.login, Diffs.generated_keyfile(host, login.login, host_lines)}
        end)

      _other ->
        %{}
    end
  end

  defp owner_auth(%UserKey{user_id: uid}, login, auths), do: Map.get(auths, {uid, login})
  defp owner_auth(_key, _login, _auths), do: nil

  defp login_items(%HostDiff{logins: logins}, login),
    do: Enum.find_value(logins, [], &(&1.login == login && &1.items))

  defp login_items(_detail, _login), do: []

  defp owned_by?(line, owners, user_id) do
    match?(%UserKey{user_id: ^user_id}, line_key(line, owners))
  end

  # a manual row can be deleted here; a grant row only through its grant
  defp revocable?(%Authorizations.Authorization{grant_id: nil}), do: true
  defp revocable?(_auth), do: false

  # the database key behind a line (nil: unknown or unparsable)
  # a login's lines grouped by the SSH user that owns the key, users by name,
  # lines without one (ssm's own key, unknown keys) last; every line keeps
  # its index in `items`, which the line's events look up
  defp item_groups(items, owners) do
    items
    |> Enum.with_index()
    |> Enum.group_by(fn {item, _index} -> key_user(line_key(item.line, owners)) end)
    |> Enum.sort_by(fn {user, _entries} -> group_rank(user) end)
  end

  defp key_user(%UserKey{user: user}), do: user
  defp key_user(_key), do: nil

  defp group_rank(nil), do: {1, "", 0}
  defp group_rank(user), do: {0, String.downcase(user.username), user.id}

  defp line_key(line, owners) do
    case KeyParser.parse_authorized_line(line) do
      {:ok, parsed} -> Map.get(owners, parsed.key_base64)
      {:error, _} -> nil
    end
  end

  defp extra_key_info(line, owners) do
    case KeyParser.parse_authorized_line(line) do
      {:ok, parsed} ->
        case Map.get(owners, parsed.key_base64) do
          nil -> :unknown
          key -> {:known, key.user}
        end

      {:error, _reason} ->
        :invalid
    end
  end

  ## Helpers

  defp refresh_detail(socket) do
    case fresh_selected(socket) do
      %Host{} = host -> start_detail_async(socket, host)
      nil -> socket
    end
  end

  # every manual row of `login` on `host`; a grant row stops it (only its grant removes it)
  defp delete_login_authorizations(socket, host, login) do
    auths =
      socket
      |> scope()
      |> Authorizations.list_authorizations(host_id: host.id)
      |> Enum.filter(&(&1.login == login))

    if Enum.any?(auths, & &1.grant_id) do
      {:error, "#{login} has access from a grant on this host; delete the grant first."}
    else
      Enum.reduce_while(auths, :ok, fn auth, :ok ->
        case Authorizations.delete_authorization(scope(socket), auth) do
          {:ok, _} ->
            Ssm.Activity.Entries.authorization(:delete, auth, socket.assigns.current_user.actor)
            {:cont, :ok}

          {:error, {:grant_takeover, _}} ->
            {:halt,
             {:error,
              "A grant covers #{login} without the restrictions of a row; " <>
                "remove the restrictions first or delete the grant."}}

          {:error, _} ->
            {:halt, {:error, "Could not delete the access entries of #{login}."}}
        end
      end)
    end
  end

  defp remove_login_confirm(host, login, host_auths) do
    count = Enum.count(host_auths, fn {{_user_id, l}, _auth} -> l == login end)
    entries = if count == 1, do: "1 access entry", else: "#{count} access entries"

    "Remove login #{login} from #{host.name}? ssm deletes its #{entries} here and stops " <>
      "managing #{login} on this host. The host says it does not know #{login}. " <>
      "If that is only a directory outage (LDAP/AD/SSSD), an old authorized_keys of " <>
      "#{login} can come back with the login, and a sync no longer empties it."
  end

  defp format_reason({_code, message}) when is_binary(message), do: message
  defp format_reason(:not_found), do: "host not found"
  defp format_reason(other), do: ErrorText.reason(other)

  # "checked 3 h ago" / "never checked" from the stored check.
  attr :check, :any, required: true
  attr :id, :string, default: nil

  defp check_age(assigns) do
    ~H"""
    <span id={@id} class="block text-xs opacity-60">
      {if @check, do: "checked #{ago(@check.checked_at)}", else: "never checked"}
    </span>
    """
  end

  defp ago(at), do: SyncConfirm.ago(at)

  # Sync is the call to action only when the last read found something to write
  defp drift?(status), do: match?({:drift, _, _}, status)

  defp status_badge(assigns) do
    ~H"""
    <span class={["badge badge-sm", StatusText.class(@status)]}>{StatusText.label(@status)}</span>
    """
  end

  defp item_badge(assigns) do
    ~H"""
    <span class={["badge badge-xs flex-none", item_class(@status)]}>{item_text(@status)}</span>
    """
  end

  # the first line of an owner group whose manual access row a user may remove
  defp revocable_entry(entries, login, owners, auths) do
    Enum.find_value(entries, fn {item, index} ->
      auth = owner_auth(line_key(item.line, owners), login, auths)
      if item.status != :extra_on_host and revocable?(auth), do: {auth, index}
    end)
  end

  defp sync_preview({:drift, missing, extra}) do
    [
      missing > 0 && "adds #{missing} #{lines(missing)}",
      extra > 0 && "removes #{extra} #{lines(extra)}"
    ]
    |> Enum.filter(& &1)
    |> Enum.join(" and ")
    |> then(&"Sync #{&1}.")
  end

  defp lines(1), do: "key line"
  defp lines(_n), do: "key lines"

  defp pin_text(host) do
    case Ssm.Hosts.PinState.of(host) do
      :unpinned -> "host key not pinned"
      _pinned -> "host key pinned"
    end
  end

  defp jump_name(hosts, id),
    do: Enum.find_value(hosts, "host ##{id}", &(&1.id == id && &1.name))

  attr :status, :atom, required: true

  defp change_mark(%{status: :missing_on_host} = assigns) do
    ~H"""
    <.icon name="hero-plus-circle" class="size-4 flex-none text-success" />
    <span class="sr-only">Sync adds:</span>
    """
  end

  defp change_mark(%{status: :extra_on_host} = assigns) do
    ~H"""
    <.icon name="hero-minus-circle" class="size-4 flex-none text-error" />
    <span class="sr-only">Sync removes:</span>
    """
  end

  defp change_mark(assigns) do
    ~H"""
    <span class="size-4 flex-none" aria-hidden="true"></span>
    """
  end

  defp item_class(:present), do: "badge-success"
  defp item_class(:missing_on_host), do: "badge-warning"
  defp item_class(:extra_on_host), do: "badge-error"

  defp item_text(:present), do: "present"
  defp item_text(:missing_on_host), do: "missing on host"
  defp item_text(:extra_on_host), do: "not authorized"

  ## Render

  attr :host, :map, required: true
  attr :tab, :atom, required: true
  attr :posture, :any, default: nil

  # the host page's two pages: keys (read over SSH) and login security (stored)
  defp host_tabs(assigns) do
    assigns = assign(assigns, :rated, assigns.posture && assigns.posture.rated)

    ~H"""
    <nav id="host-tabs" role="tablist" aria-label="Host pages" class="tabs tabs-border -mx-2">
      <.link
        id="host-tab-keys"
        patch={host_path(@host.id)}
        replace
        role="tab"
        aria-selected={to_string(@tab == :keys)}
        class={["tab gap-1.5", @tab == :keys && "tab-active"]}
      >
        <.icon name="hero-key" class="size-4" /> SSH keys
      </.link>
      <.link
        id="host-tab-security"
        patch={host_security_path(@host.id)}
        replace
        role="tab"
        aria-selected={to_string(@tab == :security)}
        class={["tab gap-1.5", @tab == :security && "tab-active"]}
      >
        <.icon name="hero-shield-check" class="size-4" /> Login security
        <span
          :if={@rated}
          id="host-tab-security-worst"
          class={["badge badge-xs whitespace-nowrap", SsmWeb.LoginPosture.badge(@rated.worst)]}
        >
          {SsmWeb.LoginPosture.worst_text(@rated)}
        </span>
      </.link>
    </nav>
    """
  end

  @impl true
  def render(assigns) do
    ~H"""
    <Layouts.app
      flash={@flash}
      current_user={@current_user}
      pending_sync={@pending_sync}
      active={:hosts}
    >
      <SyncProgress.bar :if={@sync_progress} progress={@sync_progress} />
      <HostList.workspace :if={!@selected} {assigns} />

      <.link
        :if={@selected}
        id="diff-back"
        navigate={~p"/hosts"}
        class="inline-flex items-center gap-2 text-sm font-medium hover:text-primary"
      >
        <.icon name="hero-arrow-left" class="size-4" /> Back to all hosts
      </.link>
      <section :if={@selected} id="diff-detail" class="card bg-base-200">
        <div class="card-body">
          <div class="flex flex-wrap items-start justify-between gap-x-4 gap-y-2">
            <div class="min-w-0">
              <h2 class="card-title flex-wrap text-base">
                <span class="break-all">{@selected.name}</span>
                <.status_badge status={@statuses[@selected.id]} />
              </h2>
              <p id="diff-detail-meta" class="text-xs opacity-60">
                <span class="font-mono">{@selected.username}@{@selected.address}:{@selected.port}</span>
                <span :if={@selected.jump_via}>· via {jump_name(@hosts, @selected.jump_via)}</span>
                <span>· {pin_text(@selected)}</span>
                <span :if={@selected.comment}>· {@selected.comment}</span>
              </p>
              <.check_age
                :if={!@selected.disabled}
                id="diff-detail-age"
                check={@checks[@selected.id]}
              />
            </div>
            <div class="flex flex-wrap items-center gap-2">
              <.host_menu
                :if={@current_user.role != "viewer"}
                host={@selected}
                status={@statuses[@selected.id]}
                admin={@current_user.role == "admin"}
              />
              <button
                :if={@tab == :keys}
                id="refresh-diff"
                class="btn btn-ghost btn-sm"
                phx-click="refresh"
                disabled={@selected.disabled || @detail_loading}
              >
                <.icon
                  name="hero-arrow-path"
                  class={["size-4", @detail_loading && "motion-safe:animate-spin"]}
                /> Read again
              </button>
              <button
                :if={@tab == :keys}
                id="sync-host"
                class={[
                  "btn btn-sm",
                  if(drift?(@statuses[@selected.id]), do: "btn-primary", else: "btn-ghost")
                ]}
                phx-click="sync"
                disabled={@selected.disabled || @syncing || @detail_loading}
                data-confirm={SyncConfirm.host(@selected, @statuses[@selected.id])}
              >
                <.icon name="hero-cloud-arrow-up" class="size-4" /> Sync
              </button>
              <button class="btn btn-ghost btn-sm" phx-click="deselect" aria-label="Close detail">
                <.icon name="hero-x-mark" class="size-4" />
              </button>
            </div>
          </div>

          <.host_tabs :if={!@selected.disabled} host={@selected} tab={@tab} posture={@posture} />

          <div :if={@tab == :keys} id="host-keys" class="contents">
            <div :if={@selected.disabled} class="flex flex-wrap items-center gap-3 text-sm">
              <span class="opacity-70">Host is disabled: ssm does not connect to it.</span>
              <button
                :if={@current_user.role != "viewer"}
                id="host-disabled-enable"
                type="button"
                class="btn btn-sm"
                phx-click="host-toggle"
              >
                <.icon name="hero-power" class="size-4" /> Enable host
              </button>
            </div>

            <SsmWeb.HostSetup.checklist
              :if={setup?(@selected, @statuses)}
              host={@selected}
              status={@statuses[@selected.id]}
              admin={@current_user.role == "admin"}
              loading={@detail_loading}
              error={@detail_error || (@detail && @detail.read_error)}
            />

            <div
              :if={@detail_error && !setup?(@selected, @statuses)}
              class="alert alert-error text-sm"
              id="diff-detail-error"
              role="alert"
            >
              <.icon name="hero-exclamation-triangle" class="size-4" />
              <span class="min-w-0 [overflow-wrap:anywhere]">{@detail_error}</span>
              <button
                :if={@current_user.role != "viewer"}
                type="button"
                class="btn btn-sm"
                phx-click="refresh"
                disabled={@detail_loading}
              >Retry read</button>
            </div>

            <div
              :if={@detail && @detail.read_error && !setup?(@selected, @statuses)}
              class="alert alert-error text-sm"
              id="diff-detail-read-error"
              role="alert"
            >
              <.icon name="hero-exclamation-triangle" class="size-4" />
              <span>Could not read the host’s authorized_keys. The list below is incomplete. {@detail.read_error}</span>
              <button
                :if={@current_user.role != "viewer"}
                type="button"
                class="btn btn-sm"
                phx-click="refresh"
                disabled={@detail_loading}
              >Retry read</button>
            </div>

            <div
              :if={@detail && @detail.keys_command}
              class="alert alert-warning text-sm"
              id="diff-detail-keys-command"
            >
              <.icon name="hero-exclamation-triangle" class="size-4" />
              sshd also takes keys from an AuthorizedKeysCommand ({@detail.keys_command}): ssm
              neither sees nor manages them; a revocation in ssm does not reach them.
            </div>

            <div :if={@detail_loading && !@detail} id="host-read-progress" class="space-y-4 py-3">
              <div class="flex flex-wrap items-center gap-3 text-sm">
                <span role="status">
                  <span class="loading loading-spinner loading-sm" aria-hidden="true"></span>
                  Reading keys over SSH…
                </span>
                <button
                  id="cancel-read"
                  type="button"
                  class="btn btn-ghost btn-xs"
                  phx-click="cancel-read"
                >
                  Cancel
                </button>
              </div>
              <div aria-hidden="true" class="space-y-3">
                <div :for={width <- ["w-1/3", "w-full", "w-3/4"]} class={["skeleton h-4", width]}>
                </div>
              </div>
            </div>

            <div
              :if={@detail && drift?(@statuses[@selected.id])}
              id="sync-preview"
              class="sync-preview flex flex-wrap items-center gap-x-4 gap-y-2 text-sm"
            >
              <span class="font-medium">{sync_preview(@statuses[@selected.id])}</span>
              <span class="inline-flex items-center gap-1 text-xs opacity-80">
                <.icon name="hero-plus-circle" class="size-4 text-success" /> added by Sync
              </span>
              <span class="inline-flex items-center gap-1 text-xs opacity-80">
                <.icon name="hero-minus-circle" class="size-4 text-error" /> removed by Sync
              </span>
              <label class="ml-auto inline-flex cursor-pointer items-center gap-2 text-xs">
                <input
                  id="changes-only"
                  type="checkbox"
                  class="toggle toggle-xs"
                  phx-click={JS.toggle_class("changes-only", to: "#diff-detail")}
                /> Show changes only
              </label>
            </div>

            <.login_diff
              :for={login <- available_logins(@detail)}
              login={login}
              keyfiles={@keyfiles}
              current_user={@current_user}
              selected={@selected}
              syncing={@syncing}
              host_auths={@host_auths}
              key_owners={@key_owners}
              host_error={host_read_error(@detail)}
            />

            <details
              :if={unavailable_logins(@detail) != []}
              id="unavailable-logins"
              class="rounded-box border border-base-300 px-3 py-2"
            >
              <summary class="cursor-pointer text-sm opacity-80">
                {unavailable_summary(unavailable_logins(@detail))}
              </summary>
              <.login_diff
                :for={login <- unavailable_logins(@detail)}
                login={login}
                keyfiles={@keyfiles}
                current_user={@current_user}
                selected={@selected}
                syncing={@syncing}
                host_auths={@host_auths}
                key_owners={@key_owners}
                host_error={host_read_error(@detail)}
              />
            </details>
          </div>
        </div>
      </section>

      <SsmWeb.LoginPosture.section
        :if={@selected && @tab == :security}
        posture={@posture}
        checking={@posture_checking}
        ack={@posture_ack}
        can_check={@current_user.role != "viewer"}
        time_zone={@time_zone}
      />

      <.modal :if={@host_form} id="host-modal" on_cancel={JS.push("host-cancel")}>
        <:title>Edit host</:title>
        <HostForm.host_form
          form={@host_form.form}
          editing={@host_form.editing}
          jump_candidates={@host_form.jump_candidates}
          admin={@current_user.role == "admin"}
          global={Ssm.Scope.global?(Ssm.Scope.of(@current_user))}
          change="host-validate"
          submit="host-save"
          cancel="host-cancel"
        />
      </.modal>

      <SsmWeb.ManagedLoginsComponents.managed_logins_modal :if={@managed} managed={@managed} />

      <AddAccessDialog.add_access_modal :if={@add_access} dialog={@add_access} />

      <HostKeyDialog.host_key_modal
        :if={@host_key && @selected}
        dialog={@host_key}
        host={@selected}
        busy={@host_key_busy}
      />

      <.modal
        :if={@remove_user}
        id="remove-user-modal"
        on_cancel={JS.push("remove-user-cancel")}
      >
        <:title>Remove {@remove_user.username} from {@remove_user.login}</:title>

        <p class="mb-2 text-sm opacity-70">
          The marked keys belong to {@remove_user.username} and leave
          <span class="font-mono">{@remove_user.login}</span>
          on {@selected && @selected.name} at the next Sync (nothing is written now).
        </p>

        <ul id="remove-user-lines" class="mb-3 space-y-1">
          <li
            :for={
              {item, index} <-
                Enum.with_index(login_items(@detail, @remove_user.login))
            }
            id={"remove-user-line-#{index}"}
            class={[
              "flex items-center gap-2 rounded px-2 py-1 text-xs",
              if(owned_by?(item.line, @key_owners, @remove_user.user_id),
                do: "bg-error/20 text-error font-semibold remove-marked",
                else: "bg-base-200 opacity-60"
              )
            ]}
          >
            <.icon
              :if={owned_by?(item.line, @key_owners, @remove_user.user_id)}
              name="hero-minus-circle"
              class="size-4 flex-none"
            />
            <code class="min-w-0 truncate font-mono" title={item.line}>
              {short_key_line(item.line)}
            </code>
          </li>
        </ul>

        <div class="modal-action">
          <button type="button" class="btn btn-ghost" phx-click="remove-user-cancel">
            Cancel
          </button>
          <button
            id="remove-user-confirm"
            type="button"
            class="btn btn-error"
            phx-click="remove-user-confirm"
          >
            Remove
          </button>
        </div>
      </.modal>

      <.modal :if={@unknown_key} id="unknown-key-modal" on_cancel={JS.push("unknown-key-cancel")}>
        <:title>Assign unknown key</:title>

        <p class="mb-2 text-sm opacity-70">
          This key is not in the database. Assign it to a user; the user is also
          granted login <span class="font-mono">{@unknown_key.login}</span>
          on this host if missing. The host itself is only changed by a later sync.
        </p>

        <div class="mb-2 flex items-center gap-2 rounded bg-base-300 p-2">
          <code class="min-w-0 truncate font-mono text-xs" title={@unknown_key.line}>
            {short_key_line(@unknown_key.line)}
          </code>
          <.copy_text id="copy-unknown-key" text={@unknown_key.line} class="ml-auto" />
        </div>

        <form
          id="unknown-key-form"
          phx-change="unknown-key-change"
          phx-submit="unknown-key-assign"
          class="space-y-2"
        >
          <.input
            type="select"
            id="unknown-key-user"
            searchable
            sort={false}
            name="assign[user_id]"
            value={@unknown_key.user_id}
            label="Assign to SSH user"
            options={[
              {"Create user", "new"}
              | @unknown_key.users
                |> Enum.sort_by(&String.downcase(&1.username))
                |> Enum.map(&{&1.username, &1.id})
            ]}
            required
          />
          <.input
            :if={@unknown_key.user_id == "new"}
            type="text"
            name="assign[username]"
            value={@unknown_key.username}
            label="New user name"
            required
          />
          <.input
            type="text"
            name="assign[key_name]"
            value={@unknown_key.key_name}
            label="Key name"
          />
          <p :if={@unknown_key.error} id="unknown-key-error" class="text-sm text-error">
            {@unknown_key.error}
          </p>

          <div class="modal-action">
            <button type="button" class="btn btn-ghost" phx-click="unknown-key-cancel">
              Cancel
            </button>
            <button type="submit" class="btn btn-primary">Assign key</button>
          </div>
        </form>
      </.modal>
    </Layouts.app>
    """
  end

  attr :host, :map, required: true
  attr :status, :any, required: true
  attr :admin, :boolean, required: true

  # The one place to change a host (SsmWeb.HostForm): edit, host key, enable or
  # disable, managed logins, delete. A menu entry pushes its event and closes the menu.
  defp host_menu(assigns) do
    assigns = assign(assigns, :key_hint, host_key_hint(assigns.status, assigns.host))

    ~H"""
    <details
      id="host-menu"
      class="dropdown dropdown-end"
      data-popover
      data-menu
      phx-mounted={JS.ignore_attributes(["open"])}
    >
      <summary class="btn btn-sm list-none" aria-label="Host settings">
        <.icon name="hero-cog-6-tooth" class="size-4" />
        <span class="hidden sm:inline">Host settings</span>
        <span :if={@key_hint && @admin} class={["badge badge-xs", elem(@key_hint, 1)]}></span>
        <.icon name="hero-chevron-down" class="size-3 opacity-70" />
      </summary>
      <ul class="menu dropdown-content z-30 w-60 rounded-box border border-base-300 bg-base-100 p-1 shadow-lg">
        <li>
          <button id="host-edit-open" phx-click={menu_click("host-edit-open")}>
            <.icon name="hero-pencil-square" class="size-4" /> Edit host
          </button>
        </li>
        <li :if={@admin and not @host.disabled}>
          <button
            id="host-key-open"
            phx-click={menu_click("host-key-open")}
            title="The host's SSH key: pin it, check it, or accept a changed one"
          >
            <.icon name="hero-key" class="size-4" /> Host key
            <span :if={@key_hint} class={["badge badge-sm ml-auto", elem(@key_hint, 1)]}>
              {elem(@key_hint, 0)}
            </span>
          </button>
        </li>
        <li>
          <button id="host-toggle" phx-click={menu_click("host-toggle")}>
            <.icon
              name={if @host.disabled, do: "hero-power", else: "hero-no-symbol"}
              class="size-4"
            />
            {if @host.disabled, do: "Enable host", else: "Disable host"}
          </button>
        </li>
        <li :if={@admin}>
          <button id="managed-logins-open" phx-click={menu_click("managed-logins-open")}>
            <.icon name="hero-user-group" class="size-4" /> Managed logins
          </button>
        </li>
        <li class="mt-1 border-t border-base-300 pt-1">
          <button
            id="host-delete"
            class="text-error"
            phx-click={menu_click("host-delete")}
            data-confirm={HostForm.delete_confirm(@host)}
          >
            <.icon name="hero-trash" class="size-4" /> Delete host
          </button>
        </li>
      </ul>
    </details>
    """
  end

  defp menu_click(event), do: event |> JS.push() |> JS.remove_attribute("open", to: "#host-menu")

  attr :login, :map, required: true
  attr :keyfiles, :map, required: true
  attr :current_user, :map, required: true
  attr :selected, :map, required: true
  attr :syncing, :boolean, required: true
  attr :host_auths, :map, required: true
  attr :key_owners, :map, required: true
  attr :host_error, :string, default: nil

  # one login of the host's diff: its badges and buttons, then its lines by SSH user
  defp login_diff(assigns) do
    ~H"""
    <div data-login={@login.login} class="space-y-1">
      <div class="flex items-center gap-2 pt-2">
        <.icon name="hero-user-circle" class="size-4 opacity-70" />
        <span class="font-mono text-sm font-medium">{@login.login}</span>
        <span :if={@login.has_pragma} class="badge badge-ghost badge-xs">managed</span>
        <span :if={@login.readonly_condition} class="badge badge-error badge-xs">
          readonly: {@login.readonly_condition}
        </span>
        <span :if={@login.readonly_ignored} class="badge badge-warning badge-xs">
          ignored: {@login.readonly_ignored}
        </span>
        <span :if={@login.unsafe} class="badge badge-warning badge-xs">{@login.unsafe}</span>
        <span :if={@login.blocked} class="badge badge-error badge-xs">{@login.blocked}</span>
        <button
          :if={@keyfiles[@login.login]}
          id={"copy-keyfile-#{@login.login}"}
          type="button"
          class="btn btn-ghost btn-xs"
          phx-hook="CopyToClipboard"
          data-copy={@keyfiles[@login.login]}
          title={"Copy the authorized_keys a sync would write for #{@login.login}"}
          aria-label={"Copy the authorized_keys a sync would write for #{@login.login}"}
        >
          <.icon name="hero-clipboard-document" class="size-4 [[data-copied]_&]:hidden" />
          <.icon
            name="hero-check"
            class="hidden size-4 text-success [[data-copied]_&]:inline-block"
          /> Copy authorized_keys
        </button>
        <button
          :if={@current_user.role != "viewer" and not @selected.disabled}
          id={"add-access-#{@login.login}"}
          type="button"
          class="btn btn-ghost btn-xs"
          phx-click="add-access-open"
          phx-value-login={@login.login}
          title={"Give an SSH user or certificate authority access as #{@login.login} (database only)"}
          aria-label={"Give an SSH user or certificate authority access as #{@login.login} (database only)"}
        >
          <.icon name="hero-user-plus" class="size-4" /> Add access
        </button>
        <button
          :if={
            @login.home_state == "unknown_login" and @current_user.role == "admin" and
              not @selected.disabled and not @syncing
          }
          id={"remove-login-#{@login.login}"}
          type="button"
          class="btn btn-ghost btn-xs text-error"
          phx-click="remove-login"
          phx-value-login={@login.login}
          data-confirm={remove_login_confirm(@selected, @login.login, @host_auths)}
          title={"Delete #{@login.login}'s access entries on this host and stop managing it"}
          aria-label={"Delete #{@login.login}'s access entries on this host and stop managing it"}
        >
          <.icon name="hero-user-minus" class="size-4" /> Remove login from host
        </button>
      </div>

      <%!-- the host-wide read error is already shown once above the logins --%>
      <div
        :if={@login.read_error && @login.read_error != @host_error}
        class="alert alert-warning py-2 text-xs"
      >
        read failed: {@login.read_error}
      </div>

      <div
        :for={file <- @login.unmanaged}
        class="alert alert-error block py-2 text-xs"
        data-unmanaged={file.path}
      >
        <p class="flex items-center gap-1">
          <.icon name="hero-exclamation-triangle" class="size-4 shrink-0" />
          {Ssm.Diffs.unmanaged_text(file)}
        </p>
        <ul :if={file.lines != []} class="mt-1 ml-5 list-disc font-mono">
          <li :for={line <- file.lines}>{Ssm.Diffs.SyncCheck.key_label(line)}</li>
        </ul>
      </div>

      <p :if={@login.items == [] && !@login.read_error} class="text-xs opacity-60">
        No keys expected or present.
      </p>
      <p :if={@login.items == [] && @login.read_error} class="text-xs opacity-60">
        Not read: this login's keys are unknown until a read succeeds.
      </p>

      <div
        :for={{owner, entries} <- item_groups(@login.items, @key_owners)}
        data-owner={(owner && owner.username) || ""}
        class="space-y-1"
      >
        <div class="flex items-center gap-1 px-1 pt-1 text-xs opacity-70">
          <.icon name="hero-user" class="size-3.5" />
          <span :if={owner} class="font-medium">{owner.username}</span>
          <span :if={!owner}>No SSH user (ssm's own key, unknown keys)</span>
          <span>· {length(entries)} {if length(entries) == 1, do: "key", else: "keys"}</span>
          <button
            :for={
              {auth, index} <-
                [revocable_entry(entries, @login.login, @key_owners, @host_auths)]
                |> Enum.reject(&is_nil/1)
            }
            :if={not @syncing}
            id={"revoke-#{@login.login}-#{index}"}
            class="btn btn-ghost btn-xs ml-auto flex-none text-error"
            phx-click="remove-user-open"
            phx-value-id={auth.id}
            title="Remove this SSH user's access to this login (shows every key it holds here)"
            aria-label={"Remove #{owner.username}'s access to #{@login.login} (shows every key it holds here)"}
          >
            <.icon name="hero-user-minus" class="size-4" /> Remove {owner.username}
          </button>
        </div>
        <ul class="space-y-1 border-l-2 border-base-300 pl-2">
          <li
            :for={{item, index} <- entries}
            class="flex items-center gap-2 rounded bg-base-100 px-2 py-1"
            data-status={item.status}
          >
            <.change_mark status={item.status} />
            <.item_badge status={item.status} />
            <code
              id={"key-line-#{@login.login}-#{index}"}
              class="min-w-0 truncate font-mono text-xs"
              title={item.line}
            >
              {short_key_line(item.line)}
            </code>
            <.key_owner
              key={line_key(item.line, @key_owners)}
              auth={owner_auth(line_key(item.line, @key_owners), @login.login, @host_auths)}
              login={@login.login}
              index={index}
            />
            <button
              id={"copy-line-#{@login.login}-#{index}"}
              type="button"
              class="btn btn-ghost btn-xs flex-none"
              phx-hook="CopyToClipboard"
              data-copy={item.line}
              title="Copy the full key line"
              aria-label="Copy the full key line"
            >
              <.icon name="hero-clipboard" class="size-4 [[data-copied]_&]:hidden" />
              <.icon
                name="hero-check"
                class="hidden size-4 text-success [[data-copied]_&]:inline-block"
              />
            </button>
            <span
              :if={item.note}
              class="badge badge-ghost badge-sm shrink-0 whitespace-nowrap"
            >
              {item.note}
            </span>
            <.extra_key_actions
              :if={item.status == :extra_on_host and not @selected.disabled}
              info={extra_key_info(item.line, @key_owners)}
              login={@login.login}
              index={index}
            />
          </li>
        </ul>
      </div>
    </div>
    """
  end

  attr :key, :any, required: true
  attr :auth, :any, required: true
  attr :login, :string, required: true
  attr :index, :integer, required: true

  # who a line belongs to: links to the SSH user's keys and to the grant
  defp key_owner(%{key: %UserKey{}} = assigns) do
    ~H"""
    <span class="flex flex-none items-center gap-1 text-xs opacity-80">
      <.link
        id={"owner-#{@login}-#{@index}"}
        navigate={~p"/keys?user_id=#{@key.user_id}"}
        class="link link-hover"
        title={"Keys of #{@key.user.username}"}
        aria-label={"Keys of #{@key.user.username}"}
      >
        {@key.user.username}
      </.link>
      <span :if={@key.name} class="opacity-60">· {@key.name}</span>
      <.link
        :if={@auth && @auth.grant_id}
        id={"grant-#{@login}-#{@index}"}
        navigate={~p"/grants?user_id=#{@key.user_id}"}
        class="badge badge-ghost badge-xs"
        title="This access comes from a grant"
        aria-label="This access comes from a grant"
      >
        grant
      </.link>
    </span>
    """
  end

  defp key_owner(assigns), do: ~H""

  attr :info, :any, required: true
  attr :login, :string, required: true
  attr :index, :integer, required: true

  defp extra_key_actions(%{info: {:known, _user}} = assigns) do
    ~H"""
    <button
      id={"allow-key-#{@login}-#{@index}"}
      class="btn btn-ghost btn-xs ml-auto flex-none text-success"
      phx-click="allow-key"
      phx-value-login={@login}
      phx-value-index={@index}
      title={"Give #{elem(@info, 1).username} access as #{@login} (database only)"}
      aria-label={"Give #{elem(@info, 1).username} access as #{@login} (database only)"}
    >
      <.icon name="hero-check-circle" class="size-4" /> Allow ({elem(@info, 1).username})
    </button>
    """
  end

  defp extra_key_actions(%{info: :unknown} = assigns) do
    ~H"""
    <button
      id={"assign-key-#{@login}-#{@index}"}
      class="btn btn-ghost btn-xs ml-auto flex-none"
      phx-click="unknown-key-open"
      phx-value-login={@login}
      phx-value-index={@index}
      title="Key is unknown — assign it to a user"
      aria-label="Key is unknown — assign it to a user"
    >
      <.icon name="hero-user-plus" class="size-4" /> Add key…
    </button>
    """
  end

  defp extra_key_actions(assigns), do: ~H""
end
