defmodule SsmWeb.AccessMatrix do
  @moduledoc """
  The users x hosts matrix of the Access page (ADR-0014 "Matrix"), pure data:
  URL state, filters, hide-empty, sort and totals. `SsmWeb.AccessMatrixComponents`
  renders it.

  URL parameters (defaults are not written):

    * `?q=` search over user names (rows)
    * `?f[host]=` filter over host name, address and customer (columns)
    * `?sort=user:desc,col_total:desc` - `user` / `row_total` sort the rows,
      `host` / `col_total` the columns; per axis the first key counts,
      default `user:asc` and `host:asc`
    * `?hide=rows,cols` - hide rows / columns without access
    * `?login=` the target login, `all` is the view-only count over all logins
    * `?kind=keys|ca` - only SSH users with keys (kind `person`) or only
      certificate authorities (kind `ca`, their rows carry principals)
    * `?ca=` the certificate authority the principals view edits (its id)

  Totals are the number of hosts per user (row) and of users per host
  (column), over the filtered axes and computed once in `build/6`, not per
  cell. Hiding empty rows and columns follows from those totals.
  """

  @type dir :: :asc | :desc
  @type opts :: %{
          q: String.t(),
          host: String.t(),
          row_sort: {:name | :total, dir()},
          col_sort: {:name | :total, dir()},
          hide_rows: boolean(),
          hide_cols: boolean(),
          kind: :all | :keys | :ca,
          ca: pos_integer() | nil
        }

  @sort_keys %{
    "user" => {:row, :name},
    "row_total" => {:row, :total},
    "host" => {:col, :name},
    "col_total" => {:col, :total}
  }
  @default_sort {:name, :asc}

  @doc "Matrix options from the URL params of the page."
  @spec parse(map()) :: opts()
  def parse(params) do
    sorts = parse_sort(params["sort"])
    hide = parse_hide(params["hide"])

    %{
      q: text(params["q"]),
      host: text(get_in_map(params["f"], "host")),
      row_sort: Map.get(sorts, :row, @default_sort),
      col_sort: Map.get(sorts, :col, @default_sort),
      hide_rows: "rows" in hide or params["authorized"] == "1",
      hide_cols: "cols" in hide,
      kind: parse_kind(params["kind"]),
      ca: parse_ca(params["ca"])
    }
  end

  @doc "The `ca` URL value: a positive id, anything else is nil."
  @spec parse_ca(term()) :: pos_integer() | nil
  def parse_ca(value) when is_binary(value) do
    case Integer.parse(value) do
      {id, ""} when id > 0 -> id
      _ -> nil
    end
  end

  def parse_ca(_value), do: nil

  @doc "The `kind` URL value: `keys`, `ca`, anything else is all."
  @spec parse_kind(term()) :: :all | :keys | :ca
  def parse_kind("keys"), do: :keys
  def parse_kind("ca"), do: :ca
  def parse_kind(_value), do: :all

  defp text(value) when is_binary(value), do: String.trim(value)
  defp text(_value), do: ""

  defp get_in_map(%{} = map, key), do: map[key]
  defp get_in_map(_other, _key), do: nil

  defp parse_hide(value) when is_binary(value), do: String.split(value, ",", trim: true)
  defp parse_hide(_value), do: []

  # first valid key per axis wins
  defp parse_sort(value) when is_binary(value) do
    value
    |> String.split(",", trim: true)
    |> Enum.reduce(%{}, fn entry, acc ->
      with [key, dir] <- String.split(entry, ":"),
           {axis, field} <- Map.get(@sort_keys, key),
           {:ok, dir} <- direction(dir) do
        Map.put_new(acc, axis, {field, dir})
      else
        _ -> acc
      end
    end)
  end

  defp parse_sort(_value), do: %{}

  defp direction("asc"), do: {:ok, :asc}
  defp direction("desc"), do: {:ok, :desc}
  defp direction(_other), do: :error

  @doc """
  URL query of `opts` and `login` (nil: the page picks) for `view` (the user
  matrix `matrix` or the principals matrix `principals`), defaults left out.
  """
  @spec to_query(opts(), String.t() | nil, String.t()) :: map()
  def to_query(opts, login, view \\ "matrix") do
    %{"view" => view}
    |> put_present("login", login)
    |> put_present("q", opts.q)
    |> put_present("f", host_filter(opts.host))
    |> put_present("sort", sort_param(opts))
    |> put_present("hide", hide_param(opts))
    |> put_present("kind", kind_param(opts.kind))
    |> put_present("ca", opts.ca && Integer.to_string(opts.ca))
  end

  defp kind_param(:all), do: nil
  defp kind_param(kind), do: Atom.to_string(kind)

  defp put_present(map, _key, value) when value in ["", nil, %{}], do: map
  defp put_present(map, key, value), do: Map.put(map, key, value)

  defp host_filter(""), do: nil
  defp host_filter(host), do: %{"host" => host}

  defp sort_param(opts) do
    [{"user", "row_total", opts.row_sort}, {"host", "col_total", opts.col_sort}]
    |> Enum.reject(fn {_name, _total, sort} -> sort == @default_sort end)
    |> Enum.map_join(",", fn
      {name, _total, {:name, dir}} -> "#{name}:#{dir}"
      {_name, total, {:total, dir}} -> "#{total}:#{dir}"
    end)
  end

  defp hide_param(opts) do
    [{opts.hide_rows, "rows"}, {opts.hide_cols, "cols"}]
    |> Enum.filter(&elem(&1, 0))
    |> Enum.map_join(",", &elem(&1, 1))
  end

  @doc """
  Rows, columns, cells and totals. `users` have `id`, `username` and
  optionally `kind` (missing = a user with keys), `hosts`
  `id`, `name`, `address` and `customer_id` (named by `customers`), `entries`
  are `{user_id, host_id, login}`. `login` is one login or `"all"`.

  Returns `%{mode, cells, rows, cols, row_totals, col_totals, total}`; `cells`
  maps `{user_id, host_id}` to the number of entries (always 1 for one login).
  """
  @spec build(opts(), String.t(), [map()], [map()], [tuple()], map()) :: map()
  def build(opts, login, users, hosts, entries, customers \\ %{}) do
    users = Enum.filter(users, &(contains?(&1.username, opts.q) and kind?(&1, opts.kind)))
    hosts = Enum.filter(hosts, &host_matches?(&1, opts.host, customers))
    cells = tally(entries, login, ids(users), ids(hosts))
    {row_totals, col_totals} = totals(cells)

    %{
      mode: if(login == "all", do: :all, else: :login),
      cells: cells,
      rows: arrange(users, row_totals, opts.row_sort, opts.hide_rows, & &1.username),
      cols: arrange(hosts, col_totals, opts.col_sort, opts.hide_cols, & &1.name),
      row_totals: row_totals,
      col_totals: col_totals,
      total: map_size(cells)
    }
  end

  defp ids(items), do: MapSet.new(items, & &1.id)

  @doc "Is `user` a certificate authority (kind `ca`)?"
  @spec ca?(map()) :: boolean()
  def ca?(user), do: Map.get(user, :kind) == "ca"

  defp kind?(_user, :all), do: true
  defp kind?(user, :keys), do: not ca?(user)
  defp kind?(user, :ca), do: ca?(user)

  defp contains?(_text, ""), do: true

  defp contains?(text, needle),
    do: String.contains?(String.downcase(text), String.downcase(needle))

  defp host_matches?(host, needle, customers) do
    contains?(
      "#{host.name} #{host.address} #{Map.get(customers, host.customer_id)}",
      needle
    )
  end

  defp tally(entries, login, user_ids, host_ids) do
    Enum.reduce(entries, %{}, fn {user_id, host_id, entry_login}, cells ->
      if (login == "all" or entry_login == login) and
           MapSet.member?(user_ids, user_id) and MapSet.member?(host_ids, host_id) do
        Map.update(cells, {user_id, host_id}, 1, &(&1 + 1))
      else
        cells
      end
    end)
  end

  defp totals(cells) do
    Enum.reduce(cells, {%{}, %{}}, fn {{user_id, host_id}, _count}, {rows, cols} ->
      {Map.update(rows, user_id, 1, &(&1 + 1)), Map.update(cols, host_id, 1, &(&1 + 1))}
    end)
  end

  defp arrange(items, totals, sort, hide?, name_fun) do
    items
    |> Enum.reject(&(hide? and not Map.has_key?(totals, &1.id)))
    |> sorted(totals, sort, name_fun)
  end

  defp sorted(items, _totals, {:name, dir}, name_fun),
    do: Enum.sort_by(items, &{String.downcase(name_fun.(&1)), &1.id}, dir)

  # ties stay in name order whichever way the totals run
  defp sorted(items, totals, {:total, dir}, name_fun) do
    sign = if dir == :asc, do: 1, else: -1

    Enum.sort_by(
      items,
      &{sign * Map.get(totals, &1.id, 0), String.downcase(name_fun.(&1)), &1.id}
    )
  end

  # DOM bound. Columns (hosts; principals in the transposed view) are drawn
  # whole up to @cols_max, so no host hides behind a page. Rows are drawn
  # whole while rows x columns stay within @cell_budget, else a page of
  # rows that fills the budget; "Show more" adds the next one. Measured on
  # a prod build (2026-12-13): page load ~0.135 ms and a cell click ~0.011 ms
  # per drawn cell (20,000 cells: 3.7 s / 250 ms), so 6,000 cells load in
  # under a second.
  @cell_budget 6_000
  @cols_max 400
  @cols_page 100
  @rows_page 50

  @doc "The most cells a matrix draws before it pages its rows (`config :ssm, :matrix_cell_budget`)."
  @spec cell_budget() :: pos_integer()
  def cell_budget, do: Application.get_env(:ssm, :matrix_cell_budget, @cell_budget)

  @doc """
  The rows and columns drawn of a `rows_total` x `cols_total` table:
  every column up to the column bound, every row while the table fits the
  cell budget, else the requested rows (`nil`: one page of rows).
  """
  @spec window(non_neg_integer(), non_neg_integer(), pos_integer() | nil, pos_integer() | nil) ::
          {non_neg_integer(), non_neg_integer()}
  def window(rows_total, cols_total, rows_req, cols_req) do
    cols = min(cols_total, cols_req || @cols_max)

    rows =
      if rows_total * cols <= cell_budget(),
        do: rows_total,
        else: min(rows_total, rows_req || rows_page(cols))

    {rows, cols}
  end

  @doc """
  The size of `axis` (`:rows` or `:cols`) after "Show more" on the drawn
  `{rows, cols}` of `{rows_total, cols_total}`; `nil` when all are drawn.
  """
  @spec more(:rows | :cols, {non_neg_integer(), non_neg_integer()}, {integer(), integer()}) ::
          pos_integer() | nil
  def more(:rows, {rows, cols}, {rows_total, _cols_total}) when rows < rows_total,
    do: min(rows_total, rows + rows_page(cols))

  def more(:cols, {_rows, cols}, {_rows_total, cols_total}) when cols < cols_total,
    do: min(cols_total, cols + @cols_page)

  def more(_axis, _shown, _totals), do: nil

  # rows that fill the cell budget at this width, at least a page
  defp rows_page(cols), do: max(@rows_page, div(cell_budget(), max(cols, 1)))
end
