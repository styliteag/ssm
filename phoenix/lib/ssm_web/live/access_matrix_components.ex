defmodule SsmWeb.AccessMatrixComponents do
  @moduledoc """
  Rendering of the Access page's users x hosts matrix (`SsmWeb.AccessMatrix`
  holds the data and URL state). Every host is drawn, and every user while
  the matrix fits `AccessMatrix.cell_budget/0` cells; a bigger one pages its
  users (`AccessMatrix.window/4`, `rows_limit`/`cols_limit`, nil = a page)
  with "Show more".
  Host names stand vertical (rotated), so every column stays narrow and
  the full name readable. A certificate authority's cell opens
  `cert_modal/1` for its principals instead of toggling.
  """

  use SsmWeb, :html

  import SsmWeb.PrincipalPicker

  alias SsmWeb.AccessMatrix

  @row_sorts [
    {"Users A-Z", "user:asc"},
    {"Users Z-A", "user:desc"},
    {"Most hosts first", "row_total:desc"},
    {"Fewest hosts first", "row_total:asc"}
  ]
  @col_sorts [
    {"Hosts A-Z", "host:asc"},
    {"Hosts Z-A", "host:desc"},
    {"Most users first", "col_total:desc"},
    {"Fewest users first", "col_total:asc"}
  ]

  @kinds [
    {"All", "all"},
    {"With keys", "keys"},
    {"CAs", "ca"}
  ]

  defp kinds, do: @kinds
  defp row_sorts, do: @row_sorts
  defp col_sorts, do: @col_sorts

  attr :matrix, :map, required: true
  attr :opts, :map, required: true
  attr :login, :string, required: true
  attr :login_accounts, :list, required: true
  attr :editable, :boolean, required: true, doc: "false for the all view and for viewers"
  attr :read_only, :boolean, default: false
  attr :rows_limit, :integer, default: nil, doc: "requested users (\"Show more\"), nil = a page"
  attr :cols_limit, :integer, default: nil, doc: "requested hosts, nil = a page"

  attr :principals, :map,
    default: %{},
    doc: "principals of the certificate authorities' rows by `{user_id, host_id, login}`"

  def matrix_view(assigns) do
    %{rows: all_rows, cols: all_cols} = assigns.matrix

    {row_count, col_count} =
      AccessMatrix.window(
        length(all_rows),
        length(all_cols),
        assigns.rows_limit,
        assigns.cols_limit
      )

    rows = Enum.take(all_rows, row_count)
    cols = Enum.take(all_cols, col_count)

    assigns =
      assign(assigns,
        grid: grid(assigns.matrix, rows, cols, cell_principals(assigns)),
        col_heads: Enum.map(cols, &{&1, Map.get(assigns.matrix.col_totals, &1.id, 0)}),
        rows: rows,
        cols: cols,
        filtered: filtered?(assigns.opts)
      )

    ~H"""
    <div id="matrix" class="space-y-3">
      <%!-- one form: the searches sit in the table's corner, next to what they filter --%>
      <form id="matrix-form" phx-change="matrix-params" phx-submit="matrix-params" class="space-y-3">
        <.matrix_controls
          opts={@opts}
          login={@login}
          login_accounts={@login_accounts}
          filtered={@filtered}
        />

        <p :if={@matrix.cols == [] or @matrix.rows == []} id="matrix-empty" class="text-sm opacity-60">
          {empty_text(@matrix, @filtered)}
          <.link :if={@filtered} patch={~p"/access?view=matrix&login=#{@login}"} class="link">
            Clear filters
          </.link>
        </p>

        <div
          id="matrix-scroll"
          class="max-h-[75vh] overflow-auto rounded-box border border-base-300"
          phx-hook="MatrixTitles"
          data-login={@matrix.mode == :login && @login}
        >
          <table class="table table-xs matrix-table w-auto border-collapse">
            <thead>
              <tr>
                <.corner_search
                  id="matrix"
                  cols_name="host"
                  cols_value={@opts.host}
                  cols_label="Filter hosts: name, address or customer"
                  cols_placeholder="Filter hosts"
                  rows_name="q"
                  rows_value={@opts.q}
                  rows_label="Search users"
                  rows_placeholder="Search users"
                />
                <th
                  class="sticky left-44 top-0 z-30 w-12 min-w-12 bg-base-200 text-center align-bottom"
                  title="Number of hosts per user"
                >
                  Hosts
                </th>
                <.host_header
                  :for={{host, total} <- @col_heads}
                  host={host}
                  total={total}
                />
              </tr>
            </thead>
            <tbody>
              <tr
                :for={{user, total, cells} <- @grid}
                id={"matrix-row-#{user.id}"}
                class="hover:bg-base-200"
              >
                <.user_header user={user} total={total} />
                <td
                  :for={{host, count, principals} <- cells}
                  class="border border-base-300/50 p-0.5 text-center"
                >
                  <.matrix_cell
                    user={user}
                    host={host}
                    count={count}
                    ca={AccessMatrix.ca?(user)}
                    principals={principals}
                    login={@login}
                    editable={@editable}
                    mode={@matrix.mode}
                  />
                </td>
              </tr>
            </tbody>
          </table>
        </div>
      </form>

      <.matrix_position
        :if={@matrix.cols != [] and @matrix.rows != []}
        rows={length(@rows)}
        rows_total={length(@matrix.rows)}
        cols={length(@cols)}
        cols_total={length(@matrix.cols)}
        total={@matrix.total}
        login={@login}
      />

      <.matrix_legend login={@login} editable={@editable} read_only={@read_only} mode={@matrix.mode} />
    </div>
    """
  end

  # The visible cells as plain data, so the template never reads the big
  # `cells` map through an assign (LiveView's change tracking would compare it
  # on every access: 450 ms per render at 2,000 x 500).
  # the principals too: a certificate authority's cell names them
  defp grid(matrix, rows, cols, principals) do
    for user <- rows do
      cells =
        for host <- cols,
            do: {host, Map.get(matrix.cells, {user.id, host.id}, 0), principals.(user, host)}

      {user, Map.get(matrix.row_totals, user.id, 0), cells}
    end
  end

  defp cell_principals(%{matrix: %{mode: :login}, login: login, principals: by_entry}) do
    fn user, host ->
      if AccessMatrix.ca?(user), do: Map.get(by_entry, {user.id, host.id, login}), else: nil
    end
  end

  defp cell_principals(_assigns), do: fn _user, _host -> nil end

  defp filtered?(opts),
    do: opts.q != "" or opts.host != "" or opts.hide_rows or opts.hide_cols or opts.kind != :all

  defp empty_text(%{cols: [], rows: []}, true), do: "No user and no host match the filters."
  defp empty_text(%{cols: []}, true), do: "No host matches the filters."
  defp empty_text(%{rows: []}, true), do: "No user matches the filters."
  defp empty_text(%{cols: []}, false), do: "There are no hosts in your scope."
  defp empty_text(%{rows: []}, false), do: "There are no SSH users yet."

  attr :opts, :map, required: true
  attr :login, :string, required: true
  attr :login_accounts, :list, required: true
  attr :filtered, :boolean, required: true

  # one line above the table: what a cell means (login) and how users and
  # hosts are shown; the searches are in the table's corner (`corner_search/1`).
  # "Clear" only when something narrows the matrix. Rendered inside the
  # matrix view's form.
  defp matrix_controls(assigns) do
    ~H"""
    <div class="flex flex-wrap items-center gap-x-5 gap-y-3 text-sm">
      <label class="flex items-center gap-2">
        <span class="opacity-70">Access as login</span>
        <select id="matrix-login" name="login" class="select select-sm w-auto">
          {Phoenix.HTML.Form.options_for_select(login_options(@login_accounts), @login)}
        </select>
      </label>
      <.hide_toggle id="matrix-hide-rows" axis="rows" on={@opts.hide_rows}>
        Only users with access
      </.hide_toggle>
      <.hide_toggle id="matrix-hide-cols" axis="cols" on={@opts.hide_cols}>
        Only hosts with access
      </.hide_toggle>
      <div class="flex items-center gap-2">
        <span class="opacity-70">Show</span>
        <div id="matrix-kind" class="join" role="radiogroup" aria-label="Show SSH users">
          <input
            :for={{label, value} <- kinds()}
            type="radio"
            name="kind"
            value={value}
            aria-label={label}
            checked={Atom.to_string(@opts.kind) == value}
            class="join-item btn btn-xs"
          />
        </div>
      </div>
      <div class="flex items-center gap-2">
        <span class="opacity-70">Sort</span>
        <select
          id="matrix-sort-rows"
          name="sort_rows"
          aria-label="Sort users"
          class="select select-xs w-auto"
        >
          {Phoenix.HTML.Form.options_for_select(
            row_sorts(),
            sort_value(@opts.row_sort, "user", "row_total")
          )}
        </select>
        <select
          id="matrix-sort-cols"
          name="sort_cols"
          aria-label="Sort hosts"
          class="select select-xs w-auto"
        >
          {Phoenix.HTML.Form.options_for_select(
            col_sorts(),
            sort_value(@opts.col_sort, "host", "col_total")
          )}
        </select>
      </div>
      <.link
        :if={@filtered}
        id="matrix-clear"
        patch={~p"/access?view=matrix&login=#{@login}"}
        class="btn btn-ghost btn-sm"
      >
        <.icon name="hero-x-mark" class="size-4" /> Clear filters
      </.link>
    </div>
    """
  end

  defp login_options(login_accounts),
    do:
      [{"any login (view only)", "all"}] ++
        Enum.map(login_accounts, fn {login, _count} -> {login, login} end)

  attr :id, :string, required: true, doc: "prefix of the inputs' ids"
  attr :cols_name, :string, required: true
  attr :cols_value, :string, required: true
  attr :cols_label, :string, required: true
  attr :cols_placeholder, :string, required: true
  attr :rows_name, :string, required: true
  attr :rows_value, :string, required: true
  attr :rows_label, :string, required: true
  attr :rows_placeholder, :string, required: true

  @doc """
  The table's top-left cell with the two searches where they act: the
  column search at the top, next to the column heads (arrow right), the
  row search at the bottom, above the row names (arrow down). Both are
  fields of the surrounding form (`matrix-params`).
  """
  def corner_search(assigns) do
    ~H"""
    <th class="sticky left-0 top-0 z-30 w-44 min-w-44 max-w-44 bg-base-200 align-bottom font-normal">
      <div class="flex flex-col gap-6 pb-1">
        <label class="input input-xs w-full" title={@cols_label}>
          <input
            id={"#{@id}-search-cols"}
            type="search"
            name={@cols_name}
            value={@cols_value}
            placeholder={@cols_placeholder}
            aria-label={@cols_label}
            phx-debounce="300"
            autocomplete="off"
          />
          <.icon name="hero-arrow-right" class="size-3 shrink-0 opacity-60" />
        </label>
        <label class="input input-xs w-full" title={@rows_label}>
          <input
            id={"#{@id}-search-rows"}
            type="search"
            name={@rows_name}
            value={@rows_value}
            placeholder={@rows_placeholder}
            aria-label={@rows_label}
            phx-debounce="300"
            autocomplete="off"
          />
          <.icon name="hero-arrow-down" class="size-3 shrink-0 opacity-60" />
        </label>
      </div>
    </th>
    """
  end

  attr :id, :string, required: true
  attr :axis, :string, required: true
  attr :on, :boolean, required: true
  slot :inner_block, required: true

  @doc """
  An on/off filter of a matrix axis (`matrix-hide`): a button that looks like
  a checkbox, so it never takes part in the controls' form.
  """
  def hide_toggle(assigns) do
    ~H"""
    <button
      id={@id}
      type="button"
      role="switch"
      aria-checked={to_string(@on)}
      phx-click="matrix-hide"
      phx-value-axis={@axis}
      class="flex cursor-pointer items-center gap-2"
    >
      <span class={[
        "flex size-4 items-center justify-center rounded border",
        if(@on, do: "border-primary bg-primary text-primary-content", else: "border-base-content/40")
      ]}>
        <.icon :if={@on} name="hero-check" class="size-3" />
      </span>
      {render_slot(@inner_block)}
    </button>
    """
  end

  defp sort_value({:name, dir}, name_key, _total_key), do: "#{name_key}:#{dir}"
  defp sort_value({:total, dir}, _name_key, total_key), do: "#{total_key}:#{dir}"

  attr :host, :map, required: true
  attr :total, :integer, required: true

  # a host's column head: the rotated name (links to its sync view) and the total
  defp host_header(assigns) do
    ~H"""
    <th
      class="sticky top-0 z-20 bg-base-200 px-1 pb-1 text-center align-bottom"
      data-name={@host.name}
    >
      <.link
        navigate={~p"/diff?host_id=#{@host.id}"}
        class="link link-hover inline-block max-h-36 truncate whitespace-nowrap [writing-mode:vertical-rl] rotate-180"
        title={"#{@host.name} (#{@host.address}) — open in the diff viewer"}
      >
        {@host.name}
      </.link>
      <div class="tabular-nums text-xs opacity-70" title="Users with access">{@total}</div>
    </th>
    """
  end

  attr :user, :map, required: true
  attr :total, :integer, required: true

  defp user_header(assigns) do
    ~H"""
    <th
      class="sticky left-0 z-10 w-44 min-w-44 max-w-44 bg-base-100 font-medium"
      data-name={@user.username}
    >
      <div class="flex items-center gap-1">
        <span
          :if={AccessMatrix.ca?(@user)}
          id={"matrix-ca-#{@user.id}"}
          class="badge badge-outline badge-xs shrink-0"
          title="Certificate authority: its access carries principals"
        >
          CA
        </span>
        <.link
          patch={~p"/access?user_id=#{@user.id}"}
          class="link link-hover block truncate"
          title={"#{@user.username}#{if(@user.enabled, do: "", else: " (disabled)")} — list this user's access"}
        >
          {@user.username}
        </.link>
      </div>
    </th>
    <td
      class="sticky left-44 z-10 w-12 min-w-12 bg-base-100 text-center tabular-nums text-xs opacity-80"
      title="Hosts with access"
    >
      {@total}
    </td>
    """
  end

  attr :user, :map, required: true
  attr :host, :map, required: true
  attr :count, :integer, required: true
  attr :login, :string, required: true
  attr :editable, :boolean, required: true
  attr :mode, :atom, required: true
  attr :ca, :boolean, default: false
  attr :principals, :list, default: nil

  # A cell is kept small: it is drawn thousands of times. Its classes are
  # short (`.mx*` in app.css), both icons are static and shown by CSS, and
  # the hover text comes from the row and column names in the browser
  # (hook `MatrixTitles`, assets/js/app.js).
  #
  # all view: the number of logins with access; in view-only mode a click
  # explains why nothing changes (event "matrix-toggle" answers with a flash)
  defp matrix_cell(%{mode: :all} = assigns) do
    ~H"""
    <button
      id={"matrix-cell-#{@user.id}-#{@host.id}"}
      type="button"
      class={if @count > 0, do: "mx-n mx-on", else: "mx-n"}
      phx-click="matrix-toggle"
      phx-value-user-id={@user.id}
      phx-value-host-id={@host.id}
    >
      {@count}
    </button>
    """
  end

  # a certificate authority: no toggle, a click opens the principals dialog
  defp matrix_cell(%{ca: true} = assigns) do
    ~H"""
    <button
      id={"matrix-cell-#{@user.id}-#{@host.id}"}
      type="button"
      class={[
        "btn btn-square btn-xs border-0",
        (@count > 0 && "btn-success bg-success/20 text-success hover:bg-success/40") ||
          "btn-ghost text-base-content/25 hover:text-primary"
      ]}
      phx-click="matrix-toggle"
      phx-value-user-id={@user.id}
      phx-value-host-id={@host.id}
      title={"#{@user.username} on #{@host.name}: " <>
        if(@count > 0,
          do: "cert: #{Enum.join(@principals || [], ", ")} — click to change the principals or revoke",
          else: "no access, click to choose principals")}
    >
      <.icon :if={@count > 0} name="hero-check-badge" class="size-3.5" />
      <.icon :if={@count == 0} name="hero-x-mark" class="size-3.5" />
    </button>
    """
  end

  defp matrix_cell(assigns) do
    ~H"""
    <button
      id={"matrix-cell-#{@user.id}-#{@host.id}"}
      type="button"
      class={if @count > 0, do: "mx mx-on", else: "mx"}
      phx-click="matrix-toggle"
      phx-value-user-id={@user.id}
      phx-value-host-id={@host.id}
      data-confirm={
        @count > 0 &&
          "Revoke #{@user.username} on #{@host.name} as #{@login}? The key lines leave the host at its next sync."
      }
    ><span class="hero-check mx-i-on"></span><span class="hero-x-mark mx-i-off"></span></button>
    """
  end

  attr :rows, :integer, required: true
  attr :rows_total, :integer, required: true
  attr :cols, :integer, required: true
  attr :cols_total, :integer, required: true
  attr :total, :integer, required: true
  attr :login, :string, required: true

  # one plain line; "Show more" only for a matrix bigger than the cell budget
  defp matrix_position(assigns) do
    shown = {assigns.rows, assigns.cols}
    totals = {assigns.rows_total, assigns.cols_total}

    assigns =
      assign(assigns,
        more_rows: AccessMatrix.more(:rows, shown, totals),
        more_cols: AccessMatrix.more(:cols, shown, totals)
      )

    ~H"""
    <div id="matrix-position" class="flex flex-wrap items-center gap-x-4 gap-y-1 text-sm">
      <span class="opacity-70">
        {count_text(@rows, @rows_total, "users")} × {count_text(@cols, @cols_total, "hosts")} · {@total} with access{if @login !=
                                                                                                                          "all",
                                                                                                                        do:
                                                                                                                          " as #{@login}"}
      </span>
      <.button :if={@more_rows} id="matrix-more-rows" phx-click="matrix-more" phx-value-axis="rows">
        Show more users
      </.button>
      <.button :if={@more_cols} id="matrix-more-cols" phx-click="matrix-more" phx-value-axis="cols">
        Show more hosts
      </.button>
    </div>
    """
  end

  @doc "`52 users`, `1 user`, or `50 of 300 users` when not all are drawn (`noun` is plural)."
  def count_text(shown, total, noun) when shown < total, do: "#{shown} of #{total} #{noun}"
  def count_text(_shown, 1, noun), do: "1 #{String.trim_trailing(noun, "s")}"
  def count_text(_shown, total, noun), do: "#{total} #{noun}"

  attr :login, :string, required: true
  attr :editable, :boolean, required: true
  attr :read_only, :boolean, required: true
  attr :mode, :atom, required: true

  defp matrix_legend(assigns) do
    ~H"""
    <div id="matrix-legend" class="space-y-1 text-xs opacity-80">
      <p class="flex flex-wrap items-center gap-x-4 gap-y-1">
        <span :if={@mode == :login} class="inline-flex items-center gap-1">
          <.icon name="hero-check" class="size-3.5 text-success" /> has access as {@login}
        </span>
        <span :if={@mode == :login} class="inline-flex items-center gap-1">
          <.icon name="hero-check-badge" class="size-3.5 text-success" />
          certificate authority with principals (shown on hover)
        </span>
        <span :if={@mode == :login} class="inline-flex items-center gap-1">
          <.icon name="hero-x-mark" class="size-3.5" /> no access
        </span>
        <span :if={@mode == :all} class="inline-flex items-center gap-1">
          <span class="badge badge-info badge-xs">n</span> n logins with access
        </span>
        <span :if={@mode == :all} class="inline-flex items-center gap-1">
          <span class="badge badge-ghost badge-xs opacity-40">0</span> no access
        </span>
        <span>Totals count hosts per user and users per host.</span>
      </p>
      <p :if={@editable} id="matrix-mode">
        <strong>Editable.</strong>
        A click on a cell adds or revokes access as {@login} (revoking asks first; a host gets the change
        at its next sync); on a certificate authority's row it opens its principals. A click on a user
        lists their access; a click on a host opens its sync view.
      </p>
      <p :if={not @editable and @mode == :all and not @read_only} id="matrix-mode">
        <strong>View only.</strong>
        This view counts the logins of all accounts; a click on a cell changes nothing. Pick a login to edit.
      </p>
      <p :if={@read_only} id="matrix-mode">
        <strong>View only.</strong>
        Your account cannot change access; a click on a cell changes nothing.
      </p>
    </div>
    """
  end

  attr :cert, :map, required: true, doc: "the dialog state of `SsmWeb.AuthorizationsLive`"
  attr :principals, :list, required: true, doc: "the principal catalog"

  @doc """
  The principals of a certificate authority's access on one host and login:
  add the row, change its principals or revoke it.
  """
  def cert_modal(assigns) do
    assigns = assign(assigns, :warning, personal_login_warning(assigns.cert.login))

    ~H"""
    <.modal id="matrix-cert-modal" on_cancel={JS.push("cancel")}>
      <:title>Certificate access: {@cert.label}</:title>
      <.form
        for={%{}}
        as={:cert}
        id="matrix-cert-form"
        phx-submit="matrix-cert-save"
        class="space-y-3"
      >
        <.principal_picker
          id="matrix-cert-principals"
          name="cert[principals][]"
          principals={@principals}
          selected={@cert.selected}
          errors={@cert.errors}
          warning={@warning}
        />
        <div class="modal-action">
          <button
            :if={@cert.exists}
            id="matrix-cert-revoke"
            type="button"
            class="btn btn-error btn-outline mr-auto"
            phx-click="matrix-cert-revoke"
            data-confirm={"Revoke #{@cert.label}? The key lines leave the host at its next sync."}
          >
            Revoke access
          </button>
          <button type="button" class="btn btn-ghost" phx-click="cancel">Cancel</button>
          <button
            id="matrix-cert-save"
            type="submit"
            class="btn btn-primary"
            data-confirm={@warning}
          >
            {if @cert.exists, do: "Save principals", else: "Add access"}
          </button>
        </div>
      </.form>
    </.modal>
    """
  end
end
