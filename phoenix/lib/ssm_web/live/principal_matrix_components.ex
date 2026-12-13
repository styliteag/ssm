defmodule SsmWeb.PrincipalMatrixComponents do
  @moduledoc """
  The Access page's principals x hosts matrix (`?view=principals`). In the
  `all` logins view a cell counts the certificate authorities whose access
  on that host carries the principal. With one login, an admin edits the
  selected authority (`?ca=`): a cell shows whether its access there carries
  the principal and a click (`pmatrix-toggle`) adds or removes it - the
  first principal creates the access, the last one revokes it (asked
  first). The hover names every authority. The data is
  `SsmWeb.AccessMatrix` with principals as rows; the controls send the user
  matrix's events (`matrix-params`, `matrix-hide`, `matrix-more`).
  """

  use SsmWeb, :html

  import SsmWeb.PrincipalPicker, only: [personal_login_warning: 1]

  alias SsmWeb.AccessMatrix
  alias SsmWeb.AccessMatrixComponents

  attr :matrix, :map, required: true
  attr :opts, :map, required: true
  attr :login, :string, required: true
  attr :login_accounts, :list, required: true
  attr :sources, :map, required: true, doc: "`{principal, host_id}` => authority labels"
  attr :rows_limit, :integer, required: true
  attr :cols_limit, :integer, required: true
  attr :cas, :list, default: [], doc: "the certificate authorities, by name"
  attr :ca, :integer, default: nil, doc: "the selected authority's id"
  attr :ca_rows, :map, default: %{}, doc: "host_id => the selected authority's principals there"
  attr :editable, :boolean, default: false

  def principal_matrix(assigns) do
    rows = Enum.take(assigns.matrix.rows, assigns.rows_limit)
    cols = Enum.take(assigns.matrix.cols, assigns.cols_limit)

    assigns =
      assign(assigns,
        grid: grid(assigns, rows, cols),
        ca_name: Enum.find_value(assigns.cas, &(&1.id == assigns.ca && &1.username)),
        login_text: if(assigns.login == "all", do: "as any login", else: "as #{assigns.login}"),
        col_heads: Enum.map(cols, &{&1, Map.get(assigns.matrix.col_totals, &1.id, 0)}),
        shown_rows: length(rows),
        shown_cols: length(cols),
        total_rows: length(assigns.matrix.rows),
        total_cols: length(assigns.matrix.cols)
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
                Principals / Hosts
              </th>
              <th
                class="sticky left-44 top-0 z-30 w-12 min-w-12 bg-base-200 text-center align-bottom"
                title="Number of hosts per principal"
              >
                Hosts
              </th>
              <AccessMatrixComponents.host_header
                :for={{host, total} <- @col_heads}
                host={host}
                total={total}
                total_title="Principals given on this host"
              />
            </tr>
          </thead>
          <tbody>
            <tr
              :for={{name, total, cells} <- @grid}
              id={"pmatrix-row-#{name}"}
              class="hover:bg-base-200"
            >
              <th class="sticky left-0 z-10 w-44 min-w-44 max-w-44 truncate bg-base-100 font-mono font-medium">
                {name}
              </th>
              <td class="sticky left-44 z-10 w-12 min-w-12 bg-base-100 text-center tabular-nums text-xs opacity-80">
                {total}
              </td>
              <td
                :for={{host, cas, on} <- cells}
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
        <span class="opacity-70">
          {@shown_rows} of {@total_rows} principals, {@shown_cols} of {@total_cols} hosts
        </span>
        <.button
          :if={@shown_cols < @total_cols and @shown_cols < AccessMatrix.cols_max()}
          phx-click="matrix-more"
          phx-value-axis="cols"
        >
          Show more hosts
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
  # `on` is whether the selected authority's access there carries the principal
  defp grid(%{matrix: matrix, sources: sources, ca_rows: ca_rows}, rows, cols) do
    for %{id: name} <- rows do
      cells =
        for host <- cols do
          {host, Map.get(sources, {name, host.id}, []), name in Map.get(ca_rows, host.id, [])}
        end

      {name, Map.get(matrix.row_totals, name, 0), cells}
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
    <div class="flex flex-wrap items-end gap-3">
      <form
        id="pmatrix-form"
        phx-change="matrix-params"
        phx-submit="matrix-params"
        class="flex flex-wrap items-end gap-3"
      >
        <label class="fieldset mb-2 w-48">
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
        <label class="fieldset mb-2 w-52">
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
        <div class="w-52">
          <.input
            type="select"
            id="pmatrix-login"
            name="login"
            value={@login}
            label="Target login"
            options={
              [{"all logins", "all"}] ++
                Enum.map(@login_accounts, fn {login, count} -> {"#{login} (#{count})", login} end)
            }
          />
        </div>
        <div :if={@cas != []} class="w-56">
          <.input
            type="select"
            id="pmatrix-ca"
            name="ca"
            value={@ca}
            label="Certificate authority"
            options={Enum.map(@cas, &{&1.username, &1.id})}
          />
        </div>
      </form>
      <div class="mb-2 flex flex-wrap items-center gap-2">
        <button
          id="matrix-hide-rows"
          type="button"
          class={["btn btn-sm", @opts.hide_rows && "btn-primary"]}
          aria-pressed={to_string(@opts.hide_rows)}
          phx-click="matrix-hide"
          phx-value-axis="rows"
        >
          <.icon name="hero-eye-slash" class="size-4" /> Hide unused principals
        </button>
        <button
          id="matrix-hide-cols"
          type="button"
          class={["btn btn-sm", @opts.hide_cols && "btn-primary"]}
          aria-pressed={to_string(@opts.hide_cols)}
          phx-click="matrix-hide"
          phx-value-axis="cols"
        >
          <.icon name="hero-eye-slash" class="size-4" /> Hide hosts without principals
        </button>
      </div>
    </div>
    """
  end
end
