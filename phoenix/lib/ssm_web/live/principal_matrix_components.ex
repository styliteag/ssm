defmodule SsmWeb.PrincipalMatrixComponents do
  @moduledoc """
  The Access page's hosts x principals matrix (`?view=principals`). In the
  `all` logins view a cell counts the certificate authorities whose access
  on that host carries the principal. With one login, an admin edits the
  selected authority (`?ca=`): a cell shows whether its access there carries
  the principal and a click (`pmatrix-toggle`) adds or removes it - the
  first principal creates the access, the last one revokes it (asked
  first). The hover names every authority. The data is
  `SsmWeb.AccessMatrix` with principals as its rows; the table shows them as
  columns and the hosts as rows (row bounds for hosts, column bounds for
  principals). The controls send the user matrix's events (`matrix-params`,
  `matrix-hide`, `matrix-more`).
  """

  use SsmWeb, :html

  import SsmWeb.PrincipalPicker, only: [personal_login_warning: 1]

  alias SsmWeb.{AccessMatrix, AccessMatrixComponents}

  attr :matrix, :map, required: true
  attr :opts, :map, required: true
  attr :login, :string, required: true
  attr :login_accounts, :list, required: true
  attr :sources, :map, required: true, doc: "`{principal, host_id}` => authority labels"
  attr :rows_limit, :integer, default: nil, doc: "requested hosts (\"Show more\"), nil = a page"
  attr :cols_limit, :integer, default: nil, doc: "requested principals, nil = a page"
  attr :cas, :list, default: [], doc: "the certificate authorities, by name"
  attr :ca, :integer, default: nil, doc: "the selected authority's id"
  attr :ca_rows, :map, default: %{}, doc: "host_id => the selected authority's principals there"
  attr :editable, :boolean, default: false

  def principal_matrix(assigns) do
    # hosts are the rows here (more fit down than across), principals the
    # columns: the host axis uses the row bounds, the principal axis the column bounds
    %{rows: all_principals, cols: all_hosts} = assigns.matrix

    {host_count, principal_count} =
      AccessMatrix.window(
        length(all_hosts),
        length(all_principals),
        assigns.rows_limit,
        assigns.cols_limit
      )

    principals = Enum.take(all_principals, principal_count)
    hosts = Enum.take(all_hosts, host_count)
    shown = {host_count, principal_count}
    totals = {length(all_hosts), length(all_principals)}

    assigns =
      assign(assigns,
        grid: grid(assigns, hosts, principals),
        ca_name: Enum.find_value(assigns.cas, &(&1.id == assigns.ca && &1.username)),
        login_text: if(assigns.login == "all", do: "as any login", else: "as #{assigns.login}"),
        col_heads: Enum.map(principals, &{&1.id, Map.get(assigns.matrix.row_totals, &1.id, 0)}),
        shown_hosts: length(hosts),
        shown_principals: length(principals),
        total_hosts: length(assigns.matrix.cols),
        total_principals: length(assigns.matrix.rows),
        more_hosts: AccessMatrix.more(:rows, shown, totals),
        more_principals: AccessMatrix.more(:cols, shown, totals)
      )

    ~H"""
    <div id="principal-matrix" class="space-y-3">
      <.controls opts={@opts} login={@login} login_accounts={@login_accounts} cas={@cas} ca={@ca} />

      <p :if={@matrix.cols == [] or @matrix.rows == []} id="pmatrix-empty" class="text-sm opacity-60">
        {if @matrix.rows == [],
          do: "No principal matches: add principals on the Certificates page.",
          else: "No host matches the filters."}
      </p>

      <div
        :if={@matrix.cols != [] and @matrix.rows != []}
        class="max-h-[75vh] overflow-auto rounded-box border border-base-300"
      >
        <table class="table table-xs w-auto border-collapse">
          <thead>
            <tr>
              <th class="sticky left-0 top-0 z-30 w-44 min-w-44 max-w-44 bg-base-200 align-bottom">
                Hosts / Principals
              </th>
              <th
                class="sticky left-44 top-0 z-30 w-12 min-w-12 bg-base-200 text-center align-bottom"
                title="Principals given on this host"
              >
                Principals
              </th>
              <th
                :for={{name, total} <- @col_heads}
                id={"pmatrix-col-#{name}"}
                class="sticky top-0 z-20 bg-base-200 px-1 pb-1 text-center align-bottom"
              >
                <span class="inline-block max-h-36 truncate whitespace-nowrap font-mono [writing-mode:vertical-rl] rotate-180">
                  {name}
                </span>
                <div class="tabular-nums text-xs opacity-70" title="Number of hosts per principal">
                  {total}
                </div>
              </th>
            </tr>
          </thead>
          <tbody>
            <tr
              :for={{host, total, cells} <- @grid}
              id={"pmatrix-host-#{host.id}"}
              class="hover:bg-base-200"
            >
              <th class="sticky left-0 z-10 w-44 min-w-44 max-w-44 truncate bg-base-100 font-medium">
                <.host_link
                  id={host.id}
                  name={host.name}
                  title={"#{host.name} (#{host.address}) — open in the diff viewer"}
                />
              </th>
              <td class="sticky left-44 z-10 w-12 min-w-12 bg-base-100 text-center tabular-nums text-xs opacity-80">
                {total}
              </td>
              <td
                :for={{name, cas, on} <- cells}
                class="border border-base-300/50 p-0.5 text-center"
              >
                <button
                  :if={@editable}
                  id={"pmatrix-cell-#{name}-#{host.id}"}
                  type="button"
                  class={[
                    "btn btn-square btn-xs border-0",
                    (on && "btn-success bg-success/20 text-success hover:bg-success/40") ||
                      "btn-ghost text-base-content/25 hover:text-primary"
                  ]}
                  phx-click="pmatrix-toggle"
                  phx-value-principal={name}
                  phx-value-host-id={host.id}
                  data-confirm={toggle_confirm(name, host, @ca_name, @login, on)}
                  title={cell_title(name, host, cas)}
                >
                  <.icon :if={on} name="hero-check" class="size-3.5" />
                  <.icon :if={!on} name="hero-x-mark" class="size-3.5" />
                </button>
                <span
                  :if={!@editable}
                  id={"pmatrix-cell-#{name}-#{host.id}"}
                  class={[
                    "badge badge-sm",
                    (cas != [] && "badge-success") || "badge-ghost opacity-40"
                  ]}
                  title={cell_title(name, host, cas)}
                >
                  {length(cas)}
                </span>
              </td>
            </tr>
          </tbody>
        </table>
      </div>

      <div
        :if={@matrix.cols != [] and @matrix.rows != []}
        class="flex flex-wrap items-center gap-x-4 gap-y-1 text-sm"
      >
        <span id="pmatrix-shown" class="opacity-70">
          {AccessMatrixComponents.count_text(@shown_hosts, @total_hosts, "hosts")} × {AccessMatrixComponents.count_text(
            @shown_principals,
            @total_principals,
            "principals"
          )}
        </span>
        <.button
          :if={@more_hosts}
          id="pmatrix-more-hosts"
          phx-click="matrix-more"
          phx-value-axis="rows"
        >
          Show more hosts
        </.button>
        <.button
          :if={@more_principals}
          id="pmatrix-more-principals"
          phx-click="matrix-more"
          phx-value-axis="cols"
        >
          Show more principals
        </.button>
      </div>

      <p :if={@editable} id="pmatrix-mode" class="text-xs opacity-80">
        <strong>Editable.</strong>
        A click adds or removes the principal on {@ca_name}'s access {@login_text} (removing asks
        first; the last principal revokes the access). A host gets the change at its next sync.
        Hover a cell for every authority that gives the principal there.
      </p>
      <p :if={!@editable} id="pmatrix-mode" class="text-xs opacity-80">
        <strong>View only.</strong>
        A cell counts the certificate authorities that give the principal on the host {@login_text}; hover it for their names.
        <span :if={@login == "all"}>Pick a login to edit.</span>
      </p>
    </div>
    """
  end

  # plain visible data, as in the user matrix: the template reads no big map;
  # one row per host; `on` is whether the selected authority's access there
  # carries the principal
  defp grid(%{matrix: matrix, sources: sources, ca_rows: ca_rows}, hosts, principals) do
    for host <- hosts do
      given = Map.get(ca_rows, host.id, [])

      cells =
        for %{id: name} <- principals do
          {name, Map.get(sources, {name, host.id}, []), name in given}
        end

      {host, Map.get(matrix.col_totals, host.id, 0), cells}
    end
  end

  # removing asks first (the last principal revokes the access); adding asks
  # only on a personal login, where a principal admits a whole group
  defp toggle_confirm(name, host, ca, login, true) do
    "Remove #{name} from #{ca} on #{host.name} as #{login}? If it is the last principal " <>
      "there, the access is revoked. The key lines change at the next sync."
  end

  defp toggle_confirm(_name, _host, _ca, login, false), do: personal_login_warning(login)

  defp cell_title(name, host, []), do: "#{name} on #{host.name}: no certificate authority"
  defp cell_title(name, host, cas), do: "#{name} on #{host.name}: #{Enum.join(cas, ", ")}"

  attr :opts, :map, required: true
  attr :login, :string, required: true
  attr :login_accounts, :list, required: true
  attr :cas, :list, required: true
  attr :ca, :integer, default: nil

  defp controls(assigns) do
    ~H"""
    <form id="pmatrix-form" phx-change="matrix-params" phx-submit="matrix-params" class="space-y-2">
      <div class="flex flex-wrap items-end gap-3">
        <label class="fieldset w-52">
          <span class="label mb-1">Access as login</span>
          <select id="pmatrix-login" name="login" class="select select-sm w-full">
            {Phoenix.HTML.Form.options_for_select(
              [{"any login", "all"}] ++
                Enum.map(@login_accounts, fn {login, count} -> {"#{login} (#{count})", login} end),
              @login
            )}
          </select>
        </label>
        <label :if={@cas != []} class="fieldset w-56">
          <span class="label mb-1">Certificate authority</span>
          <select id="pmatrix-ca" name="ca" class="select select-sm w-full">
            {Phoenix.HTML.Form.options_for_select(Enum.map(@cas, &{&1.username, &1.id}), @ca)}
          </select>
        </label>
        <label class="fieldset w-48">
          <span class="label mb-1">Search principals</span>
          <input
            type="search"
            name="q"
            value={@opts.q}
            placeholder="Principal…"
            class="input input-sm w-full"
            phx-debounce="300"
            autocomplete="off"
          />
        </label>
        <label class="fieldset w-52">
          <span class="label mb-1">Filter hosts</span>
          <input
            type="search"
            name="host"
            value={@opts.host}
            placeholder="Name, address or customer…"
            class="input input-sm w-full"
            phx-debounce="300"
            autocomplete="off"
          />
        </label>
      </div>
      <div class="flex flex-wrap items-center gap-x-5 gap-y-2 text-sm">
        <AccessMatrixComponents.hide_toggle id="matrix-hide-rows" axis="rows" on={@opts.hide_rows}>
          Only principals in use
        </AccessMatrixComponents.hide_toggle>
        <AccessMatrixComponents.hide_toggle id="matrix-hide-cols" axis="cols" on={@opts.hide_cols}>
          Only hosts with principals
        </AccessMatrixComponents.hide_toggle>
      </div>
    </form>
    """
  end
end
