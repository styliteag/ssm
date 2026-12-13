defmodule SsmWeb.HostSetup do
  @moduledoc """
  The diff page's "Connect this host" checklist: shown while the host key
  is not pinned or ssm could not get in yet (`Ssm.HostStatus` unchecked,
  auth failed, host key changed). An unreachable host keeps the plain read
  error: that is a network or host problem, not a setup step. Three steps, each `ok | todo | error` (`data-state`):

    1. the host key is pinned (`Ssm.Hosts.PinState`; an admin opens the
       host key dialog, `host-key-open`)
    2. ssm's own key (`Ssm.Ssh.OwnKey`, via `config :ssm, :own_key`) is in
       the connection user's `authorized_keys` — error when the host
       refused it, ok once a read worked
    3. a read (`refresh`)

  Display only; every action is an existing event of the page.
  """

  use SsmWeb, :html

  alias Ssm.Hosts.PinState

  @doc """
  Does the host still need connecting: no pinned host key (ssm refuses to
  connect), or a status that means ssm has not read it?
  """
  @spec needed?(Ssm.Hosts.Host.t(), term()) :: boolean()
  def needed?(host, status), do: PinState.of(host) == :unpinned or unread?(status)

  defp unread?(:unchecked), do: true

  defp unread?({kind, _message}) when kind in [:auth_failed, :host_key_changed], do: true

  defp unread?(_status), do: false

  attr :host, :map, required: true
  attr :status, :any, required: true
  attr :admin, :boolean, required: true
  attr :loading, :boolean, required: true
  attr :error, :string, default: nil, doc: "the last read's error, shown small"

  def checklist(assigns) do
    assigns =
      assign(assigns,
        pin: pin_state(assigns.host, assigns.status),
        own: own_state(assigns.status),
        own_line: own_line()
      )

    ~H"""
    <section
      id="host-setup"
      class="space-y-3 rounded-box border border-base-300 bg-base-200/60 p-4"
      aria-labelledby="host-setup-title"
    >
      <div>
        <h3 id="host-setup-title" class="font-semibold">Connect {@host.name}</h3>
        <p class="text-sm opacity-80">
          ssm has not read this host yet. Three steps, then it shows the host's keys here.
        </p>
        <p :if={@error} id="host-setup-error" class="mt-1 text-xs text-error">
          Last attempt: {@error}
        </p>
      </div>

      <ol class="space-y-3">
        <.step id="host-setup-pin" state={@pin} number={1} title="Pin the host's SSH key">
          <:body>
            {pin_text(@pin)}
          </:body>
          <:action :if={@pin != :ok and @admin}>
            <button
              id="host-setup-pin-open"
              type="button"
              class="btn btn-sm btn-primary"
              phx-click="host-key-open"
            >
              <.icon name="hero-key" class="size-4" /> Pin host key
            </button>
          </:action>
          <:action :if={@pin != :ok and not @admin}>
            <span class="text-xs opacity-70">An admin pins it.</span>
          </:action>
        </.step>

        <.step
          id="host-setup-own-key"
          state={@own}
          number={2}
          title={"Put ssm's key into #{@host.username}'s authorized_keys"}
        >
          <:body>
            <span :if={@own == :error}>The host refused ssm's key. </span>
            Add this line to <code class="font-mono">~{@host.username}/.ssh/authorized_keys</code>
            on the host (on pfSense, OPNsense or TrueNAS: to the user's keys in the web interface).
            <div :if={@own_line} class="mt-2 flex items-center gap-2">
              <code class="min-w-0 truncate rounded-field bg-base-100 px-2 py-1 font-mono text-xs">
                {@own_line}
              </code>
              <.copy_text id="host-setup-copy-own-key" text={@own_line} title="Copy ssm's key line" />
            </div>
            <p :if={!@own_line} class="mt-1 text-error">
              ssm's own key is not available (SSH_KEY); ask whoever runs ssm.
            </p>
          </:body>
        </.step>

        <.step id="host-setup-read" state={:todo} number={3} title="Read the host">
          <:body>When both are done, read the host. Nothing is written.</:body>
          <:action>
            <button
              id="host-setup-read-button"
              type="button"
              class="btn btn-sm"
              phx-click="refresh"
              disabled={@loading or @pin != :ok}
            >
              <.icon
                name="hero-arrow-path"
                class={["size-4", @loading && "motion-safe:animate-spin"]}
              /> Read now
            </button>
          </:action>
        </.step>
      </ol>
    </section>
    """
  end

  attr :id, :string, required: true
  attr :state, :atom, required: true
  attr :number, :integer, required: true
  attr :title, :string, required: true
  slot :body, required: true
  slot :action

  defp step(assigns) do
    ~H"""
    <li id={@id} data-state={@state} class="flex gap-3">
      <span
        class={[
          "mt-0.5 flex size-6 flex-none items-center justify-center rounded-full text-xs font-semibold",
          step_class(@state)
        ]}
        aria-hidden="true"
      >
        <.icon :if={@state == :ok} name="hero-check" class="size-4" />
        <.icon :if={@state == :error} name="hero-exclamation-triangle" class="size-4" />
        <span :if={@state == :todo}>{@number}</span>
      </span>
      <div class="min-w-0 flex-1 space-y-1">
        <p class="text-sm font-medium">
          {@title}
          <span class="sr-only">({state_text(@state)})</span>
        </p>
        <div class="text-sm opacity-80">{render_slot(@body)}</div>
      </div>
      <div :if={@action != []} class="flex-none self-center">{render_slot(@action)}</div>
    </li>
    """
  end

  defp step_class(:ok), do: "bg-success text-success-content"
  defp step_class(:error), do: "bg-error text-error-content"
  defp step_class(:todo), do: "bg-base-300"

  defp state_text(:ok), do: "done"
  defp state_text(:error), do: "needs attention"
  defp state_text(:todo), do: "to do"

  defp pin_state(_host, {:host_key_changed, _}), do: :error

  defp pin_state(host, _status),
    do: if(PinState.of(host) == :unpinned, do: :todo, else: :ok)

  defp pin_text(:ok), do: "Pinned: ssm only connects when the host shows this key."

  defp pin_text(:todo),
    do:
      "Not pinned yet: ssm refuses to connect until it knows the host's key. Compare it with the host's console."

  defp pin_text(:error),
    do: "The host shows a different key than the pinned one. Check why before you accept it."

  defp own_state({:auth_failed, _}), do: :error
  defp own_state(_status), do: :todo

  # ssm's public key as one authorized_keys line
  defp own_line do
    module = Application.get_env(:ssm, :own_key, Ssm.Ssh.OwnKey)

    case module.public_key() do
      {:ok, key} -> key <> " ssm"
      {:error, _} -> nil
    end
  end
end
