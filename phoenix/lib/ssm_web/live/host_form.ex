defmodule SsmWeb.HostForm do
  @moduledoc """
  Host edits shared by the hosts page (`SsmWeb.HostsLive`) and the diff
  page's single-host view (`SsmWeb.DiffLive`): the edit form, enable /
  disable, and the "Managed logins" dialog's data. Every write goes through
  the scope (`Hosts.update_host/3`) and logs one `Ssm.Activity.Entries`
  entry; the callers re-read the host through the scope before calling.

  The form's event names are attributes, so each page keeps its own.
  """

  use SsmWeb, :html

  alias Ssm.Activity.Entries
  alias Ssm.Hosts
  alias Ssm.Hosts.{Host, ManagedLogins}

  @jump_host_locked "Read-only: this host is the jump host of other hosts, " <>
                      "so only an account that sees all hosts may change it."
  @outside_scope "Not available: your account is limited to some customers or host groups, " <>
                   "and this would act outside your scope."

  @doc "The message for a write a scoped account may not make."
  def outside_scope, do: @outside_scope

  @doc """
  The edit form for `host`: `{:ok, %{form, editing, jump_candidates}}`, or
  `{:error, text}` for a jump host only a global account may change.
  """
  def edit(scope, %Host{} = host) do
    if Hosts.editable?(scope, host) do
      {:ok,
       %{
         form: to_form(Hosts.change_host(host)),
         editing: host,
         jump_candidates: Hosts.jump_candidates(scope, host)
       }}
    else
      {:error, @jump_host_locked}
    end
  end

  @doc "The form after a change; `editing` is the host or nil for a new one."
  def validate(editing, params) do
    (editing || %Host{})
    |> Hosts.change_host(normalize_params(params))
    |> Map.put(:action, :validate)
    |> to_form()
  end

  @doc """
  The form's params as they are saved. Jump hosts are global objects
  (ADR-0012 §3): only an admin sets or changes `jump_via`; for everyone
  else the field keeps its stored value.
  """
  def save_params(params, admin?) do
    params = normalize_params(params)
    if admin?, do: params, else: Map.delete(params, "jump_via")
  end

  @doc """
  Save the edit of `host` (re-read through the scope by `Hosts.update_host/3`:
  a scoped user's connection fields are dropped) and log it.
  """
  def update(scope, %Host{} = host, params, admin?, actor) do
    with {:ok, updated} <- Hosts.update_host(scope, host, save_params(params, admin?)) do
      Entries.host(:update, updated, actor)
      {:ok, updated}
    end
  end

  @doc "Enable a disabled host or disable an enabled one, and log it."
  def toggle_disabled(scope, %Host{} = host, actor) do
    with {:ok, updated} <- Hosts.update_host(scope, host, %{disabled: !host.disabled}) do
      action = if updated.disabled, do: :disable, else: :enable
      Entries.host(action, updated, actor)
      {:ok, updated, action}
    end
  end

  @doc "The text for a refused host write."
  def error_text(:not_found), do: "Host not found."
  def error_text(:jump_host), do: @jump_host_locked

  def error_text({:jump_host_in_use, names}),
    do: "Cannot delete this host: it is the jump host of #{Enum.join(names, ", ")}."

  @doc "The \"Managed logins\" dialog's data for `host`."
  def managed(%Host{} = host),
    do: %{host: host, logins: ManagedLogins.list(host.id), busy: false}

  @doc "The text for a login that was not forgotten."
  def forget_error(:managed_login_not_found), do: "it is not managed (any more)."
  def forget_error({_tag, message}) when is_binary(message), do: message
  def forget_error(reason), do: SsmWeb.ErrorText.reason(reason)

  # A cleared select posts `""`; Ecto's cast treats `""` as a missing value
  # rather than an explicit nil, so map it here (the jump_via pattern).
  defp normalize_params(params) do
    Map.update(params, "jump_via", nil, fn
      "" -> nil
      value -> value
    end)
  end

  attr :form, :any, required: true
  attr :editing, :any, required: true
  attr :jump_candidates, :list, required: true
  attr :admin, :boolean, required: true
  attr :global, :boolean, required: true
  attr :change, :string, default: "validate"
  attr :submit, :string, default: "save"
  attr :cancel, :string, default: "cancel"

  def host_form(assigns) do
    ~H"""
    <div>
      <.form for={@form} id="host-form" phx-change={@change} phx-submit={@submit} class="space-y-2">
        <.input field={@form[:name]} type="text" label="Name" required />
        <div class="grid grid-cols-3 gap-3">
          <div class="col-span-2">
            <.input
              field={@form[:address]}
              type="text"
              label="Address"
              required
              readonly={!@global}
            />
          </div>
          <.input field={@form[:port]} type="number" label="Port" required readonly={!@global} />
        </div>
        <.input
          field={@form[:username]}
          type="text"
          label="Connection user (ssm logs in as)"
          required
          readonly={!@global}
        />
        <p :if={!@global} id="host-form-connection-hint" class="-mt-1 text-xs opacity-70">
          Address, port and login user are set by an account that sees all hosts.
        </p>
        <p
          :if={@form[:username].value not in [nil, "", "root"]}
          id="host-form-limited-hint"
          class="-mt-1 text-xs opacity-70"
        >
          Not root: ssm will only see and manage the authorized_keys files this user can access.
        </p>
        <.input
          field={@form[:jump_via]}
          searchable
          type="select"
          label="Jump via"
          prompt="None (direct connection)"
          options={Enum.map(@jump_candidates, &{&1.name, &1.id})}
          disabled={!@admin}
        />
        <p :if={!@admin} id="host-form-jump-hint" class="-mt-1 text-xs opacity-70">
          Jump hosts are set by an admin.
        </p>
        <.input field={@form[:comment]} type="text" label="Comment" />
        <.input field={@form[:disabled]} type="checkbox" label="Disabled (blocks all SSH)" />

        <div class="modal-action">
          <button type="button" class="btn btn-ghost" phx-click={@cancel}>Cancel</button>
          <button type="submit" class="btn btn-primary">
            {if @editing, do: "Save changes", else: "Create host"}
          </button>
        </div>
      </.form>
    </div>
    """
  end
end
