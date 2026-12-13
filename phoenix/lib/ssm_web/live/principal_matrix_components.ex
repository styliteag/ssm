defmodule SsmWeb.PrincipalMatrixComponents do
  @moduledoc """
  The Access page's principals x hosts matrix (`?view=principals`), read
  only: a cell counts the certificate authorities whose access on that host
  (as the chosen login, or any login in the `all` view) carries the
  principal, and names them on hover. The data is `SsmWeb.AccessMatrix`
  with principals as rows; the controls send the user matrix's events
  (`matrix-params`, `matrix-hide`, `matrix-more`), and principals are
  changed in the user matrix's certificate dialog or the list.
  """

  use SsmWeb, :html

  alias SsmWeb.AccessMatrix
  alias SsmWeb.AccessMatrixComponents

  attr :matrix, :map, required: true
  attr :opts, :map, required: true
  attr :login, :string, required: true
  attr :login_accounts, :list, required: true
  attr :sources, :map, required: true, doc: "`{principal, host_id}` => authority labels"
  attr :rows_limit, :integer, required: true
  attr :cols_limit, :integer, required: true

  def principal_matrix(assigns) do
    rows = Enum.take(assigns.matrix.rows, assigns.rows_limit)
    cols = Enum.take(assigns.matrix.cols, assigns.cols_limit)

    assigns =
      assign(assigns,
        grid: grid(assigns.matrix, assigns.sources, rows, cols),
        col_heads: Enum.map(cols, &{&1, Map.get(assigns.matrix.col_totals, &1.id, 0)}),
        shown_rows: length(rows),
        shown_cols: length(cols),
        total_rows: length(assigns.matrix.rows),
        total_cols: length(assigns.matrix.cols)
      )

    ~H"""
    <div id="principal-matrix" class="space-y-3">
      <.controls opts={@opts} login={@login} login_accounts={@login_accounts} />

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
                :for={{host, cas} <- cells}
                class="border border-base-300/50 p-0.5 text-center"
              >
                <span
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

      <p class="text-xs opacity-80">
        A cell counts the certificate authorities that give the principal on the host {if @login ==
                                                                                            "all",
                                                                                          do:
                                                                                            "as any login",
                                                                                          else:
                                                                                            "as #{@login}"}; hover it for their names.
        View only: change principals in the Matrix view (a certificate authority's cell) or the list.
      </p>
    </div>
    """
  end

  # plain visible data, as in the user matrix: the template reads no big map
  defp grid(matrix, sources, rows, cols) do
    for %{id: name} <- rows do
      cells = for host <- cols, do: {host, Map.get(sources, {name, host.id}, [])}
      {name, Map.get(matrix.row_totals, name, 0), cells}
    end
  end

  defp cell_title(name, host, []), do: "#{name} on #{host.name}: no certificate authority"
  defp cell_title(name, host, cas), do: "#{name} on #{host.name}: #{Enum.join(cas, ", ")}"

  attr :opts, :map, required: true
  attr :login, :string, required: true
  attr :login_accounts, :list, required: true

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
