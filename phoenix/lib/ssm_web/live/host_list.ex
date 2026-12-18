defmodule SsmWeb.HostList do
  @moduledoc """
  Shared workspace for /hosts and legacy /diff links, owned by DiffLive.
  Host list with online/offline badges, status filter pills, the
  "New host" form, an async SSH connection test, and cross-links
  (authorization count → access page, the host's page per host). A host is
  changed only on its own page (`SsmWeb.DiffLive`, "Host settings": edit,
  host key, enable/disable, managed logins, delete); "Create host" opens it. Every SSH action checks `host.disabled`
  first (non-negotiable rule #4).

  The badge is `Ssm.HostStatus`: derived from the status cache, else the
  stored key check (so it survives a restart), overlaid by this page's own
  connection tests. Read keys or a passed test is "online"; a refused key
  ("auth failed") and a changed host key are named, any other failure is
  "offline". Rows are a plain assign, not a stream — filtering and status
  overlays must re-render rows.

  "Test connections" runs the same connection test for every enabled host the
  current filter lists (after a confirm), `SSH_CONCURRENCY` at a time, and
  each result lands in its row as it arrives. A connection test is not a
  key check, so it is not written to `host_checks`; the row shows "checked
  … ago" from the stored key check, or "checked just now" after a test.
  """

  use SsmWeb, :html
  import Phoenix.LiveView, only: [push_patch: 2, push_navigate: 2, put_flash: 3, start_async: 3]

  alias Ssm.Activity.Entries
  alias Ssm.Authorizations
  alias Ssm.Diffs.HostCheck
  alias Ssm.Hosts
  alias Ssm.HostStatus
  alias Ssm.Hosts.Host
  alias Ssm.Hosts.PinState
  alias Ssm.Scope
  alias SsmWeb.ErrorText
  alias SsmWeb.HostForm
  alias SsmWeb.SyncConfirm
  alias SsmWeb.StatusText

  # Result filters use the key check, independent of any connection test.
  @result_filters [
    {"all", "All key results"},
    {"synced", "In sync"},
    {"needs_sync", "Needs sync"},
    {"auth", "Key not accepted"},
    {"unreachable", "Unreachable / timeout"},
    {"dns", "Name does not resolve"},
    {"other", "Other errors"},
    {"unchecked", "Keys not checked"}
  ]

  @quick_filters [
    {"active", "Active"},
    {"all", "All"},
    {"pending", "Pending sync"},
    {"needs_sync", "Needs sync"},
    {"offline", "Connection errors"}
  ]
  @extra_filters [
    {"online", "Online"},
    {"unknown", "Not checked"},
    {"down", "Unreachable / timeout"},
    {"disabled", "Disabled"},
    {"unpinned", "No pinned host key"},
    {"changed", "Host key changed"},
    {"unmanaged", "Unmanaged key files"},
    {"password_login", "Password login"},
    {"sudo_all", "sudo ALL"},
    {"su_root", "su → root"}
  ]
  @filters Enum.map(@quick_filters ++ @extra_filters, &elem(&1, 0))
  @results Enum.map(@result_filters, &elem(&1, 0))

  @outside_scope HostForm.outside_scope()

  @page_size 100

  def init(socket) do
    socket
    |> assign(form: nil, setup_form: false, testing_id: nil, pinning: false)
    |> assign(filter: "active", q: nil, conn_results: %{}, sort: nil, view: "list")
    |> assign(limit: @page_size, page_size: @page_size, shown: [])
    |> assign(:refilter_queued, false)
    |> assign(refreshing: false, refresh_done: 0, refresh_total: 0, refresh_ids: [])
    |> assign(:tested_at, %{})
  end

  def params(socket, params) do
    # Old Sync bookmarks default to all hosts and encode the key result as filter.
    legacy = socket.assigns.live_action == :diff
    default = if legacy, do: "all", else: "active"
    filter = if params["filter"] in @filters, do: params["filter"], else: default
    result = params["result"] || if(params["filter"] not in @filters, do: params["filter"])

    socket =
      socket
      |> assign(
        filter: filter,
        default_filter: default,
        result: if(result in @results, do: result, else: "all"),
        q: params["q"],
        view: if(params["view"] == "cards", do: "cards", else: "list"),
        sort: parse_sort(params["sort"]),
        limit: @page_size
      )
      |> ensure_loaded()
      |> refilter()

    cond do
      params["new"] == "1" && !legacy && socket.assigns.global &&
          socket.assigns.current_user.role != "viewer" ->
        socket |> assign(:setup_form, true) |> new_form()

      socket.assigns.setup_form ->
        assign(socket, setup_form: false, form: nil)

      true ->
        socket
    end
  end

  @sort_keys ~w(name address login jump access status differences)

  # ?sort=key:asc|desc; anything else is no sort
  defp parse_sort(value) when is_binary(value) do
    case String.split(value, ":") do
      [key, "asc"] when key in @sort_keys -> {key, :asc}
      [key, "desc"] when key in @sort_keys -> {key, :desc}
      _ -> nil
    end
  end

  defp parse_sort(_), do: nil

  defp sort_param({key, dir}), do: "#{key}:#{dir}"
  defp sort_param(nil), do: nil

  defp patch_query(socket, changes) do
    params =
      %{
        "filter" => socket.assigns.filter,
        "q" => socket.assigns.q,
        "view" => socket.assigns.view,
        "result" => socket.assigns.result,
        "sort" => sort_param(socket.assigns.sort)
      }
      |> Map.merge(changes)
      |> query_params(~w(filter q sort result view))
      |> Map.reject(fn {k, v} ->
        {k, v} in [{"filter", socket.assigns.default_filter}, {"result", "all"}, {"view", "list"}]
      end)

    path =
      if socket.assigns.live_action == :diff, do: ~p"/diff?#{params}", else: ~p"/hosts?#{params}"

    push_patch(socket, to: path)
  end

  # Everything host-bearing is read through the user's scope (ADR-0012).
  defp scope(socket), do: Scope.of(socket.assigns.current_user)

  defp ensure_loaded(%{assigns: %{auth_counts: _}} = socket), do: socket
  defp ensure_loaded(socket), do: load_metadata(socket)

  def load_metadata(socket) do
    scope = scope(socket)

    socket
    |> assign(:global, Scope.global?(scope))
    |> assign(:admin, socket.assigns.current_user.role == "admin")
    |> assign(:host_names, Map.new(socket.assigns.hosts, &{&1.id, &1.name}))
    |> assign(:pending_revocations, Ssm.Diffs.Revocations.pending(scope))
    |> assign(
      :postures,
      Ssm.Posture.rated_all(scope)
    )
    |> assign(
      :auth_counts,
      Enum.frequencies_by(Authorizations.list_authorizations(scope, []), & &1.host_id)
    )
  end

  # Connection tests never replace the key comparison used to confirm a sync.
  # A newer key check supersedes the older connection test for that host.
  def checked(socket, id) do
    socket
    |> update(:conn_results, &Map.delete(&1, id))
    |> update(:tested_at, &Map.delete(&1, id))
    |> queue_refilter()
  end

  def refresh_pending(%{assigns: %{selected: nil}} = socket) do
    socket
    |> assign(:pending_revocations, Ssm.Diffs.Revocations.pending(scope(socket)))
    |> refilter()
  end

  def refresh_pending(socket), do: socket

  def refilter(socket) do
    %{hosts: hosts, conn_results: tests, filter: filter, statuses: keys, result: result} =
      socket.assigns

    statuses =
      Map.new(hosts, fn host ->
        {host.id, if(host.disabled, do: :disabled, else: Map.get(tests, host.id, keys[host.id]))}
      end)

    ctx = filter_ctx(socket.assigns)

    # Each count describes what its button would list: the other active
    # dimensions (search, key result, status filter) stay applied.
    searched =
      Enum.filter(
        hosts,
        &matches?(socket.assigns.q, [&1.name, &1.address, &1.comment, &1.username])
      )

    in_result? =
      &(result == "all" or result_kind(&1, socket.assigns) == String.to_existing_atom(result))

    in_filter? = &matches_filter?(filter, &1, statuses[&1.id], ctx)

    rows =
      searched
      |> Enum.filter(&(in_filter?.(&1) and in_result?.(&1)))
      |> SsmWeb.TableSort.sort(socket.assigns.sort, host_sorters(socket.assigns, statuses))

    result_pool = Enum.filter(searched, in_filter?)

    socket
    |> assign(
      :counts,
      Map.new(@filters, fn key ->
        {key,
         Enum.count(
           searched,
           &(in_result?.(&1) and matches_filter?(key, &1, statuses[&1.id], ctx))
         )}
      end)
    )
    |> assign(:result_counts, %{
      total: length(result_pool),
      kinds: Enum.frequencies_by(result_pool, &result_kind(&1, socket.assigns))
    })
    |> assign(:connections, statuses)
    |> assign(:rows, rows)
    |> assign(:shown, Enum.take(rows, socket.assigns.limit))
    |> assign(:host_count, length(hosts))
  end

  defp host_sorters(assigns, statuses) do
    %{
      "name" => &SsmWeb.TableSort.string(&1.name),
      "address" => &{SsmWeb.TableSort.string(&1.address), &1.port},
      "login" => &SsmWeb.TableSort.string(&1.username),
      "jump" => &SsmWeb.TableSort.string(&1.jump_via && assigns.host_names[&1.jump_via]),
      "access" => &Map.get(assigns.auth_counts, &1.id, 0),
      "status" => &status_rank(statuses[&1.id], assigns.statuses[&1.id]),
      "differences" => &(-(diff_count(assigns.statuses[&1.id]) || -1))
    }
  end

  # what needs attention first: connection errors, then key differences
  # (most first), hosts never checked, hosts in sync, disabled hosts
  defp status_rank(connection, keys) do
    cond do
      HostStatus.error?(connection) -> {0, 0}
      match?({:drift, _, _}, keys) -> {1, -diff_count(keys)}
      connection == :disabled -> {4, 0}
      keys == :synced -> {3, 0}
      true -> {2, 0}
    end
  end

  defp result_kind(%Host{id: id}, %{statuses: statuses, checks: checks}) do
    case statuses[id] do
      :disabled -> :disabled
      :synced -> :synced
      {:drift, _, _} -> :needs_sync
      {:auth_failed, _} -> :auth
      {_error, message} when is_binary(message) -> HostCheck.kind(checks[id]) || :other
      _unchecked_or_loading -> :unchecked
    end
  end

  # counted within the search and the status filter, like the rows they list
  defp filter_options(%{result_counts: %{total: total, kinds: counts}}) do
    Enum.map(@result_filters, fn
      {"all", label} -> {"#{label} (#{total})", "all"}
      {value, label} -> {"#{label} (#{counts[String.to_existing_atom(value)] || 0})", value}
    end)
  end

  defp auth_count(assigns), do: Enum.count(assigns.hosts, &(result_kind(&1, assigns) == :auth))

  defp checkable_count(hosts), do: Enum.count(hosts, &(not &1.disabled))

  defp diff_count({:drift, missing, extra}), do: missing + extra
  defp diff_count(:synced), do: 0
  defp diff_count(_status), do: nil

  attr :status, :any, required: true
  attr :title, :string, default: nil

  defp status_badge(assigns) do
    ~H"""
    <span :if={@status == :loading} class="inline-flex items-center gap-2 text-xs" role="status">
      <span class="skeleton h-3 w-6" aria-hidden="true"></span> Checking…
    </span>
    <span
      :if={@status != :loading}
      class={["badge badge-sm", StatusText.class(@status)]}
      title={@title}
    >{StatusText.label(@status)}</span>
    """
  end

  # The connection badge only when it says more than the key status: a
  # connection test whose answer differs from the last key check.
  defp connection_news?(keys, connection),
    do: StatusText.connection(keys) != StatusText.connection(connection)

  # what the filters read: the revocation-pending marks
  # (`Revocations.pending/1`), the stored key checks, the rated login
  # postures (`Ssm.Posture`) and the key statuses (a connection test does
  # not replace them)
  defp filter_ctx(assigns),
    do: {assigns.pending_revocations, assigns.checks, assigns.postures, assigns.statuses}

  defp matches_filter?("active", host, _status, _ctx), do: not host.disabled
  defp matches_filter?("all", _host, _status, _ctx), do: true
  defp matches_filter?("online", _host, status, _ctx), do: HostStatus.reachable?(status)
  defp matches_filter?("down", _host, status, _ctx), do: match?({:unreachable, _}, status)
  defp matches_filter?("offline", _host, status, _ctx), do: HostStatus.error?(status)
  defp matches_filter?("unknown", _host, status, _ctx), do: status == :unchecked
  defp matches_filter?("disabled", _host, status, _ctx), do: status == :disabled

  defp matches_filter?("unpinned", host, _status, _ctx),
    do: not host.disabled and PinState.of(host) == :unpinned

  defp matches_filter?("changed", _host, status, _ctx), do: match?({:host_key_changed, _}, status)

  defp matches_filter?("pending", host, _status, {pending, _stored, _postures, _keys}),
    do: Map.has_key?(pending, host.id)

  # key differences found by the last key check: what "Sync all" writes
  defp matches_filter?("needs_sync", host, _status, {_pending, _stored, _postures, keys}),
    do: not host.disabled and match?({:drift, _, _}, keys[host.id])

  # a file sshd reads keys from that ssm does not manage (last key check)
  defp matches_filter?("unmanaged", host, _status, {_pending, stored, _postures, _keys}),
    do: Ssm.Diffs.HostCheck.unmanaged?(stored[host.id])

  # login security findings (Ssm.Posture.Rating flags)
  defp matches_filter?(flag, host, _status, {_pending, _stored, postures, _keys})
       when flag in ~w(password_login sudo_all su_root) do
    case postures[host.id] do
      %{flags: flags} -> String.to_existing_atom(flag) in flags
      nil -> false
    end
  end

  defp filter_buttons(assigns) do
    ~H"""
    <button
      :for={{filter, label} <- @filters}
      id={"filter-#{filter}"}
      type="button"
      class={["btn btn-sm", if(@selected == filter, do: "btn-primary", else: "btn-ghost")]}
      aria-pressed={to_string(@selected == filter)}
      phx-click="filter"
      phx-value-filter={filter}
    >
      {label} ({@counts[filter]})
    </button>
    """
  end

  defp new_form(socket) do
    assign(socket,
      # connection user root and port 22 — the overwhelmingly common case
      form: to_form(Hosts.change_host(%Host{}, %{"username" => "root", "port" => "22"})),
      jump_candidates: Hosts.jump_candidates(scope(socket), nil)
    )
  end

  ## Events

  def handle_event("filter", %{"filter" => filter}, socket) when filter in @filters do
    {:noreply, patch_query(socket, %{"filter" => filter})}
  end

  def handle_event("diff-filter", %{"filter" => result}, socket) when result in @results do
    {:noreply, patch_query(socket, %{"result" => result})}
  end

  def handle_event(event, params, socket) when event in ["search", "diff-search"] do
    {:noreply, patch_query(socket, %{"q" => params["q"]})}
  end

  def handle_event("load_more", _params, socket),
    do: {:noreply, socket |> assign(:limit, socket.assigns.limit + @page_size) |> refilter()}

  def handle_event("sort", %{"key" => key}, socket) do
    sort = SsmWeb.TableSort.toggle(socket.assigns.sort, key)
    {:noreply, patch_query(socket, %{"sort" => sort_param(sort)})}
  end

  def handle_event("view-mode", %{"view" => view}, socket) when view in ~w(list cards) do
    {:noreply, patch_query(socket, %{"view" => view})}
  end

  # A host created here has no customer or group, so it would be outside a
  # scoped user's own scope; hosts reach them through Mission Control.
  def handle_event("new", _params, %{assigns: %{global: false}} = socket),
    do: {:noreply, put_flash(socket, :error, @outside_scope)}

  def handle_event("new", _params, socket), do: {:noreply, new_form(socket)}

  def handle_event("cancel", _params, %{assigns: %{setup_form: true}} = socket),
    do: {:noreply, push_patch(socket, to: ~p"/hosts", replace: true)}

  def handle_event("cancel", _params, socket) do
    {:noreply, assign(socket, form: nil)}
  end

  def handle_event("validate", %{"host" => params}, socket) do
    {:noreply, assign(socket, form: HostForm.validate(nil, params))}
  end

  def handle_event("save", _params, %{assigns: %{global: false}} = socket),
    do: {:noreply, put_flash(socket, :error, @outside_scope)}

  # a new host cannot be read yet: its page shows what is left to connect it
  def handle_event("save", %{"host" => params}, socket) do
    case create_host(socket, params) do
      {:ok, host} ->
        {:noreply,
         socket
         |> put_flash(:info, "Host #{host.name} created. Connect it with the steps below.")
         |> push_navigate(to: ~p"/diff?host_id=#{host.id}")}

      {:error, %Ecto.Changeset{} = changeset} ->
        {:noreply, assign(socket, form: to_form(changeset))}

      {:error, reason} ->
        {:noreply, socket |> assign(form: nil) |> put_flash(:error, host_error(reason))}
    end
  end

  def handle_event("test_connection", %{"id" => id}, socket) do
    case Hosts.get_host(scope(socket), parse_id(id)) do
      nil ->
        {:noreply, put_flash(socket, :error, "Host not found.")}

      %Host{disabled: true} = host ->
        {:noreply, put_flash(socket, :error, "Host #{host.name} is disabled.")}

      host ->
        target = Hosts.target_for(host)

        {:noreply,
         socket
         |> assign(:testing_id, host.id)
         |> start_async(:test_connection, fn -> {host, Ssm.Ssh.connect(target)} end)}
    end
  end

  def handle_event("refresh_all", _params, %{assigns: %{refreshing: true}} = socket),
    do: {:noreply, socket}

  def handle_event("refresh_all", _params, socket) do
    # re-read through the scope: the listed rows may be stale
    case refresh_targets(listed_hosts(socket)) do
      [] ->
        {:noreply, put_flash(socket, :error, "No enabled host to refresh in this list.")}

      targets ->
        {:noreply,
         socket
         |> assign(refreshing: true, refresh_done: 0, refresh_total: length(targets))
         |> assign(:refresh_ids, Enum.map(targets, &elem(&1, 0)))
         |> start_refresh(targets)}
    end
  end

  # Login security of every enabled host in this list (`Ssm.Posture`,
  # read only); viewers are refused by `SsmWeb.ReadOnly`.
  def handle_event("posture_check_all", %{"scope" => "all"}, socket) do
    {:noreply, SsmWeb.PostureCheckAll.start(socket, Hosts.list_hosts(scope(socket)))}
  end

  def handle_event("posture_check_all", _params, socket) do
    hosts = listed_hosts(socket)
    {:noreply, SsmWeb.PostureCheckAll.start(socket, hosts)}
  end

  # Pins every enabled host, so only for users who see every host.
  def handle_event("pin_host_keys", _params, %{assigns: %{global: false}} = socket),
    do: {:noreply, put_flash(socket, :error, @outside_scope)}

  def handle_event("pin_host_keys", _params, socket) do
    actor = socket.assigns.current_user.actor

    {:noreply,
     socket
     |> assign(:pinning, true)
     |> start_async(:pin_host_keys, fn -> Hosts.pin_host_keys_now(actor: actor) end)}
  end

  # each host's result is shown the moment it is known (the diff page's
  # streaming pattern), not after the whole batch
  def handle_info({:refresh_result, host_id, result}, socket) do
    {:noreply,
     socket
     |> update(:refresh_done, &(&1 + 1))
     |> update(:tested_at, &Map.put(&1, host_id, DateTime.utc_now()))
     |> update(:conn_results, &Map.put(&1, host_id, result))
     |> queue_refilter()}
  end

  def handle_info(:refilter, socket),
    do: {:noreply, socket |> assign(:refilter_queued, false) |> refilter()}

  # Results of "Test connections" arrive one per host; the results already
  # waiting are taken in first, then the list is rebuilt once (refilter reads
  # the whole status cache and sorts), not once per host.
  defp queue_refilter(%{assigns: %{selected: %Host{}}} = socket), do: socket
  defp queue_refilter(%{assigns: %{refilter_queued: true}} = socket), do: socket

  defp queue_refilter(socket) do
    send(self(), :refilter)
    assign(socket, :refilter_queued, true)
  end

  def handle_async(:refresh_all, {:ok, :done}, socket) do
    {online, offline} = refresh_counts(socket)

    {:noreply,
     socket
     |> assign(:refreshing, false)
     |> refilter()
     |> put_flash(
       # some unreachable hosts are a normal fleet state, not an error
       if(online == 0 and offline > 0, do: :error, else: :info),
       "Tested #{online + offline} hosts: #{online} online, #{offline} unreachable."
     )}
  end

  def handle_async(:refresh_all, {:exit, reason}, socket) do
    {:noreply,
     socket
     |> assign(:refreshing, false)
     |> put_flash(:error, ErrorText.crashed("Testing connections", reason))}
  end

  def handle_async(:pin_host_keys, {:ok, report}, socket) do
    {:noreply,
     socket
     |> assign(:pinning, false)
     |> put_flash(if(report.failed == [], do: :info, else: :error), pin_summary(report))
     |> update(:hosts, fn hosts ->
       fresh = Map.new(Hosts.list_hosts(scope(socket)), &{&1.id, &1})
       for host <- hosts, fresh[host.id], do: fresh[host.id]
     end)
     |> load_metadata()
     |> refilter()}
  end

  def handle_async(:pin_host_keys, {:exit, reason}, socket) do
    {:noreply,
     socket
     |> assign(:pinning, false)
     |> put_flash(:error, ErrorText.crashed("Pinning host keys", reason))}
  end

  def handle_async(:test_connection, {:ok, {host, result}}, socket) do
    socket =
      socket
      |> assign(:testing_id, nil)
      |> update(:tested_at, &Map.put(&1, host.id, DateTime.utc_now()))

    socket = put_conn_result(socket, host.id, HostStatus.from_connection(result))

    case socket.assigns.conn_results[host.id] do
      :reachable ->
        {:noreply, put_flash(socket, :info, "Connection to #{host.name} succeeded.")}

      {_tag, message} ->
        {:noreply, put_flash(socket, :error, "Connection to #{host.name} failed: #{message}")}
    end
  end

  def handle_async(:test_connection, {:exit, reason}, socket) do
    {:noreply,
     socket
     |> assign(:testing_id, nil)
     |> put_flash(:error, ErrorText.crashed("The connection test", reason))}
  end

  defp put_conn_result(socket, host_id, result) do
    socket
    |> update(:conn_results, &Map.put(&1, host_id, result))
    |> refilter()
  end

  ## Test connections (all listed hosts)

  # every enabled host the current filter lists; disabled hosts are never
  # contacted (rule #4), whatever the filter shows
  defp listed_hosts(socket) do
    ids = MapSet.new(socket.assigns.rows, & &1.id)
    socket |> scope() |> Hosts.list_hosts() |> Enum.filter(&MapSet.member?(ids, &1.id))
  end

  defp refresh_targets(rows) do
    rows
    |> Enum.reject(& &1.disabled)
    |> Enum.map(&{&1.id, Hosts.target_for(&1)})
  end

  defp start_refresh(socket, targets) do
    parent = self()
    concurrency = check_concurrency()

    start_async(socket, :refresh_all, fn ->
      targets
      |> Task.async_stream(
        fn {id, target} ->
          send(parent, {:refresh_result, id, HostStatus.from_connection(Ssm.Ssh.connect(target))})
        end,
        max_concurrency: concurrency,
        ordered: false,
        timeout: :infinity
      )
      |> Stream.run()

      :done
    end)
  end

  # SSH_CONCURRENCY (default 32), as the diff page's checks
  defp check_concurrency do
    Application.get_env(:ssm, :ssh, [])
    |> Keyword.get(:check_concurrency, 32)
  end

  defp refresh_counts(%{assigns: %{refresh_ids: ids, conn_results: results}}) do
    ids
    |> Enum.map(&results[&1])
    |> Enum.reduce({0, 0}, fn status, {on, off} ->
      cond do
        status == :reachable -> {on + 1, off}
        HostStatus.error?(status) -> {on, off + 1}
        true -> {on, off}
      end
    end)
  end

  # "checked … ago": a test on this page wins over the stored key check
  defp checked_label(host_id, tested_at, stored) do
    case {tested_at[host_id], stored[host_id]} do
      {%DateTime{}, _} -> "checked just now"
      {nil, %{checked_at: %DateTime{} = at}} -> "checked #{ago(at)}"
      _ -> "never checked"
    end
  end

  defp ago(at) do
    seconds = max(DateTime.diff(DateTime.utc_now(), at), 0)

    cond do
      seconds < 60 -> "just now"
      seconds < 3600 -> "#{div(seconds, 60)} min ago"
      seconds < 86_400 -> "#{div(seconds, 3600)} h ago"
      true -> "#{div(seconds, 86_400)} d ago"
    end
  end

  ## Helpers

  defp pin_summary(%{pinned: pinned, already: already, failed: failed}) do
    base =
      "Pinned #{length(pinned)} host key(s); #{length(already)} already pinned."

    case failed do
      [] ->
        base

      _ ->
        {shown, rest} = Enum.split(failed, 3)

        details =
          Enum.map_join(shown, "; ", fn {name, reason} -> "#{name}: #{pin_error(reason)}" end)

        more =
          if rest == [], do: "", else: "; and #{length(rest)} more (filter Unreachable)"

        base <> " Failed (still unpinned or changed): " <> details <> more
    end
  end

  defp pin_error({:host_key_changed, %{pinned: pinned, offered: offered}}),
    do: "host key changed (pinned #{pinned}, offered #{offered.fingerprint})"

  defp pin_error({_code, message}) when is_binary(message), do: message
  defp pin_error(reason), do: ErrorText.reason(reason)

  defp parse_id(id) do
    case Integer.parse(to_string(id)) do
      {id, ""} -> id
      _ -> nil
    end
  end

  defp create_host(socket, params) do
    with {:ok, host} <- Hosts.create_host(HostForm.save_params(params, socket.assigns.admin)) do
      log_host_activity(socket, :create, host)
      {:ok, host}
    end
  end

  defp actor(socket), do: socket.assigns.current_user.actor

  defp host_error(reason), do: HostForm.error_text(reason)

  defp log_host_activity(socket, action, host), do: Entries.host(action, host, actor(socket))

  defp status_title(:disabled), do: "Disabled — all SSH operations blocked"
  defp status_title(:unchecked), do: "Check keys or test the SSH connection"
  defp status_title(:loading), do: "Checking keys"
  defp status_title({:auth_failed, message}), do: "The host refused ssm's key: #{message}"

  defp status_title({:host_key_changed, message}),
    do: "The host presented a different host key than the pinned one: #{message}"

  defp status_title({:unreachable, message}), do: message
  defp status_title(_reachable), do: "Reachable (last key check or connection test)"

  # Host-key pin: unpinned / pre-seeded (not confirmed) / confirmed.
  attr :host, Host, required: true

  defp pin_icon(assigns) do
    assigns = assign(assigns, :state, PinState.of(assigns.host))

    ~H"""
    <span
      data-pin-state={@state}
      data-pinned={@state != :unpinned}
      title={PinState.title(@host)}
    >
      <.icon name={pin_icon_name(@state)} class={["size-3.5", pin_icon_class(@state)]} />
    </span>
    """
  end

  defp pin_icon_name(:unpinned), do: "hero-lock-open"
  defp pin_icon_name(_pinned), do: "hero-finger-print"

  defp pin_icon_class(:unpinned), do: "text-warning"
  defp pin_icon_class(:preseeded), do: "opacity-30"
  defp pin_icon_class(:confirmed), do: "opacity-60"

  # Non-root login: reduced functionality, explained in the tooltip.
  attr :host, Host, required: true

  defp limited_badge(assigns) do
    ~H"""
    <span
      :if={Hosts.limited?(@host)}
      data-limited
      class="badge badge-warning badge-xs align-middle"
      title={Hosts.limited_reason(@host)}
    >
      limited
    </span>
    """
  end

  # ADR-0012 §6: a grant reconcile removed access here; the keys stay on the
  # host until a sync succeeds.
  attr :host, :map, required: true
  attr :rated, :any, default: nil

  # the host's worst login security finding (Ssm.Posture), links to its section
  defp posture_badge(assigns) do
    ~H"""
    <.link
      :if={@rated && !@host.disabled}
      id={"posture-badge-#{@host.id}"}
      navigate={host_security_path(@host.id)}
      class={["badge badge-sm whitespace-nowrap", SsmWeb.LoginPosture.badge(@rated.worst)]}
      title={posture_title(@rated)}
    >
      {SsmWeb.LoginPosture.worst_text(@rated)}
    </.link>
    <span :if={!@rated && !@host.disabled} class="text-xs opacity-70">Not checked</span>
    """
  end

  # the accounts behind the worst finding, for the hover
  defp posture_title(%{accounts: accounts}) do
    accounts
    |> Enum.map(fn a ->
      [{"SSH password", a.ssh}, {"su", a.su}, {"sudo", a.sudo}]
      |> Enum.filter(fn {_what, c} -> serious?(c) end)
      |> Enum.map_join(", ", fn {what, c} -> "#{what} #{c.text}" end)
      |> then(&{a.login, &1})
    end)
    |> Enum.reject(fn {_login, text} -> text == "" end)
    |> Enum.map_join("; ", fn {login, text} -> "#{login}: #{text}" end)
    |> case do
      "" -> "No open password login, su to root or sudo finding"
      text -> text
    end
  end

  # an open (not acknowledged) critical or warning finding
  defp serious?(cell), do: Ssm.Posture.Rating.open?(cell) and cell.level in [:critical, :warning]

  attr :pending, :any, default: nil
  attr :host, Host, required: true

  defp revocation_badge(assigns) do
    ~H"""
    <.link
      :if={@pending}
      id={"revocation-pending-#{@host.id}"}
      navigate={~p"/diff?host_id=#{@host.id}"}
      class="badge badge-warning badge-sm whitespace-nowrap align-middle"
      title={"Pending sync (#{@pending.reason}, #{ago(@pending.inserted_at)}): access was removed in ssm; the keys stay on the host until a sync, or a read that finds nothing revoked left"}
      aria-label={"Pending sync (#{@pending.reason}, #{ago(@pending.inserted_at)}): access was removed in ssm; the keys stay on the host until a sync, or a read that finds nothing revoked left"}
    >
      pending sync · {ago(@pending.inserted_at)}
    </.link>
    """
  end

  ## Render

  def workspace(assigns) do
    assigns =
      assign(assigns,
        drifting: SyncConfirm.drifting_count(assigns.hosts, assigns.statuses),
        visible_drift: SyncConfirm.drifting_count(assigns.rows, assigns.statuses),
        listed_count: checkable_count(assigns.rows),
        checking: Enum.count(assigns.statuses, fn {_, status} -> status == :loading end),
        enabled_count: checkable_count(assigns.hosts),
        has_jump: Enum.any?(assigns.hosts, & &1.jump_via),
        quick_filters: @quick_filters,
        extra_filters: @extra_filters,
        extra_ids: Enum.map(@extra_filters, &elem(&1, 0)),
        labels: Map.new(@extra_filters)
      )

    ~H"""
    <.header>
      Hosts
      <:subtitle>Compare keys and sync access.</:subtitle>
      <:actions :if={@host_count > 0 && @current_user.role != "viewer"}>
        <details
          id="host-tools"
          class="relative"
          data-popover
          phx-mounted={JS.ignore_attributes(["open"])}
        >
          <summary class="btn list-none">
            <.icon name="hero-wrench-screwdriver" class="size-4" /> Tools
            <.icon name="hero-chevron-down" class="size-3" />
          </summary>
          <div class="tools-panel">
            <span class="nav-group">Filtered hosts</span>
            <.button
              id="refresh-all"
              phx-click="refresh_all"
              disabled={@refreshing or @listed_count == 0}
              data-confirm={"Refresh #{@listed_count} hosts? ssm connects to each over SSH and reads nothing but the connection/host key — nothing is written."}
              title="Test the SSH connection of every enabled host in this list"
            >
              <.icon
                name="hero-arrow-path"
                class={["size-4", @refreshing && "motion-safe:animate-spin"]}
              />
              <%= if @refreshing do %>
                Refreshing {@refresh_done}/{@refresh_total}
              <% else %>
                Test connections ({@listed_count})
              <% end %>
            </.button>
            <SsmWeb.PostureCheckAll.check_button
              id={
                if @live_action == :diff && @listed_count < @enabled_count,
                  do: "posture-check-listed",
                  else: "posture-check-all"
              }
              count={@listed_count}
              checking={@posture_all_running}
              done={@posture_all_done}
              total={@posture_all_total}
            />
            <span :if={@global || @listed_count < @enabled_count} class="nav-group">All enabled hosts</span>
            <SsmWeb.PostureCheckAll.check_button
              :if={@listed_count < @enabled_count}
              id={if @live_action == :diff, do: "posture-check-all", else: "posture-check-enabled"}
              scope="all"
              count={@enabled_count}
              checking={@posture_all_running}
              done={@posture_all_done}
              total={@posture_all_total}
            />
            <.button
              :if={@global}
              id="pin-host-keys"
              phx-click="pin_host_keys"
              disabled={@pinning}
              data-confirm="Connect to every enabled host without a pinned SSH host key and trust the key it presents now (trust on first use)?"
              title="Pin SSH host keys of all enabled hosts that are not pinned yet"
            >
              <.icon
                name={if @pinning, do: "hero-arrow-path", else: "hero-finger-print"}
                class={["size-4", @pinning && "motion-safe:animate-spin"]}
              /> Pin host keys
            </.button>
          </div>
        </details>
        <.button
          id="recheck-all"
          phx-click="recheck"
          disabled={@syncing || @checking > 0 || @enabled_count == 0}
          data-confirm={"Check all #{@enabled_count} hosts? ssm connects to each over SSH and reads its authorized_keys (nothing is written)."}
        >
          <.icon
            name="hero-arrow-path"
            class={["size-4", @checking > 0 && "motion-safe:animate-spin"]}
          />
          {if @checking > 0, do: "Checking keys (#{@checking})", else: "Check all keys"}
        </.button>
        <.button
          id="sync-all"
          phx-click="sync_all"
          disabled={@syncing or @checking > 0 or @drifting == 0}
          title="Sync every enabled host with key differences, including hosts outside the filter"
          data-confirm={SyncConfirm.all(@hosts, @statuses, @checks)}
          data-confirm-type={"sync #{@drifting}"}
          data-confirm-label="Sync all"
        >
          <.icon
            name="hero-cloud-arrow-up"
            class={["size-4", @syncing && "motion-safe:animate-spin"]}
          /> Sync all ({@drifting})
        </.button>
        <.button :if={@global} id="new-host" variant="primary" phx-click="new">
          <.icon name="hero-plus" class="size-4" /> New host
        </.button>
      </:actions>
    </.header>

    <.empty_state :if={@host_count == 0} id="hosts-empty" icon="hero-server">
      <%= if @global && @current_user.role != "viewer" do %>
        Add your first host. You’ll verify its SSH key before connecting.
      <% else %>
        No hosts in your scope yet. Ask an administrator to assign a host.
      <% end %>
      <:action :if={@global && @current_user.role != "viewer"}>
        <.button id="new-host" variant="primary" phx-click="new">
          <.icon name="hero-plus" class="size-4" /> New host
        </.button>
      </:action>
    </.empty_state>

    <div
      :if={@listed_count < @enabled_count && @current_user.role != "viewer"}
      id="sync-all-scope"
      class="scope-notice"
    >
      <.icon name="hero-information-circle" class="size-5 shrink-0" />
      <span>
        “Check all keys” reads all {@enabled_count} enabled {if @enabled_count == 1,
          do: "host",
          else: "hosts"}.
        <strong :if={@drifting > @visible_drift}>
          Sync all includes {@drifting - @visible_drift} {if @drifting - @visible_drift == 1,
            do: "host",
            else: "hosts"} outside this filter.
        </strong>
      </span>
    </div>
    <p
      :if={@refreshing || @posture_all_running || @pinning || @checking > 0}
      role="status"
      class="flex items-center gap-3 text-sm"
    >
      <span class="loading loading-spinner loading-sm text-primary" aria-hidden="true"></span>
      <span :if={@checking > 0}>Waiting for key checks on {@checking} {if @checking == 1,
        do: "host",
        else: "hosts"}…</span>
      <span :if={@refreshing}>Testing connections {@refresh_done}/{@refresh_total}</span>
      <span :if={@posture_all_running}>Checking login security {@posture_all_done}/{@posture_all_total}</span>
      <span :if={@pinning}>Pinning host keys…</span>
    </p>
    <div :if={@host_count > 0} class="host-toolbar">
      <.list_search
        id={if @live_action == :diff, do: "diff-search", else: "hosts-search"}
        q={@q}
        placeholder="Search hosts, logins or comments"
      />
      <form id="diff-filter" phx-change="diff-filter">
        <select name="filter" class="select select-sm w-full" aria-label="Filter by key check">
          {Phoenix.HTML.Form.options_for_select(filter_options(assigns), @result)}
        </select>
      </form>
      <.view_toggle id="hosts-view" view={@view} />
    </div>
    <div :if={@host_count > 0} id="host-filters">
      <.filter_buttons filters={@quick_filters} selected={@filter} counts={@counts} />
      <details
        id="host-more-filters"
        data-popover
        class="relative"
        phx-mounted={JS.ignore_attributes(["open"])}
      >
        <summary class={["btn btn-sm", @filter in @extra_ids && "btn-primary"]}>
          <.icon name="hero-adjustments-horizontal" class="size-4" />
          {Map.get(@labels, @filter, "More filters")}
        </summary>
        <div class="tools-panel">
          <.filter_buttons filters={@extra_filters} selected={@filter} counts={@counts} />
        </div>
      </details>
      <span id="hosts-count" class="text-sm opacity-70 lg:ml-auto" role="status">
        {length(@rows)} of {@host_count} {if @host_count == 1, do: "host", else: "hosts"}
      </span>
      <.link
        :if={@q || @result != "all" || @filter != @default_filter}
        id="clear-host-filters"
        class="link text-sm"
        patch={if @view == "cards", do: ~p"/hosts?view=cards", else: ~p"/hosts"}
      >Clear filters</.link>
    </div>

    <div
      :if={auth_count(assigns) > 0 && @result != "auth"}
      id="key-not-accepted"
      class="alert alert-warning alert-soft py-2 text-sm"
    >
      <.icon name="hero-key" class="size-4" />
      <span>{auth_count(assigns)} {if auth_count(assigns) == 1, do: "host", else: "hosts"} rejected SSM’s key at the last check.</span>
      <.link patch={~p"/hosts?result=auth"} class="btn btn-ghost btn-sm">Show hosts</.link>
    </div>
    <div :if={@checking > 0 && @rows == []} class="grid gap-3" aria-hidden="true">
      <div :for={_ <- 1..min(@checking, 4)} class="skeleton h-12 w-full"></div>
    </div>
    <.empty_state
      :if={@host_count > 0 and @rows == [] and @checking == 0}
      id="hosts-no-match"
      icon="hero-magnifying-glass"
    >
      No hosts match your search and filters.
      <:action><.button patch={~p"/hosts?filter=all"}>Show all hosts</.button></:action>
    </.empty_state>

    <ul :if={@view == "cards" and @rows != []} class="grid gap-2 sm:grid-cols-2 lg:grid-cols-3">
      <li
        :for={host <- @shown}
        id={"host-card-#{host.id}"}
        class="rounded-box bg-base-200 px-4 py-3"
      >
        <div class="flex items-center justify-between gap-2">
          <span class="min-w-0">
            <.host_link id={host.id} name={host.name} class="block truncate font-medium" />
            <span class="block truncate text-xs opacity-60">{host.address}:{host.port}</span>
          </span>
          <span
            class={["badge badge-sm flex-none", StatusText.connection_class(@connections[host.id])]}
            title={status_title(@connections[host.id])}
          >
            {StatusText.connection(@connections[host.id])}
          </span>
        </div>
        <div class="mt-1 flex flex-wrap items-center gap-x-3 gap-y-0.5 text-xs opacity-70">
          <span>login {host.username}</span>
          <.limited_badge host={host} />
          <.revocation_badge host={host} pending={@pending_revocations[host.id]} />
          <.posture_badge host={host} rated={@postures[host.id]} />
          <span :if={host.jump_via}>via {Map.get(@host_names, host.jump_via)}</span>
          <span :if={not host.disabled} id={"card-checked-#{host.id}"}>
            {checked_label(host.id, @tested_at, @checks)}
          </span>
          <.link
            navigate={~p"/access?host_id=#{host.id}"}
            class="link link-hover"
            title={"View access on #{host.name}"}
            aria-label="Access on this host"
          >
            {access_entries(Map.get(@auth_counts, host.id, 0))}
          </.link>
        </div>
        <p :if={host.comment} class="mt-1 truncate text-xs opacity-60">{host.comment}</p>
        <div id={"diff-host-#{host.id}"} class="mt-3 flex items-center gap-2 text-sm">
          Keys <.status_badge status={@statuses[host.id]} />
        </div>
        <div class="mt-2 flex flex-wrap gap-1">
          <.host_actions
            host={host}
            testing_id={@testing_id}
            syncing={@syncing}
            status={@statuses[host.id]}
          />
        </div>
      </li>
    </ul>

    <div :if={@view == "list" and @rows != []} class="overflow-x-auto">
      <.table
        id="hosts"
        rows={@shown}
        sort={@sort}
        row_id={&"hosts-#{&1.id}"}
        row_item={&Function.identity/1}
      >
        <:col :let={host} label="Name" sort="name">
          <.host_link :if={@live_action == :hosts} id={host.id} name={host.name} class="font-medium" />
          <button
            :if={@live_action == :diff}
            id={"diff-open-#{host.id}"}
            class="link link-hover font-medium"
            phx-click="select"
            phx-value-id={host.id}
          >{host.name}</button>
          <.pin_icon host={host} />
          <p :if={host.comment} class="text-xs opacity-60">{host.comment}</p>
        </:col>
        <:col :let={host} label="Address" sort="address">
          <span title={"#{host.address}:#{host.port}"}>{host.address}:<span class="whitespace-nowrap">{host.port}</span></span>
        </:col>
        <:col :let={host} label="SSH login" sort="login">
          {host.username} <.limited_badge host={host} />
        </:col>
        <:col :let={host} :if={@has_jump} label="Jump via" sort="jump">
          {(host.jump_via && Map.get(@host_names, host.jump_via)) || "—"}
        </:col>
        <:col :let={host} label="Access" sort="access">
          <.link
            navigate={~p"/access?host_id=#{host.id}"}
            class="link link-hover tabular-nums"
            title={"View access on #{host.name}"}
            aria-label="Access on this host"
          >
            {Map.get(@auth_counts, host.id, 0)}
          </.link>
        </:col>
        <:col :let={host} label="Login security">
          <.posture_badge host={host} rated={@postures[host.id]} />
          <span :if={host.disabled} class="opacity-60">—</span>
        </:col>
        <:col :let={host} label="Status" sort="status">
          <div id={"diff-row-#{host.id}"}>
            <div class="flex flex-wrap items-center gap-1">
              <.status_badge status={@statuses[host.id]} title={status_title(@statuses[host.id])} />
              <span :if={diff_count(@statuses[host.id])} class="sr-only">{diff_count(
                @statuses[host.id]
              )} difference(s)</span>
              <.link
                :if={connection_news?(@statuses[host.id], @connections[host.id])}
                id={"conn-#{host.id}"}
                navigate={host_path(host.id)}
                class={["badge badge-sm", StatusText.connection_class(@connections[host.id])]}
                title={"Connection test: " <> status_title(@connections[host.id])}
                aria-label={"Connection test: " <> status_title(@connections[host.id])}
              >
                {StatusText.connection(@connections[host.id])}
              </.link>
              <.revocation_badge host={host} pending={@pending_revocations[host.id]} />
            </div>
            <p
              :if={
                not host.disabled && @statuses[host.id] != :loading &&
                  (@tested_at[host.id] || @checks[host.id])
              }
              id={"checked-#{host.id}"}
              class="text-xs opacity-60"
            >
              {checked_label(host.id, @tested_at, @checks)}
            </p>
          </div>
        </:col>
        <:action :let={host}>
          <.host_actions
            host={host}
            testing_id={@testing_id}
            syncing={@syncing}
            status={@statuses[host.id]}
          />
        </:action>
      </.table>
    </div>

    <div :if={length(@rows) > @page_size} class="flex items-center gap-3 text-sm">
      <span id="hosts-position" class="opacity-70">{length(@shown)} of {length(@rows)}</span>
      <.button :if={length(@shown) < length(@rows)} id="hosts-more" phx-click="load_more">
        Show {min(@page_size, length(@rows) - length(@shown))} more
      </.button>
    </div>

    <.modal :if={@form} id="host-modal" on_cancel={JS.push("cancel")}>
      <:title>New host</:title>
      <HostForm.host_form
        form={@form}
        editing={nil}
        jump_candidates={@jump_candidates}
        admin={@admin}
        global={@global}
      />
    </.modal>
    """
  end

  attr :host, :any, required: true
  attr :testing_id, :any, required: true
  attr :syncing, :boolean, required: true
  attr :status, :any, required: true

  defp host_actions(assigns) do
    ~H"""
    <.link
      id={"diff-link-#{@host.id}"}
      navigate={~p"/diff?host_id=#{@host.id}"}
      class="btn btn-ghost btn-xs"
      title="Open the host: its keys, sync and settings"
      aria-label={"Open #{@host.name}"}
    >
      <.icon name="hero-arrow-top-right-on-square" class="size-4" /><span class="md:hidden">Open</span>
    </.link>
    <button
      id={"test-host-#{@host.id}"}
      class="btn btn-ghost btn-xs"
      phx-click="test_connection"
      phx-value-id={@host.id}
      disabled={@host.disabled or @testing_id != nil}
      title="Test SSH connection"
      aria-label="Test SSH connection"
    >
      <.icon
        name={
          if @testing_id == @host.id,
            do: "hero-arrow-path",
            else: "hero-signal"
        }
        class={["size-4", @testing_id == @host.id && "motion-safe:animate-spin"]}
      /><span class="md:hidden">Test</span>
    </button>
    <button
      id={"recheck-row-#{@host.id}"}
      class="btn btn-ghost btn-xs"
      phx-click="recheck-row"
      phx-value-id={@host.id}
      disabled={@host.disabled || @status == :loading}
      title="Check this host (reads it over SSH)"
      aria-label="Check this host (reads it over SSH)"
    >
      <.icon
        name="hero-arrow-path"
        class={["size-4", @status == :loading && "motion-safe:animate-spin"]}
      /><span class="md:hidden">Check keys</span>
    </button>
    <button
      id={"sync-row-#{@host.id}"}
      class={["btn btn-xs", if(match?({:drift, _, _}, @status), do: "btn-primary", else: "btn-ghost")]}
      phx-click="sync-row"
      phx-value-id={@host.id}
      disabled={@host.disabled || @syncing || @status == :loading}
      data-confirm={SyncConfirm.host(@host, @status)}
      title="Sync this host"
      aria-label="Sync this host"
    >
      <.icon name="hero-cloud-arrow-up" class="size-4" /> Sync
    </button>
    """
  end
end
