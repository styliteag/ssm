defmodule SsmWeb.HostKeyDialog do
  @moduledoc """
  The diff page's "Host key" dialog for one host (admin only): the pin and
  what the host presents, and the one action that fits.

    * `:unpinned` / `:preseeded` - "Pin host key" (`Ssm.Hosts.pin_host_key/2`:
      trust on first use, or check a pre-seeded fingerprint)
    * `:loading` - the host is being asked for its key (`offered_host_key/2`)
    * `:match` - the host presents the pinned key, nothing to do
    * `{:changed, offered}` - "Accept new host key", typed confirmation of
      the new fingerprint's last characters; `accept_host_key/3` stores it
      only if the host still presents exactly that key
    * `{:error, text}` - the host could not be asked

  State transitions are pure (`after_probe/2`, `after_pin/2`,
  `after_accept/2`); `SsmWeb.DiffLive` runs the SSH calls and the events.
  """

  use SsmWeb, :html

  alias Ssm.Hosts.PinState

  @type state ::
          :unpinned
          | :preseeded
          | :loading
          | :match
          | {:changed, map()}
          | {:error, String.t()}

  @doc "The dialog for `host` as it opens: confirmed pins ask the host first."
  @spec open(Ssm.Hosts.Host.t()) :: %{
          host_id: integer(),
          pinned: String.t() | nil,
          state: state()
        }
  def open(host) do
    state =
      case PinState.of(host) do
        :confirmed -> :loading
        other -> other
      end

    %{host_id: host.id, pinned: host.key_fingerprint, state: state}
  end

  @doc "The state after asking the host for its key."
  @spec after_probe(map(), {:ok, map()} | {:error, String.t()}) :: map()
  def after_probe(dialog, {:ok, offered}) do
    if same_key?(dialog.pinned, offered.fingerprint),
      do: %{dialog | state: :match},
      else: %{dialog | state: {:changed, offered}}
  end

  def after_probe(dialog, {:error, text}), do: %{dialog | state: {:error, text}}

  @doc "`{:done, message}` after a pin, or the dialog's next state."
  @spec after_pin(map(), term()) :: {:done, String.t()} | map()
  def after_pin(_dialog, {:ok, _status, host}),
    do: {:done, "Host key pinned: #{host.key_fingerprint}."}

  def after_pin(dialog, {:error, {:host_key_changed, %{pinned: pinned, offered: offered}}}),
    do: %{dialog | pinned: pinned, state: {:changed, offered}}

  def after_pin(dialog, {:error, text}) when is_binary(text),
    do: %{dialog | state: {:error, text}}

  @doc "`{:done, message}` after an accept, or the dialog's next state."
  @spec after_accept(map(), term()) :: {:done, String.t()} | map()
  def after_accept(_dialog, {:ok, host}),
    do: {:done, "Accepted the new host key #{host.key_fingerprint}. Reading the host again."}

  def after_accept(dialog, {:error, {:host_key_changed, %{offered: offered}}}),
    do: %{dialog | state: {:changed, offered}}

  def after_accept(dialog, {:error, text}) when is_binary(text),
    do: %{dialog | state: {:error, text}}

  @doc "The characters to type before an accept: the end of the hash."
  @spec confirm_text(String.t()) :: String.t()
  def confirm_text(fingerprint), do: fingerprint |> hash() |> String.slice(-10, 10)

  defp same_key?(nil, _offered), do: false
  defp same_key?(pinned, offered), do: hash(pinned) == hash(offered)

  defp hash(fingerprint), do: fingerprint |> String.split(" ") |> List.last()

  attr :dialog, :map, required: true
  attr :host, :map, required: true
  attr :busy, :boolean, default: false

  def host_key_modal(assigns) do
    ~H"""
    <.modal id="host-key-modal" on_cancel={JS.push("host-key-close")}>
      <:title>Host key of {@host.name}</:title>
      <div class="space-y-3 text-sm">
        <p>
          <span class="opacity-70">Pinned:</span>
          <code class="break-all font-mono text-xs">{@dialog.pinned || "nothing (not pinned)"}</code>
        </p>

        <%= case @dialog.state do %>
          <% state when state in [:unpinned, :preseeded] -> %>
            <p>
              {if state == :unpinned,
                do: "The host key is not pinned: ssm refuses to connect until it is.",
                else: "The fingerprint is set, the key itself not yet: the next pin checks it."}
            </p>
            <div class="modal-action">
              <button type="button" class="btn btn-ghost" phx-click="host-key-close">Cancel</button>
              <button
                id="host-key-pin"
                type="button"
                class="btn btn-primary"
                phx-click="host-key-pin"
                disabled={@busy}
              >
                Pin host key
              </button>
            </div>
          <% :loading -> %>
            <p class="flex items-center gap-2 opacity-70">
              <span class="loading loading-spinner loading-sm"></span> Asking the host for its key…
            </p>
          <% :match -> %>
            <p class="text-success">The host presents the pinned key. Nothing to do.</p>
            <div class="modal-action">
              <button type="button" class="btn" phx-click="host-key-close">Close</button>
            </div>
          <% {:changed, offered} -> %>
            <p>
              <span class="opacity-70">Offered now:</span>
              <code class="break-all font-mono text-xs">{offered.fingerprint}</code>
            </p>
            <div role="alert" class="alert alert-warning">
              <span>
                A changed host key is what a man-in-the-middle looks like. Accept it only after
                checking it on the machine's console, not over this network:
                <code class="font-mono text-xs">ssh-keygen -lf /etc/ssh/ssh_host_*_key.pub</code>
              </span>
            </div>
            <div class="modal-action">
              <button type="button" class="btn btn-ghost" phx-click="host-key-close">Cancel</button>
              <button
                id="host-key-accept"
                type="button"
                class="btn btn-error"
                phx-click="host-key-accept"
                disabled={@busy}
                data-confirm={"Accept #{offered.fingerprint} as the host key of #{@host.name}? " <>
                  "Type the end of the fingerprint to confirm."}
                data-confirm-type={confirm_text(offered.fingerprint)}
                data-confirm-label="Accept new host key"
              >
                Accept new host key
              </button>
            </div>
          <% {:error, text} -> %>
            <p id="host-key-error" class="text-error">{text}</p>
            <div class="modal-action">
              <button type="button" class="btn" phx-click="host-key-close">Close</button>
            </div>
        <% end %>
      </div>
    </.modal>
    """
  end
end
