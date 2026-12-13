defmodule Ssm.Certs.Principals do
  @moduledoc """
  Certificate principals of an access row: the names an SSH user
  certificate must carry one of (`principals="a,b"` in authorized_keys).

  Pure. A name is lower-case `[a-z0-9][a-z0-9._-]{0,63}` (the limits of the
  CA's signer), a row holds 1 to 32 of them, stored sorted and once each so
  the rendered line is stable.
  """

  @name ~r/\A[a-z0-9][a-z0-9._-]{0,63}\z/
  @max 32

  @doc "The most principals one row may carry."
  @spec max() :: pos_integer()
  def max, do: @max

  @doc "Is `name` a valid principal name?"
  @spec valid_name?(term()) :: boolean()
  def valid_name?(name), do: is_binary(name) and Regex.match?(@name, name)

  @doc "Sorted, once each; nil for none (also for nil and non-lists)."
  @spec normalize(term()) :: [String.t()] | nil
  def normalize(names) when is_list(names) do
    case names |> Enum.reject(&(&1 in [nil, ""])) |> Enum.uniq() |> Enum.sort() do
      [] -> nil
      sorted -> sorted
    end
  end

  def normalize(_other), do: nil

  @doc "`:ok` for nil, an empty or a valid list; `{:error, message}` otherwise."
  @spec validate([String.t()] | nil) :: :ok | {:error, String.t()}
  def validate(nil), do: :ok

  def validate(names) when is_list(names) do
    cond do
      length(names) > @max -> {:error, "has more than #{@max} principals"}
      bad = Enum.find(names, &(not valid_name?(&1))) -> {:error, bad_name(bad)}
      true -> :ok
    end
  end

  def validate(_other), do: {:error, "must be a list of principal names"}

  defp bad_name(name),
    do: "has an invalid principal #{inspect(name)} (lower-case letters, digits, . _ -)"

  @doc """
  The authorized_keys options of a certificate authority's line:
  `cert-authority,principals="a,b"`, followed by the row's own `options`
  (restrictions such as `from="…"`) when it has any. `{:error,
  :no_principals}` for none and `{:error, :invalid_principals}` for a list
  that fails `validate/1`: such a line is never written.
  """
  @spec options([String.t()] | nil, String.t() | nil) ::
          {:ok, String.t()} | {:error, :no_principals | :invalid_principals}
  def options(principals, options) do
    case {normalize(principals), validate(principals)} do
      {nil, _} -> {:error, :no_principals}
      {_names, {:error, _}} -> {:error, :invalid_principals}
      {names, :ok} -> {:ok, join(names, options)}
    end
  end

  defp join(names, options) do
    head = ~s(cert-authority,principals="#{Enum.join(names, ",")}")

    case String.trim(options || "") do
      "" -> head
      rest -> head <> "," <> rest
    end
  end
end
