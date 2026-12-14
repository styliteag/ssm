defmodule SsmWeb.AuthorizationsLive do
  @moduledoc """
  Access page (`/access`) in three views (`?view=list|matrix|stats`). One
  access entry = an SSH user may log in as a login on a host; a grant (page
  `/grants`) is the rule that creates such entries on all hosts of a customer
  or host group.

    * list — entries filterable by user or host (`?user_id=` / `?host_id=`),
      add/edit modal, delete, bulk add (users × hosts cross product,
      existing entries skipped), CSV export honoring the filters
    * matrix — users × hosts grid per login account (`?login=`, sorted by
      usage, smart default root-or-most-used, `all` is view-only counts),
      cell click toggles the entry, `?authorized=1` hides users without access;
      a certificate authority's cell opens a dialog for its principals
      (add, change, revoke), `?kind=keys|ca` shows only users with keys or
      only certificate authorities
    * stats — totals plus hosts-by-user-access and users-by-host-access
      rankings
  """

  use SsmWeb, :live_view

  alias Ssm.Activity
  alias Ssm.Activity.{Actions, Entries}
  alias Ssm.Authorizations
  alias Ssm.Authorizations.Authorization
  alias Ssm.Grants
  alias Ssm.Hosts
  alias Ssm.Users
  alias SsmWeb.AccessMatrix
  alias SsmWeb.AccessMatrixComponents
  alias SsmWeb.Layouts
  alias SsmWeb.PrincipalMatrixComponents

  import SsmWeb.PrincipalPicker

  @impl true
  def mount(_params, _session, socket) do
    {:ok,
     assign(socket,
       page_title: "Access",
       form: nil,
       editing: nil,
       bulk: nil,
       matrix_cert: nil,
       matrix_principals: %{},
       principal_sources: %{},
       principal_cas: [],
       principal_ca: nil,
       principal_ca_rows: %{},
       matrix_opts: AccessMatrix.parse(%{}),
       matrix_login: nil,
       rows_limit: nil,
       cols_limit: nil,
       auth_sort: nil,
       auth_search: ""
     )}
  end

  @view_modes ~w(list matrix principals stats)

  @grant_row "This access comes from a grant and is read-only here; " <>
               "change or delete the grant instead."

  @grant_takeover "A grant covers this SSH user and login without this row's restrictions; " <>
                    "removing or moving the row would drop them. Remove the restrictions " <>
                    "first or delete the grant."

  @impl true
  def handle_params(params, _uri, socket) do
    view = if params["view"] in @view_modes, do: params["view"], else: "list"

    {:noreply,
     socket
     |> assign(:view, view)
     |> assign(:filter_user_id, parse_id(params["user_id"]))
     |> assign(:filter_host_id, parse_id(params["host_id"]))
     |> assign(:users, Users.list_users())
     |> assign(:ca_ids, Ssm.Certs.ca_ids())
     |> assign(:principals, Ssm.Certs.list_principals())
     |> assign(:hosts, Hosts.list_hosts(scope(socket)))
     |> assign(:matrix_login_param, params["login"])
     |> assign(:matrix_opts, AccessMatrix.parse(params))
     |> assign(:rows_limit, nil)
     |> assign(:cols_limit, nil)
     |> assign(:auth_search, params["q"] || "")
     |> assign(:query, params)
     |> reload_authorizations()
     |> open_new_from_link(params["new"])}
  end

  # ?new=1 (e.g. "Add access" on an SSH user's page): the form opens with the
  # user and host of the link already chosen. Viewers get the list only.
  defp open_new_from_link(socket, "1") do
    if read_only?(socket.assigns.current_user), do: socket, else: new_form(socket)
  end

  defp open_new_from_link(socket, _new), do: socket

  # Host-bearing reads and writes go through the user's scope (ADR-0012):
  # rows on out-of-scope hosts are invisible and act as missing.
  defp scope(socket), do: Ssm.Scope.of(socket.assigns.current_user)

  # permissive authorized_keys options are admin-only (Options.validate_role/2)
  defp role(socket), do: [role: socket.assigns.current_user.role]

  # ids from client events: a positive 64-bit row id, anything else is "not found"
  @max_id 9_223_372_036_854_775_807

  defp parse_id(value) when not is_binary(value), do: nil

  defp parse_id(value) do
    case Integer.parse(value) do
      {id, ""} when id in 1..@max_id -> id
      _ -> nil
    end
  end

  # The matrix reads lean `{user, host, login}` entries; the list and stats
  # views read the full rows (with user and host).
  defp reload_authorizations(%{assigns: %{view: "matrix"}} = socket), do: reload_matrix(socket)

  defp reload_authorizations(%{assigns: %{view: "principals"}} = socket),
    do: reload_principal_matrix(socket)

  defp reload_authorizations(socket) do
    opts =
      Enum.reject(
        [user_id: socket.assigns.filter_user_id, host_id: socket.assigns.filter_host_id],
        fn {_k, v} -> is_nil(v) end
      )

    authorizations =
      socket
      |> scope()
      |> Authorizations.list_authorizations(opts)
      |> search_authorizations(socket.assigns.auth_search)
      |> SsmWeb.TableSort.sort(socket.assigns.auth_sort, auth_sorters())

    socket
    |> assign(:authorization_count, length(authorizations))
    |> assign(:all_authorizations, Authorizations.list_authorizations(scope(socket), []))
    |> assign(
      :grant_labels,
      Grants.labels(scope(socket), for(a <- authorizations, a.grant_id, do: a.grant_id))
    )
    |> stream(:authorizations, authorizations, reset: true)
  end

  defp search_authorizations(authorizations, search) do
    case search |> String.trim() |> String.downcase() do
      "" ->
        authorizations

      needle ->
        Enum.filter(authorizations, fn auth ->
          [
            user_label(auth),
            host_label(auth),
            auth.login,
            auth.options,
            auth.comment,
            Enum.join(auth.principals || [], " ")
          ]
          |> Enum.any?(&(is_binary(&1) and String.contains?(String.downcase(&1), needle)))
        end)
    end
  end

  defp auth_sorters do
    %{
      "user" => &SsmWeb.TableSort.string(user_label(&1)),
      "host" => &SsmWeb.TableSort.string(host_label(&1)),
      "login" => &SsmWeb.TableSort.string(&1.login),
      "options" => &SsmWeb.TableSort.string(&1.options),
      "comment" => &SsmWeb.TableSort.string(&1.comment)
    }
  end

  defp reload_matrix(socket) do
    entries = Authorizations.access_entries(scope(socket))
    accounts = login_accounts(entries)
    login = pick_login(socket.assigns.matrix_login_param, accounts)

    socket
    |> assign(:authorization_count, length(entries))
    |> assign(:matrix_entries, entries)
    |> assign(:matrix_principals, Authorizations.principals_by_entry(scope(socket)))
    |> assign(:login_accounts, accounts)
    |> assign(:matrix_login, login)
    |> assign(:matrix_customers, customer_names(socket))
    |> build_matrix()
  end

  # Principals x hosts: one entry per principal of a certificate authority's
  # row, so a cell counts the authorities that give it there. The logins are
  # those of every access entry (a first certificate access needs one), counted
  # by principal entries; the selected authority's rows drive the editing.
  defp reload_principal_matrix(socket) do
    by_entry = Authorizations.principals_by_entry(scope(socket))

    entries =
      for {{_user_id, host_id, login}, names} <- by_entry,
          name <- names,
          do: {name, host_id, login}

    accounts = principal_login_accounts(Authorizations.access_entries(scope(socket)), entries)
    login = pick_login(socket.assigns.matrix_login_param, accounts)

    cas =
      socket.assigns.users
      |> Enum.filter(&AccessMatrix.ca?/1)
      |> Enum.sort_by(&String.downcase(&1.username))

    ca_id = selected_ca(cas, socket.assigns.matrix_opts.ca)
    names = Enum.uniq(Ssm.Certs.principal_names() ++ Enum.map(entries, &elem(&1, 0)))

    matrix =
      AccessMatrix.build(
        socket.assigns.matrix_opts,
        login,
        Enum.map(names, &%{id: &1, username: &1}),
        socket.assigns.hosts,
        entries,
        customer_names(socket)
      )

    socket
    |> assign(:authorization_count, Authorizations.count_authorizations(scope(socket)))
    |> assign(:login_accounts, accounts)
    |> assign(:matrix_login, login)
    |> assign(:matrix, matrix)
    |> assign(:principal_sources, principal_sources(socket, by_entry, login))
    |> assign(:principal_cas, cas)
    |> assign(:principal_ca, ca_id)
    |> assign(:principal_ca_rows, ca_rows(by_entry, ca_id, login))
  end

  defp principal_login_accounts(all_entries, principal_entries) do
    counts = Enum.frequencies_by(principal_entries, fn {_name, _host_id, login} -> login end)

    all_entries
    |> Enum.map(fn {_user_id, _host_id, login} -> login end)
    |> Enum.uniq()
    |> Enum.map(&{&1, Map.get(counts, &1, 0)})
    |> Enum.sort_by(fn {login, count} -> {-count, login} end)
  end

  # the URL's authority while it is one, else the first by name
  defp selected_ca([], _wanted), do: nil

  defp selected_ca([first | _] = cas, wanted),
    do: if(Enum.any?(cas, &(&1.id == wanted)), do: wanted, else: first.id)

  # host_id => the principals of the selected authority's row there (one login)
  defp ca_rows(_by_entry, nil, _login), do: %{}
  defp ca_rows(_by_entry, _ca_id, "all"), do: %{}

  defp ca_rows(by_entry, ca_id, login) do
    for {{^ca_id, host_id, ^login}, names} <- by_entry, into: %{}, do: {host_id, names}
  end

  # {principal, host_id} => the authorities giving it (with the login in the all view)
  defp principal_sources(socket, by_entry, login) do
    ca_names = Map.new(socket.assigns.users, &{&1.id, &1.username})

    for {{user_id, host_id, entry_login}, names} <- by_entry,
        login == "all" or entry_login == login,
        name <- names,
        reduce: %{} do
      acc ->
        ca = Map.get(ca_names, user_id, "user ##{user_id}")
        label = if login == "all", do: "#{ca} as #{entry_login}", else: ca
        Map.update(acc, {name, host_id}, [label], &(&1 ++ [label]))
    end
  end

  # customer names of the hosts' customers, for the host filter (only those
  # inside the user's scope are named)
  defp customer_names(socket) do
    socket |> scope() |> Grants.targets() |> Map.fetch!(:customers) |> Map.new(&{&1.id, &1.name})
  end

  # "Show more" on the drawn table: its rows are users here, hosts in the
  # principals view (drawn transposed)
  defp show_more(%{assigns: %{matrix: %{} = matrix} = a} = socket, axis) do
    totals =
      if a.view == "principals",
        do: {length(matrix.cols), length(matrix.rows)},
        else: {length(matrix.rows), length(matrix.cols)}

    shown = AccessMatrix.window(elem(totals, 0), elem(totals, 1), a.rows_limit, a.cols_limit)

    case AccessMatrix.more(axis, shown, totals) do
      nil -> socket
      size when axis == :rows -> assign(socket, rows_limit: size, cols_limit: elem(shown, 1))
      size -> assign(socket, rows_limit: elem(shown, 0), cols_limit: size)
    end
  end

  defp show_more(socket, _axis), do: socket

  defp build_matrix(socket) do
    %{assigns: a} = socket

    matrix =
      AccessMatrix.build(
        a.matrix_opts,
        a.matrix_login,
        a.users,
        a.hosts,
        a.matrix_entries,
        a.matrix_customers
      )

    assign(socket, :matrix, matrix)
  end

  # Distinct logins with usage counts, most-used first.
  defp login_accounts(entries) do
    entries
    |> Enum.frequencies_by(fn {_user_id, _host_id, login} -> login end)
    |> Enum.sort_by(fn {_login, count} -> -count end)
  end

  # URL choice wins if still valid; else root; else the most-used login.
  defp pick_login(param, accounts) do
    logins = Enum.map(accounts, fn {login, _count} -> login end)

    cond do
      param == "all" or param in logins -> param
      "root" in logins -> "root"
      logins != [] -> hd(logins)
      true -> "all"
    end
  end

  ## Events

  @impl true
  def handle_event("filter", params, socket) do
    query =
      [user_id: params["user_id"], host_id: params["host_id"]]
      |> Enum.reject(fn {_k, v} -> v in [nil, ""] end)

    {:noreply, push_patch(socket, to: ~p"/access?#{query}")}
  end

  def handle_event("new", _params, socket), do: {:noreply, new_form(socket)}

  def handle_event("edit", %{"id" => id}, socket) do
    case Authorizations.get_authorization(scope(socket), parse_id(id)) do
      nil ->
        {:noreply, put_flash(socket, :error, "Access entry not found.")}

      %Authorization{grant_id: grant_id} when not is_nil(grant_id) ->
        {:noreply, put_flash(socket, :error, @grant_row)}

      auth ->
        {:noreply,
         assign(socket,
           form: to_form(Authorizations.change_authorization(auth)),
           editing: auth
         )}
    end
  end

  def handle_event("cancel", _params, socket) do
    {:noreply, assign(socket, form: nil, editing: nil, bulk: nil, matrix_cert: nil)}
  end

  def handle_event("validate", %{"authorization" => params}, socket) do
    changeset =
      (socket.assigns.editing || %Authorization{})
      |> Authorizations.change_authorization(params)
      |> Map.put(:action, :validate)

    {:noreply, assign(socket, form: to_form(changeset))}
  end

  def handle_event("save", %{"authorization" => params}, socket) do
    result =
      case socket.assigns.editing do
        nil -> Authorizations.create_authorization(scope(socket), params, role(socket))
        auth -> Authorizations.update_authorization(scope(socket), auth, params, role(socket))
      end

    case result do
      {:ok, auth} ->
        action = if socket.assigns.editing, do: :update, else: :create
        log_auth_activity(socket, action, auth)

        {:noreply,
         socket
         |> assign(form: nil, editing: nil)
         |> put_flash(:info, "Access entry #{action}d.")
         |> reload_authorizations()}

      {:error, :grant_row} ->
        {:noreply, socket |> assign(form: nil, editing: nil) |> put_flash(:error, @grant_row)}

      {:error, {:grant_takeover, _grant_id}} ->
        {:noreply, put_flash(socket, :error, @grant_takeover)}

      {:error, changeset} ->
        {:noreply, assign(socket, form: to_form(changeset))}
    end
  end

  def handle_event("delete", %{"id" => id}, socket) do
    with %Authorization{} = auth <-
           Authorizations.get_authorization(scope(socket), parse_id(id)),
         {:ok, _} <- Authorizations.delete_authorization(scope(socket), auth) do
      log_auth_activity(socket, :delete, auth)

      {:noreply,
       socket
       |> put_flash(
         :info,
         "Access entry deleted. The key lines leave the host at its next sync."
       )
       |> reload_authorizations()}
    else
      {:error, :grant_row} -> {:noreply, put_flash(socket, :error, @grant_row)}
      {:error, {:grant_takeover, _}} -> {:noreply, put_flash(socket, :error, @grant_takeover)}
      _ -> {:noreply, put_flash(socket, :error, "Access entry not found.")}
    end
  end

  ## Events: matrix

  # one form carries search, host filter, login and both sorts; the URL holds the state
  def handle_event("matrix-params", params, socket) do
    opts = socket.assigns.matrix_opts

    sorts =
      AccessMatrix.parse(%{"sort" => Enum.join([params["sort_rows"], params["sort_cols"]], ",")})

    opts = %{
      opts
      | q: String.trim(params["q"] || ""),
        host: String.trim(params["host"] || ""),
        row_sort: sorts.row_sort,
        col_sort: sorts.col_sort,
        kind: AccessMatrix.parse_kind(params["kind"]),
        ca: AccessMatrix.parse_ca(params["ca"])
    }

    login = params["login"] || socket.assigns.matrix_login
    {:noreply, patch_matrix(socket, opts, login)}
  end

  def handle_event("matrix-hide", %{"axis" => axis}, socket) do
    opts = socket.assigns.matrix_opts

    opts =
      case axis do
        "rows" -> %{opts | hide_rows: not opts.hide_rows}
        "cols" -> %{opts | hide_cols: not opts.hide_cols}
        _ -> opts
      end

    {:noreply, patch_matrix(socket, opts, socket.assigns.matrix_login)}
  end

  def handle_event("matrix-cert-save", params, %{assigns: %{matrix_cert: %{} = cert}} = socket) do
    picked = get_in(params, ["cert", "principals"]) |> List.wrap() |> Enum.reject(&(&1 == ""))
    save_matrix_cert(socket, cert, picked)
  end

  def handle_event("matrix-cert-revoke", _params, %{assigns: %{matrix_cert: %{} = cert}} = socket) do
    socket = assign(socket, :matrix_cert, nil)

    case Authorizations.get_by_grant(scope(socket), cert.user_id, cert.host_id, cert.login) do
      nil -> {:noreply, put_flash(socket, :error, "Access entry not found.")}
      auth -> revoke_cell(socket, auth)
    end
  end

  def handle_event(event, _params, socket) when event in ~w(matrix-cert-save matrix-cert-revoke),
    do: {:noreply, socket}

  def handle_event("pmatrix-toggle", %{"principal" => name, "host-id" => host_id}, socket) do
    %{principal_ca: ca_id, matrix_login: login} = socket.assigns
    host_id = parse_id(host_id)

    cond do
      socket.assigns.current_user.role != "admin" ->
        {:noreply, put_flash(socket, :error, "Certificate access may be set by an admin only.")}

      editable_principal_cell?(socket, name, host_id) ->
        toggle_principal(socket, ca_id, host_id, login, name)

      true ->
        {:noreply, socket}
    end
  end

  def handle_event("matrix-more", %{"axis" => axis}, socket) when axis in ["rows", "cols"] do
    {:noreply, show_more(socket, String.to_existing_atom(axis))}
  end

  def handle_event("sort", %{"key" => key}, socket) do
    sort = SsmWeb.TableSort.toggle(socket.assigns.auth_sort, key)
    {:noreply, socket |> assign(:auth_sort, sort) |> reload_authorizations()}
  end

  # the list search lives in the URL next to the other filters (?q=…)
  def handle_event("list-search", %{"q" => q}, socket) do
    params =
      socket.assigns.query
      |> Map.put("q", q)
      |> query_params(~w(view user_id host_id authorized login q))

    {:noreply, push_patch(socket, to: ~p"/access?#{params}")}
  end

  def handle_event("matrix-toggle", %{"user-id" => user_id, "host-id" => host_id}, socket) do
    case socket.assigns.matrix_login do
      "all" -> {:noreply, put_flash(socket, :info, "Pick a remote login above to change access.")}
      login -> matrix_toggle(socket, parse_id(user_id), parse_id(host_id), login)
    end
  end

  ## Events: bulk grant

  def handle_event("bulk-open", _params, socket) do
    {:noreply,
     socket
     |> assign(:bulk, %{
       user_ids: MapSet.new(),
       host_ids: MapSet.new(),
       login: "",
       options: "",
       principals: [],
       user_search: "",
       host_search: "",
       new_count: 0,
       existing_count: 0
     })}
  end

  def handle_event("bulk-user-search", %{"q" => q}, socket) do
    {:noreply, update_bulk(socket, &%{&1 | user_search: q})}
  end

  def handle_event("bulk-host-search", %{"q" => q}, socket) do
    {:noreply, update_bulk(socket, &%{&1 | host_search: q})}
  end

  def handle_event("bulk-toggle-user", %{"id" => id}, socket) do
    {:noreply, update_bulk(socket, &%{&1 | user_ids: toggle(&1.user_ids, id)})}
  end

  def handle_event("bulk-toggle-host", %{"id" => id}, socket) do
    {:noreply,
     update_bulk(socket, &%{&1 | host_ids: in_scope_ids(socket, toggle(&1.host_ids, id))})}
  end

  # "All visible": what the search shows, never more (and never disabled)
  def handle_event("bulk-all-users", _params, socket) do
    ids = socket.assigns |> visible_bulk_users() |> Enum.map(& &1.id)
    {:noreply, update_bulk(socket, &%{&1 | user_ids: MapSet.union(&1.user_ids, MapSet.new(ids))})}
  end

  def handle_event("bulk-no-users", _params, socket) do
    {:noreply, update_bulk(socket, &%{&1 | user_ids: MapSet.new()})}
  end

  def handle_event("bulk-all-hosts", _params, socket) do
    ids = socket.assigns |> visible_bulk_hosts() |> Enum.map(& &1.id)

    {:noreply,
     update_bulk(
       socket,
       &%{&1 | host_ids: in_scope_ids(socket, MapSet.union(&1.host_ids, MapSet.new(ids)))}
     )}
  end

  def handle_event("bulk-no-hosts", _params, socket) do
    {:noreply, update_bulk(socket, &%{&1 | host_ids: MapSet.new()})}
  end

  def handle_event("bulk-change", %{"bulk" => params}, socket) do
    principals = params["principals"] |> List.wrap() |> Enum.reject(&(&1 == ""))

    {:noreply,
     update_bulk(
       socket,
       &%{
         &1
         | login: params["login"] || "",
           options: params["options"] || "",
           principals: principals
       }
     )}
  end

  def handle_event("bulk-save", _params, socket) do
    %{user_ids: user_ids, host_ids: host_ids, login: login, options: options} =
      socket.assigns.bulk

    # principals only reach the rows while a certificate authority is selected
    principals = if bulk_ca?(socket.assigns), do: socket.assigns.bulk.principals, else: []

    login = String.trim(login)

    cond do
      MapSet.size(user_ids) == 0 or MapSet.size(host_ids) == 0 ->
        {:noreply, put_flash(socket, :error, "Select at least one user and one host.")}

      login == "" ->
        {:noreply, put_flash(socket, :error, "The remote login must not be empty.")}

      true ->
        host_ids = socket |> in_scope_ids(host_ids) |> MapSet.to_list()
        bulk_save(socket, MapSet.to_list(user_ids), host_ids, login, options, principals)
    end
  end

  ## Matrix helpers

  defp toggle_grant(socket, user_id, host_id, login) do
    case Authorizations.get_by_grant(scope(socket), user_id, host_id, login) do
      nil -> grant_cell(socket, user_id, host_id, login)
      auth -> revoke_cell(socket, auth)
    end
  end

  defp grant_cell(socket, user_id, host_id, login) do
    attrs = %{user_id: user_id, host_id: host_id, login: login}

    case Authorizations.create_authorization(scope(socket), attrs) do
      {:ok, auth} ->
        log_auth_activity(socket, :create, auth)

        {:noreply,
         socket
         |> reload_authorizations()
         |> put_flash(
           :info,
           "Added access: #{cell_label(socket, user_id, host_id, login)}. The key lines reach the host at its next sync."
         )}

      {:error, %Ecto.Changeset{errors: [{:principals, _} | _]}} ->
        {:noreply,
         put_flash(
           socket,
           :error,
           "A certificate authority needs principals: use \"Add access\" in the list view."
         )}

      {:error, _changeset} ->
        {:noreply, put_flash(socket, :error, "Could not create the access entry.")}
    end
  end

  defp revoke_cell(socket, auth) do
    case Authorizations.delete_authorization(scope(socket), auth) do
      {:ok, _} ->
        log_auth_activity(socket, :delete, auth)

        {:noreply,
         socket
         |> reload_authorizations()
         |> put_flash(
           :info,
           "Revoked access: #{cell_label(socket, auth.user_id, auth.host_id, auth.login)}. The key lines leave the host at its next sync."
         )}

      {:error, :grant_row} ->
        {:noreply, put_flash(socket, :error, @grant_row)}

      {:error, {:grant_takeover, _}} ->
        {:noreply, put_flash(socket, :error, @grant_takeover)}

      {:error, _changeset} ->
        {:noreply, put_flash(socket, :error, "Could not revoke the access entry.")}
    end
  end

  # "alice on web1 as deploy" for the matrix flashes
  defp cell_label(socket, user_id, host_id, login) do
    user_name =
      case Enum.find(socket.assigns.users, &(&1.id == user_id)) do
        nil -> "user ##{user_id}"
        user -> user.username
      end

    host_name =
      case Enum.find(socket.assigns.hosts, &(&1.id == host_id)) do
        nil -> "host ##{host_id}"
        host -> host.name
      end

    "#{user_name} on #{host_name} as #{login}"
  end

  # the user matrix and the principals matrix share the controls' events
  defp patch_matrix(socket, opts, login) do
    view = if socket.assigns.view == "principals", do: "principals", else: "matrix"
    push_patch(socket, to: ~p"/access?#{AccessMatrix.to_query(opts, login, view)}")
  end

  # link of the "Matrix" tab: the current matrix state
  defp matrix_path(assigns),
    do: ~p"/access?#{AccessMatrix.to_query(assigns.matrix_opts, assigns.matrix_login)}"

  ## Bulk grant helpers

  defp bulk_save(socket, user_ids, host_ids, login, options, principals) do
    case Authorizations.bulk_grant(
           scope(socket),
           user_ids,
           host_ids,
           login,
           presence(options),
           Keyword.put(role(socket), :principals, principals)
         ) do
      {:ok, %{created: created, skipped: skipped}} ->
        log_bulk_grant(socket, login, user_ids, host_ids, created, skipped)

        {:noreply,
         socket
         |> assign(:bulk, nil)
         |> put_flash(
           :info,
           "#{access_entries(length(created))} created, #{skipped} already existed."
         )
         |> reload_authorizations()}

      {:error, %Ecto.Changeset{} = changeset} ->
        {:noreply, put_flash(socket, :error, bulk_grant_error(changeset))}

      {:error, :out_of_scope} ->
        {:noreply,
         put_flash(socket, :error, "Nothing created: a selected host is outside your scope.")}
    end
  end

  defp update_bulk(socket, fun) do
    bulk = fun.(socket.assigns.bulk)

    {new_count, existing_count} =
      preview_counts(scope(socket), bulk.user_ids, bulk.host_ids, String.trim(bulk.login))

    assign(socket, :bulk, %{bulk | new_count: new_count, existing_count: existing_count})
  end

  defp preview_counts(scope, user_ids, host_ids, login) do
    total = MapSet.size(user_ids) * MapSet.size(host_ids)

    if total == 0 or login == "" do
      {total, 0}
    else
      existing =
        Authorizations.existing_grant_pairs(
          scope,
          MapSet.to_list(user_ids),
          MapSet.to_list(host_ids),
          login
        )

      {total - MapSet.size(existing), MapSet.size(existing)}
    end
  end

  # Client-supplied host ids, intersected with the hosts in scope (re-read).
  defp in_scope_ids(socket, host_ids) do
    in_scope = socket |> scope() |> Hosts.list_hosts() |> MapSet.new(& &1.id)
    MapSet.intersection(host_ids, in_scope)
  end

  defp toggle(set, id) do
    case parse_id(id) do
      nil -> set
      id -> if MapSet.member?(set, id), do: MapSet.delete(set, id), else: MapSet.put(set, id)
    end
  end

  defp matrix_toggle(socket, user_id, host_id, _login) when is_nil(user_id) or is_nil(host_id),
    do: {:noreply, socket}

  defp matrix_toggle(socket, user_id, host_id, login) do
    if MapSet.member?(socket.assigns.ca_ids, user_id),
      do: open_matrix_cert(socket, user_id, host_id, login),
      else: toggle_grant(socket, user_id, host_id, login)
  end

  # a certificate authority's cell: a dialog for its principals instead of a toggle
  defp open_matrix_cert(socket, user_id, host_id, login) do
    if Enum.any?(socket.assigns.hosts, &(&1.id == host_id)) do
      auth = Authorizations.get_by_grant(scope(socket), user_id, host_id, login)

      cert = %{
        user_id: user_id,
        host_id: host_id,
        login: login,
        label: cell_label(socket, user_id, host_id, login),
        exists: not is_nil(auth),
        selected: (auth && auth.principals) || [],
        errors: []
      }

      {:noreply, assign(socket, :matrix_cert, cert)}
    else
      {:noreply, put_flash(socket, :error, "Host not found.")}
    end
  end

  # the row is read again: it may have been added or removed since the dialog opened
  defp write_matrix_cert(socket, %{user_id: user_id, host_id: host_id, login: login}, picked) do
    case Authorizations.get_by_grant(scope(socket), user_id, host_id, login) do
      nil ->
        attrs = %{user_id: user_id, host_id: host_id, login: login, principals: picked}
        {:create, Authorizations.create_authorization(scope(socket), attrs, role(socket))}

      auth ->
        attrs = %{principals: picked}
        {:update, Authorizations.update_authorization(scope(socket), auth, attrs, role(socket))}
    end
  end

  defp save_matrix_cert(socket, cert, picked) do
    case write_matrix_cert(socket, cert, picked) do
      {action, {:ok, auth}} ->
        log_auth_activity(socket, action, auth)
        verb = if action == :create, do: "Added access", else: "Changed principals"

        {:noreply,
         socket
         |> assign(:matrix_cert, nil)
         |> reload_authorizations()
         |> put_flash(
           :info,
           "#{verb}: #{cert.label}. The key lines reach the host at its next sync."
         )}

      {_action, {:error, %Ecto.Changeset{} = changeset}} ->
        errors = Enum.map(changeset.errors, fn {_field, error} -> translate_error(error) end)
        {:noreply, assign(socket, :matrix_cert, %{cert | selected: picked, errors: errors})}

      {_action, {:error, :grant_row}} ->
        {:noreply, socket |> assign(:matrix_cert, nil) |> put_flash(:error, @grant_row)}

      {_action, {:error, {:grant_takeover, _}}} ->
        {:noreply, put_flash(socket, :error, @grant_takeover)}
    end
  end

  # a client's cell: the principals view with one login and an authority,
  # a catalog principal and a host in scope
  defp editable_principal_cell?(%{assigns: assigns}, name, host_id) do
    assigns.view == "principals" and not is_nil(assigns.principal_ca) and
      assigns.matrix_login != "all" and name in Ssm.Certs.principal_names() and
      Enum.any?(assigns.hosts, &(&1.id == host_id))
  end

  # one principal of one authority's row: the first creates the row, the
  # last one removed revokes it; the row is read again here
  defp toggle_principal(socket, ca_id, host_id, login, name) do
    label = "#{name} for #{cell_label(socket, ca_id, host_id, login)}"

    case Authorizations.get_by_grant(scope(socket), ca_id, host_id, login) do
      nil ->
        attrs = %{user_id: ca_id, host_id: host_id, login: login, principals: [name]}
        result = Authorizations.create_authorization(scope(socket), attrs, role(socket))
        principal_written(socket, :create, result, "Added #{label}")

      %Authorization{principals: [^name]} = auth ->
        revoke_cell(socket, auth)

      %Authorization{principals: principals} = auth ->
        {changed, verb} =
          if name in (principals || []),
            do: {List.delete(principals, name), "Removed"},
            else: {Enum.sort([name | principals || []]), "Added"}

        attrs = %{principals: changed}
        result = Authorizations.update_authorization(scope(socket), auth, attrs, role(socket))
        principal_written(socket, :update, result, "#{verb} #{label}")
    end
  end

  defp principal_written(socket, action, {:ok, auth}, message) do
    log_auth_activity(socket, action, auth)

    {:noreply,
     socket
     |> reload_authorizations()
     |> put_flash(:info, "#{message}. The key lines change at the host's next sync.")}
  end

  defp principal_written(socket, _action, {:error, %Ecto.Changeset{} = changeset}, _message) do
    errors = Enum.map_join(changeset.errors, "; ", fn {_field, e} -> translate_error(e) end)
    {:noreply, put_flash(socket, :error, "Nothing changed: #{errors}.")}
  end

  defp principal_written(socket, _action, {:error, _reason}, _message),
    do: {:noreply, put_flash(socket, :error, "Nothing changed.")}

  defp presence(value) do
    case String.trim(value) do
      "" -> nil
      trimmed -> trimmed
    end
  end

  defp bulk_grant_error(changeset) do
    case {changeset.errors[:login], changeset.errors[:options], changeset.errors[:principals]} do
      {{message, _}, _, _} -> "Login #{message}."
      {nil, {message, _}, _} -> "Nothing created: options #{message}."
      {nil, nil, {message, _}} -> "Nothing created: principals: #{message}."
      {nil, nil, nil} -> "Could not create the access entries — check the form fields."
    end
  end

  # is a certificate authority among the bulk dialog's selected users?
  defp bulk_ca?(%{bulk: %{user_ids: user_ids}, ca_ids: ca_ids}),
    do: not MapSet.disjoint?(user_ids, ca_ids)

  # is the SSH user chosen in the access form a certificate authority?
  defp form_ca?(form, ca_ids) do
    case form[:user_id].value do
      id when is_integer(id) -> MapSet.member?(ca_ids, id)
      id when is_binary(id) -> MapSet.member?(ca_ids, parse_id(id))
      _none -> false
    end
  end

  defp form_principals(form), do: List.wrap(form[:principals].value)

  defp log_bulk_grant(socket, login, user_ids, host_ids, created, skipped) do
    Activity.log(%{
      activity_type: "auth",
      action: Actions.name(:bulk_grant),
      target: "#{login} (#{length(created)} grants)",
      actor_username: socket.assigns.current_user.actor,
      details: %{
        login: login,
        users: length(user_ids),
        hosts: length(host_ids),
        created: length(created),
        skipped: skipped
      }
    })
  end

  ## Helpers

  defp maybe_put(map, _key, nil), do: map
  defp maybe_put(map, key, value), do: Map.put(map, key, value)

  # Legacy Diesel-era DBs hold orphaned grants (user/host deleted while FK
  # enforcement was off), so a preloaded association can come back nil.
  defp user_label(%{user: %{username: username}}), do: username
  defp user_label(auth), do: "missing user ##{auth.user_id}"

  # Grants.labels/2 answers "grant" for a target outside the viewer's scope
  defp grant_origin(label) when label in [nil, "grant"], do: "from a grant"
  defp grant_origin(label), do: "from grant #{label}"

  defp host_label(%{host: %{name: name}}), do: name
  defp host_label(auth), do: "missing host ##{auth.host_id}"

  defp log_auth_activity(socket, action, auth),
    do: Entries.authorization(action, auth, socket.assigns.current_user.actor)

  ## Render

  @impl true
  def render(assigns) do
    ~H"""
    <Layouts.app
      flash={@flash}
      current_user={@current_user}
      pending_sync={@pending_sync}
      active={:access}
    >
      <.header>
        Access
        <:subtitle>
          Choose who can sign in to each host and which login they can use.
        </:subtitle>
        <:actions>
          <a
            id="export-csv"
            class="btn"
            href={~p"/access/export?#{export_query(assigns)}"}
            title="Download the filtered list as CSV"
          >
            <.icon name="hero-arrow-down-tray" class="size-4" /> Export CSV
          </a>
          <.button :if={@users != [] || @hosts != []} id="bulk-grant" phx-click="bulk-open">
            <.icon name="hero-user-group" class="size-4" /> Bulk add
          </.button>
          <.button
            :if={@users != [] && @hosts != []}
            id="new-authorization"
            variant="primary"
            phx-click="new"
          >
            <.icon name="hero-plus" class="size-4" /> New access
          </.button>
        </:actions>
      </.header>

      <div id="view-switcher" class="join">
        <.link
          patch={~p"/access"}
          class={["btn btn-sm join-item", @view == "list" && "btn-primary"]}
        >
          List
        </.link>
        <.link
          patch={matrix_path(assigns)}
          class={["btn btn-sm join-item", @view == "matrix" && "btn-primary"]}
        >
          Matrix
        </.link>
        <.link
          id="view-principals"
          patch={~p"/access?view=principals"}
          class={["btn btn-sm join-item", @view == "principals" && "btn-primary"]}
        >
          Principals
        </.link>
        <.link
          patch={~p"/access?view=stats"}
          class={["btn btn-sm join-item", @view == "stats" && "btn-primary"]}
        >
          Stats
        </.link>
      </div>

      <AccessMatrixComponents.matrix_view
        :if={@view == "matrix"}
        matrix={@matrix}
        opts={@matrix_opts}
        login={@matrix_login}
        login_accounts={@login_accounts}
        editable={@matrix_login != "all" and not read_only?(@current_user)}
        read_only={read_only?(@current_user)}
        rows_limit={@rows_limit}
        cols_limit={@cols_limit}
        principals={@matrix_principals}
      />

      <PrincipalMatrixComponents.principal_matrix
        :if={@view == "principals"}
        matrix={@matrix}
        opts={@matrix_opts}
        login={@matrix_login}
        login_accounts={@login_accounts}
        sources={@principal_sources}
        cas={@principal_cas}
        ca={@principal_ca}
        ca_rows={@principal_ca_rows}
        editable={
          @current_user.role == "admin" and @matrix_login != "all" and not is_nil(@principal_ca)
        }
        rows_limit={@rows_limit}
        cols_limit={@cols_limit}
      />

      <AccessMatrixComponents.cert_modal
        :if={@matrix_cert}
        cert={@matrix_cert}
        principals={@principals}
      />

      <.stats_view
        :if={@view == "stats"}
        all_authorizations={@all_authorizations}
        users={@users}
        hosts={@hosts}
      />

      <.list_stats
        :if={@view == "list" && @all_authorizations != []}
        all_authorizations={@all_authorizations}
      />

      <div
        :if={@view == "list" && @users != [] && @hosts != []}
        class="flex flex-wrap items-end gap-3"
      >
        <form
          id="authorizations-filter"
          phx-change="filter"
          class="grid w-full max-w-xl grid-cols-1 gap-3 sm:grid-cols-2"
        >
          <div class="flex-1">
            <.input
              type="select"
              id="authorizations-filter-user"
              searchable
              name="user_id"
              value={@filter_user_id}
              label="Filter by SSH user"
              prompt="All users"
              options={Enum.map(@users, &{&1.username, &1.id})}
            />
          </div>
          <div class="flex-1">
            <.input
              type="select"
              id="authorizations-filter-host"
              searchable
              name="host_id"
              value={@filter_host_id}
              label="Filter by host"
              prompt="All hosts"
              options={Enum.map(@hosts, &{&1.name, &1.id})}
            />
          </div>
        </form>
        <form
          id="authorizations-search"
          role="search"
          phx-change="list-search"
          phx-submit="list-search"
          class="w-full sm:w-72"
        >
          <.input
            type="search"
            name="q"
            value={@auth_search}
            label="Search"
            placeholder="User, host, login, options, comment"
            phx-debounce="200"
          />
        </form>
      </div>

      <.empty_state
        :if={@view == "list" and @authorization_count == 0}
        id="access-empty"
        icon="hero-shield-check"
      >
        <%= cond do %>
          <% @filter_user_id || @filter_host_id || @auth_search != "" -> %>
            No access entries match these filters.
          <% read_only?(@current_user) -> %>
            No access entries in your scope.
          <% @hosts == [] || @users == [] -> %>
            Access requires a host and an SSH user. Start with the missing items below.
          <% true -> %>
            Choose New access to assign a host login. Review and sync the change in Hosts.
        <% end %>
        <:action>
          <%= if @filter_user_id || @filter_host_id || @auth_search != "" do %>
            <.button patch={~p"/access"}>Clear filters</.button>
          <% else %>
            <.button :if={@hosts == []} navigate={~p"/hosts"}>View hosts</.button>
            <.button :if={@users == []} navigate={~p"/users"}>View SSH users</.button>
          <% end %>
        </:action>
      </.empty_state>

      <div :if={@view == "list" and @authorization_count > 0} class="overflow-x-auto">
        <.table id="authorizations" rows={@streams.authorizations} sort={@auth_sort}>
          <:col :let={{_id, auth}} label="User" sort="user">
            <span :if={is_nil(auth.user)} class="text-error italic">{user_label(auth)}</span>
            <span :if={auth.user} class="inline-flex items-center gap-1">
              <.link
                patch={~p"/access?user_id=#{auth.user_id}"}
                class="link link-hover"
                title={"Filter this list by #{user_label(auth)}"}
                aria-label={"Filter this list by #{user_label(auth)}"}
              >
                {user_label(auth)}
              </.link>
              <.link
                navigate={user_path(auth.user_id)}
                class="opacity-40 hover:opacity-100"
                title={"Open the SSH user #{user_label(auth)}"}
                aria-label={"Open the SSH user #{user_label(auth)}"}
              >
                <.icon name="hero-user" class="size-3.5" />
              </.link>
              <.link
                navigate={~p"/keys?user_id=#{auth.user_id}"}
                class="opacity-40 hover:opacity-100"
                title={"Keys of #{user_label(auth)}"}
                aria-label={"Keys of #{user_label(auth)}"}
              >
                <.icon name="hero-key" class="size-3.5" />
              </.link>
            </span>
          </:col>
          <:col :let={{_id, auth}} label="Host" sort="host">
            <span :if={is_nil(auth.host)} class="text-error italic">{host_label(auth)}</span>
            <span :if={auth.host} class="inline-flex items-center gap-1">
              <.link
                patch={~p"/access?host_id=#{auth.host_id}"}
                class="link link-hover"
                title={"Filter this list by #{host_label(auth)}"}
                aria-label={"Filter this list by #{host_label(auth)}"}
              >
                {host_label(auth)}
              </.link>
              <.link
                navigate={~p"/diff?host_id=#{auth.host_id}"}
                class="opacity-40 hover:opacity-100"
                title={"Open #{host_label(auth)} in the diff viewer"}
                aria-label={"Open #{host_label(auth)} in the diff viewer"}
              >
                <.icon name="hero-arrows-right-left" class="size-3.5" />
              </.link>
            </span>
          </:col>
          <:col :let={{_id, auth}} label="Target login" sort="login">
            <.link
              :if={auth.host}
              navigate={host_path(auth.host_id)}
              class="link link-hover font-mono text-sm"
              title="This login in the diff viewer"
              aria-label="This login in the diff viewer"
            >
              {auth.login}
            </.link>
            <span :if={is_nil(auth.host)} class="font-mono text-sm">{auth.login}</span>
          </:col>
          <:col :let={{_id, auth}} label="Options" sort="options">
            <span
              :if={auth.principals}
              id={"principals-#{auth.id}"}
              class="badge badge-ghost badge-sm whitespace-nowrap"
              title="Certificate principals: a certificate with one of them may log in"
            >
              cert: {Enum.join(auth.principals, ", ")}
            </span>
            <span class="font-mono text-xs">
              {auth.options || if(auth.principals, do: "", else: "—")}
            </span>
          </:col>
          <:col :let={{_id, auth}} label="Comment" sort="comment">{auth.comment || "—"}</:col>
          <:action :let={{_id, auth}}>
            <.link
              :if={auth.grant_id}
              id={"via-grant-#{auth.id}"}
              navigate={~p"/grants?user_id=#{auth.user_id}"}
              class="badge badge-ghost badge-sm whitespace-nowrap"
              title="Made by a grant: read-only here, change the grant instead"
              aria-label="Made by a grant: read-only here, change the grant instead"
            >
              {grant_origin(@grant_labels[auth.grant_id])}
            </.link>
            <button
              :if={is_nil(auth.grant_id)}
              id={"edit-authorization-#{auth.id}"}
              class="btn btn-ghost btn-xs"
              phx-click="edit"
              phx-value-id={auth.id}
              title="Edit access entry"
              aria-label="Edit access entry"
            >
              <.icon name="hero-pencil-square" class="size-4" />
            </button>
            <button
              :if={is_nil(auth.grant_id)}
              id={"delete-authorization-#{auth.id}"}
              class="btn btn-ghost btn-xs text-error"
              phx-click="delete"
              phx-value-id={auth.id}
              data-confirm={"Revoke access for #{user_label(auth)} on #{host_label(auth)} (login #{auth.login})? The key lines leave the host at its next sync."}
              title="Delete access entry"
              aria-label="Delete access entry"
            >
              <.icon name="hero-trash" class="size-4" />
            </button>
          </:action>
        </.table>
      </div>

      <.modal :if={@form} id="authorization-modal" on_cancel={JS.push("cancel")}>
        <:title>{if @editing, do: "Edit access entry", else: "New access entry"}</:title>

        <.form
          for={@form}
          id="authorization-form"
          phx-change="validate"
          phx-submit="save"
          class="space-y-2"
        >
          <.input
            field={@form[:user_id]}
            type="select"
            searchable
            label="SSH user"
            prompt="Select a user"
            options={Enum.map(@users, &{&1.username, &1.id})}
            required
          />
          <.input
            field={@form[:host_id]}
            type="select"
            searchable
            label="Host"
            prompt="Select a host"
            options={Enum.map(@hosts, &{&1.name, &1.id})}
            required
          />
          <.input
            field={@form[:login]}
            type="text"
            label="Target login"
            placeholder="e.g. deploy"
            required
          />
          <.principal_picker
            :if={form_ca?(@form, @ca_ids)}
            id="authorization-principals"
            name="authorization[principals][]"
            principals={@principals}
            selected={form_principals(@form)}
            errors={Enum.map(@form[:principals].errors, &translate_error/1)}
            warning={personal_login_warning(@form[:login].value)}
          />
          <.input
            field={@form[:options]}
            type="text"
            label={
              if form_ca?(@form, @ca_ids),
                do: "Additional restrictions (optional)",
                else: "authorized_keys options"
            }
            placeholder={~s(e.g. no-pty,from="10.0.0.0/8")}
          />
          <.input field={@form[:comment]} type="text" label="Comment" />

          <div class="modal-action">
            <button type="button" class="btn btn-ghost" phx-click="cancel">Cancel</button>
            <button
              type="submit"
              class="btn btn-primary"
              data-confirm={form_ca?(@form, @ca_ids) && personal_login_warning(@form[:login].value)}
            >
              {if @editing, do: "Save changes", else: "Add access"}
            </button>
          </div>
        </.form>
      </.modal>

      <.bulk_modal
        :if={@bulk}
        bulk={@bulk}
        users={@users}
        hosts={@hosts}
        ca_ids={@ca_ids}
        principals={@principals}
      />
    </Layouts.app>
    """
  end

  defp new_form(socket) do
    attrs =
      %{}
      |> maybe_put("user_id", socket.assigns.filter_user_id)
      |> maybe_put("host_id", socket.assigns.filter_host_id)

    assign(socket,
      form: to_form(Authorizations.change_authorization(%Authorization{}, attrs)),
      editing: nil
    )
  end

  defp read_only?(%{role: "viewer"}), do: true
  defp read_only?(_user), do: false

  defp export_query(assigns) do
    [user_id: assigns.filter_user_id, host_id: assigns.filter_host_id]
    |> Enum.reject(fn {_key, value} -> is_nil(value) end)
  end

  attr :all_authorizations, :list, required: true
  attr :users, :list, required: true
  attr :hosts, :list, required: true

  defp stats_view(assigns) do
    assigns = assign(assigns, :stats, stats_summary(assigns))

    ~H"""
    <div id="auth-stats" class="space-y-4">
      <div class="stats stats-vertical sm:stats-horizontal w-full bg-base-200 shadow-sm">
        <div class="stat">
          <div class="stat-title">Access entries</div>
          <div class="stat-value text-2xl" id="stat-auth-total">{@stats.total}</div>
        </div>
        <div class="stat">
          <div class="stat-title">Active</div>
          <div class="stat-value text-2xl" id="stat-auth-active">{@stats.active}</div>
          <div class="stat-desc">user enabled, host not disabled</div>
        </div>
        <div class="stat">
          <div class="stat-title">Inactive</div>
          <div class="stat-value text-2xl" id="stat-auth-inactive">{@stats.inactive}</div>
        </div>
        <div class="stat">
          <div class="stat-title">Target logins</div>
          <div class="stat-value text-2xl" id="stat-auth-logins">{@stats.login_count}</div>
        </div>
      </div>

      <div class="grid gap-4 sm:grid-cols-2">
        <div class="rounded-box bg-base-200 p-4">
          <h2 class="mb-2 text-sm font-semibold">Hosts by user access</h2>
          <p :if={@stats.top_hosts == []} class="text-sm opacity-60">No access yet.</p>
          <ol class="space-y-1 text-sm">
            <li :for={{name, host_id, count} <- @stats.top_hosts} class="flex justify-between">
              <.link patch={~p"/access?host_id=#{host_id}"} class="link link-hover">
                {name}
              </.link>
              <span class="tabular-nums opacity-70">{count} user(s)</span>
            </li>
          </ol>
        </div>
        <div class="rounded-box bg-base-200 p-4">
          <h2 class="mb-2 text-sm font-semibold">Users by host access</h2>
          <p :if={@stats.top_users == []} class="text-sm opacity-60">No access yet.</p>
          <ol class="space-y-1 text-sm">
            <li :for={{name, user_id, count} <- @stats.top_users} class="flex justify-between">
              <.link patch={~p"/access?user_id=#{user_id}"} class="link link-hover">
                {name}
              </.link>
              <span class="tabular-nums opacity-70">{count} host(s)</span>
            </li>
          </ol>
        </div>
      </div>
    </div>
    """
  end

  defp stats_summary(assigns) do
    auths = assigns.all_authorizations

    active =
      Enum.count(auths, fn auth ->
        auth.user != nil and auth.user.enabled and auth.host != nil and not auth.host.disabled
      end)

    %{
      total: length(auths),
      active: active,
      inactive: length(auths) - active,
      login_count: auths |> Enum.map(& &1.login) |> Enum.uniq() |> length(),
      top_hosts: top_by(auths, & &1.host, & &1.user_id, & &1.name),
      top_users: top_by(auths, & &1.user, & &1.host_id, & &1.username)
    }
  end

  # Top 5 entities by how many distinct counterparts have access through them.
  defp top_by(auths, entity_fun, counterpart_fun, name_fun) do
    auths
    |> Enum.reject(&is_nil(entity_fun.(&1)))
    |> Enum.group_by(entity_fun, counterpart_fun)
    |> Enum.map(fn {entity, counterparts} ->
      {name_fun.(entity), entity.id, counterparts |> Enum.uniq() |> length()}
    end)
    |> Enum.sort_by(fn {name, _id, count} -> {-count, name} end)
    |> Enum.take(5)
  end

  attr :all_authorizations, :list, required: true

  defp list_stats(assigns) do
    auths = assigns.all_authorizations

    active =
      Enum.count(auths, fn auth ->
        auth.user != nil and auth.user.enabled and auth.host != nil and not auth.host.disabled
      end)

    assigns =
      assign(assigns,
        total: length(auths),
        active: active,
        inactive: length(auths) - active,
        user_count: auths |> Enum.map(& &1.user_id) |> Enum.uniq() |> length(),
        host_count: auths |> Enum.map(& &1.host_id) |> Enum.uniq() |> length()
      )

    ~H"""
    <div id="list-stats" class="stats stats-vertical sm:stats-horizontal w-full bg-base-200 shadow-sm">
      <div class="stat py-2">
        <div class="stat-title">Total</div>
        <div class="stat-value text-2xl">{@total}</div>
      </div>
      <div class="stat py-2">
        <div class="stat-title">Active</div>
        <div class="stat-value text-2xl text-success">{@active}</div>
        <div class="stat-desc">user enabled, host not disabled</div>
      </div>
      <div class="stat py-2">
        <div class="stat-title">Inactive</div>
        <div class="stat-value text-2xl text-warning">{@inactive}</div>
      </div>
      <div class="stat py-2">
        <div class="stat-title">Users</div>
        <div class="stat-value text-2xl">{@user_count}</div>
      </div>
      <div class="stat py-2">
        <div class="stat-title">Hosts</div>
        <div class="stat-value text-2xl">{@host_count}</div>
      </div>
    </div>
    """
  end

  attr :bulk, :map, required: true
  attr :ca_ids, :any, required: true
  attr :principals, :list, required: true
  attr :users, :list, required: true
  attr :hosts, :list, required: true

  defp visible_bulk_users(assigns) do
    assigns.users
    |> Enum.filter(& &1.enabled)
    |> filter_by_name(assigns.bulk.user_search, & &1.username)
  end

  defp visible_bulk_hosts(assigns) do
    assigns.hosts
    |> Enum.reject(& &1.disabled)
    |> filter_by_name(assigns.bulk.host_search, & &1.name)
  end

  defp bulk_modal(assigns) do
    assigns =
      assigns
      |> assign(:visible_users, visible_bulk_users(assigns))
      |> assign(:visible_hosts, visible_bulk_hosts(assigns))

    ~H"""
    <.modal id="bulk-grant-modal" box_class="max-w-3xl" on_cancel={JS.push("cancel")}>
      <:title>Bulk add access</:title>
      <p :if={@users == []} class="mb-2 text-sm">
        First <.link class="link" navigate={~p"/users"}>add an SSH user</.link>.
      </p>
      <p :if={@hosts == []} class="mb-2 text-sm">
        First <.link class="link" navigate={~p"/hosts"}>choose a host</.link>.
      </p>

      <p class="mb-3 text-sm opacity-70">
        Adds access as the login for every selected user on every selected host.
        Pairs that already have it are skipped.
      </p>

      <div class="grid gap-4 sm:grid-cols-2">
        <div>
          <div class="mb-1 flex flex-wrap items-center justify-between">
            <span class="text-sm font-medium">
              Users <span class="ml-1 opacity-60">{MapSet.size(@bulk.user_ids)} selected</span>
            </span>
            <div class="join">
              <button
                id="bulk-all-users"
                type="button"
                class="btn btn-ghost btn-xs join-item"
                phx-click="bulk-all-users"
              >
                All visible ({length(@visible_users)})
              </button>
              <button type="button" class="btn btn-ghost btn-xs join-item" phx-click="bulk-no-users">
                None
              </button>
            </div>
          </div>
          <form id="bulk-user-search" phx-change="bulk-user-search" class="mb-1">
            <input
              type="search"
              name="q"
              value={@bulk.user_search}
              placeholder="Filter users…"
              class="input input-sm w-full"
              phx-debounce="150"
              autocomplete="off"
            />
          </form>
          <div class="h-56 overflow-y-auto overflow-x-hidden rounded-box border border-base-300 bg-base-200 p-1">
            <p :if={@visible_users == []} class="px-2 py-1 text-sm opacity-60">No matching users.</p>
            <label
              :for={user <- @visible_users}
              class="flex cursor-pointer items-center gap-2 rounded px-2 py-1 hover:bg-base-300"
            >
              <input
                type="checkbox"
                id={"bulk-user-#{user.id}"}
                class="checkbox checkbox-sm flex-none"
                checked={MapSet.member?(@bulk.user_ids, user.id)}
                phx-click="bulk-toggle-user"
                phx-value-id={user.id}
              />
              <span class="truncate text-sm" title={user.username}>{user.username}</span>
            </label>
          </div>
        </div>

        <div>
          <div class="mb-1 flex flex-wrap items-center justify-between">
            <span class="text-sm font-medium">
              Hosts <span class="ml-1 opacity-60">{MapSet.size(@bulk.host_ids)} selected</span>
            </span>
            <div class="join">
              <button
                id="bulk-all-hosts"
                type="button"
                class="btn btn-ghost btn-xs join-item"
                phx-click="bulk-all-hosts"
              >
                All visible ({length(@visible_hosts)})
              </button>
              <button type="button" class="btn btn-ghost btn-xs join-item" phx-click="bulk-no-hosts">
                None
              </button>
            </div>
          </div>
          <form id="bulk-host-search" phx-change="bulk-host-search" class="mb-1">
            <input
              type="search"
              name="q"
              value={@bulk.host_search}
              placeholder="Filter hosts…"
              class="input input-sm w-full"
              phx-debounce="150"
              autocomplete="off"
            />
          </form>
          <div class="h-56 overflow-y-auto overflow-x-hidden rounded-box border border-base-300 bg-base-200 p-1">
            <p :if={@visible_hosts == []} class="px-2 py-1 text-sm opacity-60">No matching hosts.</p>
            <label
              :for={host <- @visible_hosts}
              class="flex cursor-pointer items-center gap-2 rounded px-2 py-1 hover:bg-base-300"
            >
              <input
                type="checkbox"
                id={"bulk-host-#{host.id}"}
                class="checkbox checkbox-sm flex-none"
                checked={MapSet.member?(@bulk.host_ids, host.id)}
                phx-click="bulk-toggle-host"
                phx-value-id={host.id}
              />
              <span class="truncate text-sm" title={host.name}>{host.name}</span>
              <span :if={host.disabled} class="badge badge-warning badge-xs flex-none">
                disabled
              </span>
            </label>
          </div>
        </div>
      </div>

      <form
        id="bulk-grant-form"
        phx-change="bulk-change"
        phx-submit="bulk-save"
        class="mt-3 space-y-2"
      >
        <div class="grid gap-3 sm:grid-cols-2">
          <.input
            type="text"
            name="bulk[login]"
            value={@bulk.login}
            label="Target login"
            placeholder="e.g. deploy"
            required
          />
          <.input
            type="text"
            name="bulk[options]"
            value={@bulk.options}
            label="authorized_keys options"
            placeholder={~s(e.g. no-pty,from="10.0.0.0/8")}
          />
        </div>

        <.principal_picker
          :if={bulk_ca?(assigns)}
          id="bulk-principals"
          name="bulk[principals][]"
          principals={@principals}
          selected={@bulk.principals}
          errors={[]}
          warning={personal_login_warning(@bulk.login)}
        />

        <div
          id="bulk-preview"
          class="flex items-center gap-2 rounded-box bg-base-200 px-3 py-2 text-sm"
        >
          <span class={["badge", (@bulk.new_count > 0 && "badge-success") || "badge-ghost"]}>
            {@bulk.new_count} new access entr{if @bulk.new_count == 1, do: "y", else: "ies"}
          </span>
          <span class="badge badge-ghost">{@bulk.existing_count} already exist</span>
          <span class="opacity-60">
            {MapSet.size(@bulk.user_ids)} user(s) × {MapSet.size(@bulk.host_ids)} host(s)
          </span>
        </div>

        <div class="modal-action">
          <button type="button" class="btn btn-ghost" phx-click="cancel">Cancel</button>
          <button type="submit" class="btn btn-primary" disabled={@bulk.new_count == 0}>
            Add access
          </button>
        </div>
      </form>
    </.modal>
    """
  end

  defp filter_by_name(items, search, name_fun) do
    case search |> String.trim() |> String.downcase() do
      "" ->
        items

      needle ->
        Enum.filter(items, &String.contains?(String.downcase(name_fun.(&1)), needle))
    end
  end
end
