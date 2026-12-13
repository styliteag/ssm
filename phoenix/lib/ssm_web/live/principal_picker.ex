defmodule SsmWeb.PrincipalPicker do
  @moduledoc """
  The principal checkboxes of a certificate authority's access row
  (`Ssm.Certs.Access`), shared by the Access page's form, its bulk dialog
  and the matrix dialog, and the warning against personal logins.
  """

  use SsmWeb, :html

  @doc """
  The warning for certificate access on `login`, or nil: a principal admits
  a whole group, so on a login other than root every member could log in as
  that account.
  """
  @spec personal_login_warning(term()) :: String.t() | nil
  def personal_login_warning(login) when is_binary(login) do
    case String.trim(login) do
      login when login in ["", "root"] ->
        nil

      login ->
        "Every member of the chosen groups can log in as #{login}. " <>
          "Use certificate access on shared accounts only, never on a personal one."
    end
  end

  def personal_login_warning(_login), do: nil

  attr :id, :string, required: true
  attr :name, :string, required: true
  attr :principals, :list, required: true
  attr :selected, :list, required: true
  attr :errors, :list, required: true
  attr :warning, :string, default: nil

  @doc """
  One checkbox per catalog entry. The empty hidden value keeps the field in
  the params when nothing is ticked.
  """
  def principal_picker(assigns) do
    ~H"""
    <fieldset id={@id} class="space-y-1">
      <legend class="text-sm font-medium">Certificate principals</legend>
      <p class="text-xs opacity-70">
        A certificate of this authority with one of the ticked principals may log in.
      </p>
      <input type="hidden" name={@name} value="" />
      <p :if={@principals == []} class="text-sm opacity-70">
        The catalog is empty: add principals on the
        <.link navigate={~p"/cert-authorities"} class="link">Certificate authorities</.link>
        page.
      </p>
      <div class="grid gap-x-4 sm:grid-cols-2">
        <label :for={principal <- @principals} class="label cursor-pointer justify-start gap-2">
          <input
            type="checkbox"
            class="checkbox checkbox-sm"
            id={"#{@id}-#{principal.name}"}
            name={@name}
            value={principal.name}
            checked={principal.name in @selected}
          />
          <span class="font-mono text-sm">{principal.name}</span>
          <span :if={principal.description} class="truncate text-xs opacity-60">
            {principal.description}
          </span>
        </label>
      </div>
      <p :for={message <- @errors} class="text-sm text-error">{message}</p>
      <div :if={@warning} id={"#{@id}-warning"} role="alert" class="alert alert-warning text-sm">
        {@warning}
      </div>
    </fieldset>
    """
  end
end
