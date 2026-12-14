defmodule SsmWeb.LoginPosture do
  @moduledoc """
  The host page's "Login security" section (`Ssm.Posture`): per account
  whether it can log in over SSH with a password from a remote address,
  become root with su, or run commands as root with sudo/doas. Accounts
  with a finding show first; the rest open with "Show". Every cell names
  its reason. ssm changes nothing on the host: the section says what to fix
  there. The "Check login security" button (`posture-check`) reads the host
  again (operators and admins; viewers see the stored result).

  A finding can be acknowledged with a comment (`posture-ack-open|save|
  cancel`, `Ssm.Posture.ack/6`), all open findings of the host at once with
  one comment ("Acknowledge all", `posture-ack-all-open`,
  `Ssm.Posture.ack_all/4`), and withdrawn (`posture-unack`): it stays in
  the table, dimmed with who, when and why, and no longer counts for the
  host's headline, the hosts list or the dashboard, until the finding
  changes.
  """

  use SsmWeb, :html

  alias Ssm.Posture.Rating

  attr :posture, :any,
    required: true,
    doc: "%{row: %Ssm.Posture.HostPosture{} | nil, rated: Ssm.Posture.rated/1} or nil"

  attr :checking, :boolean, default: false
  attr :can_check, :boolean, default: false, doc: "may read the host and acknowledge findings"
  attr :ack, :map, default: nil, doc: "the acknowledge dialog: %{login, check, form} or nil"
  attr :time_zone, :string, required: true

  def section(assigns) do
    %{row: row, rated: rated} = assigns.posture || %{row: nil, rated: nil}

    {flagged, clean} =
      if rated,
        do: Enum.split_with(rated.accounts, &finding?/1),
        else: {[], []}

    acked = Enum.count(flagged, &acked_any?/1)
    open = Enum.count(Enum.flat_map(flagged, &cells/1), &Rating.open?/1)

    assigns =
      assign(assigns,
        row: row,
        rated: rated,
        flagged: flagged,
        clean: clean,
        acked: acked,
        open: open
      )

    ~H"""
    <section id="login-posture" class="card bg-base-200">
      <div class="card-body gap-3 p-4">
        <div class="flex flex-wrap items-center justify-between gap-2">
          <div>
            <h2 class="card-title text-base">
              <.icon name="hero-shield-check" class="size-5" /> Login security
              <span
                :if={@rated}
                id="login-posture-worst"
                class={["badge badge-sm", badge(@rated.worst)]}
              >
                {worst_text(@rated)}
              </span>
              <span :if={@acked > 0} id="login-posture-acked" class="badge badge-sm badge-ghost">
                {@acked} acknowledged
              </span>
            </h2>
            <p class="text-xs opacity-70">
              Password login over SSH, su to root and sudo, as the host allows them. ssm only reads
              this; change it on the host.
              <span :if={@row && @row.read_at}>
                Read <.local_time at={@row.read_at} zone={@time_zone} />.
              </span>
            </p>
          </div>
          <div :if={@can_check} class="ml-auto flex flex-wrap items-center gap-2">
            <button
              :if={@open > 0}
              id="login-posture-ack-all"
              type="button"
              class="btn btn-ghost btn-sm"
              phx-click="posture-ack-all-open"
              title="Acknowledge every open finding of this host with one comment"
            >
              <.icon name="hero-check" class="size-4" /> Acknowledge all ({@open})
            </button>
            <.button id="login-posture-check" phx-click="posture-check" disabled={@checking}>
              <.icon name="hero-arrow-path" class={["size-4", @checking && "animate-spin"]} />
              {if @checking, do: "Checking…", else: "Check login security"}
            </.button>
          </div>
        </div>

        <p :if={@row && @row.error} id="login-posture-error" class="text-sm text-error">
          Last check failed (<.local_time at={@row.error_at} zone={@time_zone} />): {@row.error}
          <span :if={@rated}>The table shows the result from before.</span>
        </p>

        <p
          :if={!@rated and !(@row && @row.error)}
          id="login-posture-none"
          class="text-sm opacity-70"
        >
          Not checked yet. The periodic check reads it with the keys, or check it now.
        </p>

        <div :if={@rated} class="space-y-2">
          <p id="login-posture-facts" class="text-xs opacity-80">{Enum.join(@rated.facts, " · ")}</p>

          <p :if={@flagged == []} id="login-posture-clean" class="text-sm text-success">
            <.icon name="hero-check-circle" class="size-4" />
            No account can log in with a password over SSH, su to root or use sudo.
          </p>

          <.accounts_table
            :if={@flagged != []}
            id="login-posture-accounts"
            accounts={@flagged}
            can_ack={@can_check}
            time_zone={@time_zone}
          />

          <details :if={@clean != []} id="login-posture-rest">
            <summary class="cursor-pointer text-xs opacity-70">
              {if @flagged == [], do: "Show", else: "Show the other"} {length(@clean)} {if length(
                                                                                             @clean
                                                                                           ) == 1,
                                                                                           do:
                                                                                             "account",
                                                                                           else:
                                                                                             "accounts"} without findings
            </summary>
            <.accounts_table
              id="login-posture-rest-table"
              accounts={@clean}
              can_ack={false}
              time_zone={@time_zone}
            />
          </details>
        </div>
      </div>

      <.modal :if={@ack} id="posture-ack-modal" on_cancel={JS.push("posture-ack-cancel")}>
        <:title>
          {if @ack.check == "all", do: "Acknowledge all findings", else: "Acknowledge finding"}
        </:title>
        <p :if={@ack.check != "all"} class="text-sm">
          <span class="font-mono">{@ack.login}</span> · {check_label(@ack.check)}
        </p>
        <p :if={@ack.check == "all"} class="text-sm">
          {@open} open {if @open == 1, do: "finding", else: "findings"} on this host get this
          comment. Findings acknowledged before keep theirs.
        </p>
        <p class="text-xs opacity-70">
          {if @ack.check == "all", do: "Each finding", else: "The finding"} stays visible, marked
          as acknowledged, and no longer counts for this host. If the host's answer changes, it
          counts again. Nothing changes on the host.
        </p>
        <.form for={@ack.form} id="posture-ack-form" phx-submit="posture-ack-save" class="space-y-3">
          <.input
            field={@ack.form[:comment]}
            type="textarea"
            label="Why is this accepted?"
            required
            maxlength="500"
          />
          <div class="flex justify-end gap-2">
            <button type="button" class="btn btn-ghost" phx-click="posture-ack-cancel">Cancel</button>
            <.button id="posture-ack-save" variant="primary">Acknowledge</.button>
          </div>
        </.form>
      </.modal>
    </section>
    """
  end

  attr :id, :string, required: true
  attr :accounts, :list, required: true
  attr :can_ack, :boolean, default: false
  attr :time_zone, :string, required: true

  defp accounts_table(assigns) do
    ~H"""
    <div class="overflow-x-auto">
      <table id={@id} class="table table-sm">
        <thead>
          <tr>
            <th>Account</th>
            <th>SSH password login</th>
            <th>su → root</th>
            <th>sudo / doas</th>
          </tr>
        </thead>
        <tbody>
          <tr :for={account <- @accounts} id={"posture-#{account.login}"}>
            <td class="font-mono text-sm">{account.login}</td>
            <td :for={check <- ~w(ssh su sudo)}>
              <.cell
                cell={cell_of(account, check)}
                id={"posture-#{account.login}-#{check}"}
                login={account.login}
                check={check}
                can_ack={@can_ack}
                time_zone={@time_zone}
              />
            </td>
          </tr>
        </tbody>
      </table>
    </div>
    """
  end

  attr :cell, :map, required: true
  attr :id, :string, required: true
  attr :login, :string, required: true
  attr :check, :string, required: true
  attr :can_ack, :boolean, default: false
  attr :time_zone, :string, required: true

  defp cell(assigns) do
    assigns =
      assign(assigns,
        open: Rating.open?(assigns.cell),
        acked: Rating.acknowledged?(assigns.cell)
      )

    ~H"""
    <div id={@id} data-level={@cell.level} data-acked={to_string(@acked)} title={@cell.reason}>
      <span class={[
        "badge badge-sm whitespace-nowrap",
        badge(@cell.level),
        @acked && "opacity-50"
      ]}>
        {@cell.text}
      </span>
      <p :if={@open} class="mt-0.5 max-w-xs text-xs opacity-70">{@cell.reason}</p>
      <p :if={@open && @cell.stale_ack} class="mt-0.5 max-w-xs text-xs text-warning">
        Was acknowledged as "{@cell.stale_ack.finding}"; the finding changed.
      </p>
      <p :if={@acked} id={"#{@id}-ack"} class="mt-0.5 max-w-xs text-xs opacity-70">
        <.icon name="hero-check" class="size-3" /> Acknowledged by {@cell.ack.created_by},
        <.local_time at={@cell.ack.inserted_at} zone={@time_zone} />: {@cell.ack.comment}
      </p>
      <button
        :if={@can_ack && @open}
        id={"#{@id}-ack-open"}
        type="button"
        class="link link-hover mt-0.5 block text-xs opacity-70"
        phx-click="posture-ack-open"
        phx-value-login={@login}
        phx-value-check={@check}
      >
        Acknowledge
      </button>
      <button
        :if={@can_ack && @acked}
        id={"#{@id}-unack"}
        type="button"
        class="link link-hover mt-0.5 block text-xs opacity-70"
        phx-click="posture-unack"
        phx-value-login={@login}
        phx-value-check={@check}
        data-confirm="Withdraw this acknowledgement? The finding counts again."
        data-confirm-label="Withdraw"
      >
        Withdraw
      </button>
    </div>
    """
  end

  defp cell_of(account, "ssh"), do: account.ssh
  defp cell_of(account, "su"), do: account.su
  defp cell_of(account, "sudo"), do: account.sudo

  defp check_label("ssh"), do: "SSH password login"
  defp check_label("su"), do: "su → root"
  defp check_label("sudo"), do: "sudo / doas"

  defp cells(account), do: [account.ssh, account.su, account.sudo]

  # the main table: accounts with an open or acknowledged finding
  defp finding?(account), do: Enum.any?(cells(account), &(&1.level in Rating.finding_levels()))
  defp acked_any?(account), do: Enum.any?(cells(account), &Rating.acknowledged?/1)

  @doc "The badge class of a level."
  def badge(:critical), do: "badge-error"
  def badge(:warning), do: "badge-warning"
  def badge(:info), do: "badge-info badge-soft"
  def badge(:unknown), do: "badge-ghost"
  def badge(:ok), do: "badge-success badge-soft"
  def badge(:na), do: "badge-ghost opacity-50"

  @doc "The host's headline: its worst open finding."
  @spec worst_text(map()) :: String.t()
  def worst_text(%{flags: flags, worst: worst}) do
    cond do
      :password_login in flags and worst == :critical -> login_text(:any)
      :sudo_all in flags -> "sudo ALL"
      :su_root in flags -> "su → root"
      :password_login in flags -> login_text(:ranges)
      worst == :unknown -> "partly unknown"
      worst == :info -> "limited sudo"
      true -> "OK"
    end
  end

  defp login_text(:any), do: "password login"
  defp login_text(:ranges), do: "password login (some networks)"
end
