defmodule SsmWeb.PostureCheckAll do
  @moduledoc """
  "Check login security" for many hosts at once (Hosts → Tools):
  reads the login security (`Ssm.Posture.check_host/2`, read only) of the
  given enabled hosts, `SSM_SYNC_CONCURRENCY` at a time, with progress in
  the button and a read/failed count at the end. The LiveView passes hosts
  re-read through the user's scope and wires three callbacks:

    * `handle_event("posture_check_all", …)` → `start/2`
    * `handle_info(:posture_result, …)` → `progress/1`
    * `handle_async(:posture_check_all, result, …)` → `finish/2`

  Viewers never get here: `posture_check_all` is not in the allow-list of
  `SsmWeb.ReadOnly`, which also hides the button.
  """

  use SsmWeb, :html

  import Phoenix.LiveView, only: [put_flash: 3, start_async: 3]

  alias SsmWeb.ErrorText

  @doc "The idle state; call it in `mount/3`."
  def init(socket),
    do: assign(socket, posture_all_running: false, posture_all_done: 0, posture_all_total: 0)

  @doc "Start reading the enabled ones of `hosts`; a second start while one runs is ignored."
  def start(%{assigns: %{posture_all_running: true}} = socket, _hosts), do: socket

  def start(socket, hosts) do
    case hosts |> Enum.reject(& &1.disabled) |> Enum.map(& &1.id) do
      [] ->
        put_flash(socket, :error, "No enabled host to check.")

      ids ->
        parent = self()

        socket
        |> assign(posture_all_running: true, posture_all_done: 0, posture_all_total: length(ids))
        |> start_async(:posture_check_all, fn -> run(ids, parent) end)
    end
  end

  # a read that reached the host stores a report, a failed one only its
  # error; the counts come back with the result, progress as messages
  defp run(ids, parent) do
    ids
    |> Task.async_stream(
      fn id ->
        result = Ssm.Posture.check_host(id)
        send(parent, :posture_result)
        match?({:ok, %{error: nil}}, result)
      end,
      max_concurrency: concurrency(),
      ordered: false,
      timeout: :infinity
    )
    |> Enum.reduce({0, 0}, fn {:ok, ok?}, {total, failed} ->
      {total + 1, if(ok?, do: failed, else: failed + 1)}
    end)
  end

  defp concurrency,
    do: Application.get_env(:ssm, :sync_check, []) |> Keyword.get(:concurrency, 8)

  @doc "One host done."
  def progress(socket), do: update(socket, :posture_all_done, &(&1 + 1))

  @doc "The run ended: idle again, with a flash. The caller reloads what it shows."
  def finish(socket, {:ok, {total, failed}}) do
    socket
    |> assign(:posture_all_running, false)
    |> put_flash(
      if(failed == total, do: :error, else: :info),
      "Read login security of #{total} hosts: #{total - failed} read, #{failed} failed."
    )
  end

  def finish(socket, {:exit, reason}) do
    socket
    |> assign(:posture_all_running, false)
    |> put_flash(:error, ErrorText.crashed("Checking login security", reason))
  end

  attr :id, :string, default: "posture-check-all"
  attr :scope, :string, values: ["all", "listed"], default: "listed"
  attr :count, :integer, required: true, doc: "enabled hosts the run would read"
  attr :checking, :boolean, required: true
  attr :done, :integer, required: true
  attr :total, :integer, required: true
  attr :disabled, :boolean, default: false

  @doc "The button; event `posture_check_all`, asks first."
  def check_button(assigns) do
    ~H"""
    <.button
      id={@id}
      phx-value-scope={@scope}
      phx-click="posture_check_all"
      disabled={@disabled or @checking or @count == 0}
      data-confirm={"Read the login security of #{@count} hosts? ssm only reads each host (sshd -T, sudo -l, id) — nothing is written."}
      title="Read password login, su and sudo for these enabled hosts"
    >
      <.icon
        name={if @checking, do: "hero-arrow-path", else: "hero-shield-check"}
        class={["size-4", @checking && "motion-safe:animate-spin"]}
      />
      <%= if @checking do %>
        Checking {@done}/{@total}
      <% else %>
        Check login security ({@count})
      <% end %>
    </.button>
    """
  end
end
