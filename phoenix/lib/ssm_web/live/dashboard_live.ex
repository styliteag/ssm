defmodule SsmWeb.DashboardLive do
  @moduledoc """
  Landing page after sign-in: what needs attention (`SsmWeb.Attention`),
  entity counts and the most recent activity.
  """

  use SsmWeb, :live_view

  alias Ssm.{Activity, Authorizations, Hosts, HostStatus, Scope, Users}
  alias Ssm.Diffs.{HostChecks, Revocations, StatusCache}
  alias SsmWeb.Attention
  alias SsmWeb.Layouts

  @impl true
  def mount(_params, _session, socket) do
    user = socket.assigns.current_user
    scope = Scope.of(user)

    {:ok,
     socket
     |> assign(page_title: "Dashboard")
     |> assign(stats(scope))
     |> assign(host_summary(scope))
     |> assign(:can_add_host, Scope.global?(scope) and user.role != "viewer")
     |> assign(:posture, posture_counts(scope))
     |> assign(:version, to_string(Application.spec(:ssm, :vsn)))
     |> assign(:schema_version, schema_version())
     |> assign(:system, false)}
  end

  # ?system=1 shows machine actors (Mission Control's service token) too
  @impl true
  def handle_params(params, _uri, socket) do
    user = socket.assigns.current_user
    system = params["system"] == "1"

    entries =
      Activity.list(Scope.of(user),
        actor: user.actor,
        limit: 10,
        exclude_system: not system
      )

    {:noreply, assign(socket, system: system, recent_activity: entries)}
  end

  # What a stat card flags: the attention items that belong to hosts
  defp host_actions(attention) do
    for %{id: id} = item <- attention, id in ["pending", "unreachable"] do
      case id do
        "pending" -> %{text: "#{item.count} pending sync", path: ~p"/hosts?filter=pending"}
        "unreachable" -> %{text: "#{item.count} unreachable", path: ~p"/hosts?filter=down"}
      end
    end
  end

  # Latest applied Ecto migration — the dashboard version pill's "db" part
  # (React showed the alembic revision there).
  defp schema_version do
    case Ecto.Migrator.migrated_versions(Ssm.Repo) do
      [] -> "none"
      versions -> versions |> Enum.max() |> to_string()
    end
  end

  defp host_summary(scope) do
    hosts = Hosts.list_hosts(scope)
    cached = StatusCache.all()
    stored = HostChecks.stored(scope)
    statuses = Map.new(hosts, &{&1.id, HostStatus.derive(&1, cached[&1.id], stored[&1.id])})

    %{
      attention: Attention.items(hosts, statuses, Revocations.pending(scope)),
      host_count: length(hosts),
      disabled_host_count: Enum.count(hosts, & &1.disabled),
      unchecked: Enum.count(statuses, fn {_, state} -> state == :unchecked end)
    }
  end

  # Login security (Ssm.Posture): hosts with each finding, of those checked
  defp posture_counts(scope) do
    rated = Map.values(Ssm.Posture.rated_all(scope))

    %{
      checked: length(rated),
      password_login: Enum.count(rated, &(:password_login in &1.flags)),
      sudo_all: Enum.count(rated, &(:sudo_all in &1.flags)),
      su_root: Enum.count(rated, &(:su_root in &1.flags))
    }
  end

  # Host and authorization counts follow the user's scope (ADR-0012); the
  # SSH user catalog (users, keys) is readable in full.
  defp stats(scope) do
    %{
      user_count: Users.count_users(),
      key_count: Users.count_keys(),
      authorization_count: Authorizations.count_authorizations(scope)
    }
  end

  @impl true
  def render(assigns) do
    ~H"""
    <Layouts.app
      flash={@flash}
      current_user={@current_user}
      pending_sync={@pending_sync}
      active={:dashboard}
    >
      <.header>
        Dashboard
        <:subtitle>SSH access and host health</:subtitle>
        <:actions :if={@host_count > 0}>
          <.button navigate={~p"/hosts"} variant="primary">View hosts
          <.icon name="hero-arrow-right" class="size-4" /></.button>
        </:actions>
      </.header>

      <div class="metrics">
        <.stat_card
          id="stat-hosts"
          navigate={~p"/hosts"}
          icon="hero-server"
          title="Hosts"
          value={@host_count}
          detail={if @disabled_host_count > 0, do: "#{@disabled_host_count} disabled"}
          actions={host_actions(@attention)}
        />
        <.stat_card
          id="stat-users"
          navigate={~p"/users"}
          icon="hero-users"
          title="SSH users"
          value={@user_count}
        />
        <.stat_card
          id="stat-keys"
          navigate={~p"/keys"}
          icon="hero-key"
          title="SSH keys"
          value={@key_count}
        />
        <.stat_card
          id="stat-authorizations"
          navigate={~p"/access"}
          icon="hero-shield-check"
          title="Access entries"
          value={@authorization_count}
        />
      </div>

      <div class="grid gap-5 md:grid-cols-[minmax(0,1.55fr)_minmax(0,1fr)]">
        <section id="attention" class="dashboard-section">
          <%= if @host_count == 0 do %>
            <h2>{if @can_add_host, do: "Set up SSH access", else: "No hosts in scope"}</h2>
            <%= if @can_add_host do %>
              <ol id="setup-steps">
                <li :for={
                  {step, title, hint, path} <- [
                    {1, "Add a host", "Enter its address and verify its SSH key.", ~p"/hosts"},
                    {2, "Choose an SSH user", "Add a person or service and their public key.",
                     ~p"/users"},
                    {3, "Assign access", "Choose the host and the login the user can use.",
                     ~p"/access"}
                  ]
                }>
                  <.link navigate={path} class="dashboard-row">
                    <span class="step-number">{step}</span>
                    <span><strong>{title}</strong><small>{hint}</small></span>
                    <.icon name="hero-chevron-right" class="ml-auto size-4 shrink-0" />
                  </.link>
                </li>
              </ol>
            <% else %>
              <p>Ask an administrator to assign a host to your account.</p>
            <% end %>
          <% else %>
            <h2>Host status</h2>
            <p :if={@disabled_host_count == @host_count}>
              All hosts are disabled.
              <.link class="link" navigate={~p"/hosts?filter=disabled"}>View disabled hosts</.link>
            </p>
            <p
              :if={@attention == [] && @unchecked == 0 && @host_count > @disabled_host_count}
              id="attention-none"
            >
              <.icon name="hero-check-circle" class="size-5 text-success" />
              All enabled hosts were in sync at their last check.
            </p>
            <ul>
              <li :for={item <- @attention} id={"attention-#{item.id}"}>
                <.link navigate={item.path} class="dashboard-row">
                  <.icon
                    name="hero-exclamation-triangle"
                    class={[
                      "size-5 shrink-0",
                      if(item.tone == :error, do: "text-error", else: "text-warning")
                    ]}
                  />
                  <span><strong>{item.title}</strong><small>{item.hint}</small></span>
                  <span class="ml-auto whitespace-nowrap">{item.count} {if item.count == 1,
                    do: "host",
                    else: "hosts"}</span>
                  <.icon name="hero-chevron-right" class="size-4 shrink-0" />
                </.link>
              </li>
              <li :if={@unchecked > 0} id="attention-unchecked">
                <.link navigate={~p"/hosts?result=unchecked"} class="dashboard-row">
                  <.icon name="hero-clock" class="size-5 shrink-0" />
                  <span><strong>Keys not checked</strong><small>Review the hosts awaiting their first comparison.</small></span>
                  <span class="ml-auto whitespace-nowrap">{@unchecked} {if @unchecked == 1,
                    do: "host",
                    else: "hosts"}</span>
                  <.icon name="hero-chevron-right" class="size-4 shrink-0" />
                </.link>
              </li>
            </ul>
          <% end %>
        </section>
        <section id="login-security" class="dashboard-section">
          <h2><.icon name="hero-lock-closed" class="size-5 text-primary" /> Login security</h2>
          <p :if={@posture.checked == 0} id="login-security-none">
            <%= cond do %>
              <% @host_count == 0 -> %>
                After the first security check, you’ll see which hosts allow password login, unrestricted sudo or switching to root.
              <% @current_user.role == "viewer" -> %>
                No results yet. An operator can run a login security check.
              <% true -> %>
                No results yet. In <.link navigate={~p"/hosts"} class="link">Hosts</.link>, open Tools and choose Check login security.
            <% end %>
          </p>
          <div :if={@posture.checked > 0} class="grid">
            <.link
              :for={
                {key, label} <- [
                  {:password_login, "SSH password login"},
                  {:sudo_all, "sudo ALL"},
                  {:su_root, "su → root"}
                ]
              }
              id={"login-security-#{key}"}
              navigate={~p"/hosts?filter=#{key}"}
              class={[
                "dashboard-row",
                @posture[key] == 0 && "opacity-70"
              ]}
            >
              <span class={[
                "text-2xl font-semibold tabular-nums",
                @posture[key] > 0 && "text-warning"
              ]}>
                {@posture[key]}
              </span>
              <span class="text-sm">{label}</span>
            </.link>
            <span class="self-center text-xs opacity-60">
              Across {@posture.checked} checked {if @posture.checked == 1, do: "host", else: "hosts"}
            </span>
          </div>
        </section>
      </div>

      <section class="dashboard-section">
        <div class="flex flex-wrap items-center justify-between gap-2">
          <h2>
            <.link navigate={~p"/activities"} class="link link-hover">Recent activity
            <.icon name="hero-arrow-up-right" class="size-4" /></.link>
          </h2>
          <.link
            id="toggle-system-activity"
            patch={if @system, do: ~p"/dashboard", else: ~p"/dashboard?system=1"}
            class="link link-hover text-xs opacity-70"
          >
            {if @system, do: "Hide system activity", else: "Show system activity"}
          </.link>
        </div>

        <p :if={@recent_activity == []} class="text-sm opacity-60">
          Host, user and access changes will appear here.
        </p>

        <ul id="recent-activity" class="space-y-1">
          <li
            :for={entry <- @recent_activity}
            class="activity-row"
          >
            <.activity_badge type={entry.activity_type} />
            <span class="font-medium" title={entry.action}>
              {SsmWeb.ActivityText.action(entry.action)}
            </span>
            <span class="opacity-75">{entry.target}</span>
            <span class="ml-auto flex-none text-xs opacity-60">
              <.local_time at={entry.timestamp} zone={@time_zone} /> · {entry.actor_username}
            </span>
          </li>
        </ul>
      </section>
      <p id="version-pill" class="text-right font-mono text-xs opacity-60">
        v{@version} · schema {@schema_version}
      </p>
    </Layouts.app>
    """
  end

  attr :id, :string, required: true
  attr :navigate, :string, required: true
  attr :icon, :string, required: true
  attr :title, :string, required: true
  attr :value, :integer, required: true
  attr :detail, :string, default: nil
  attr :actions, :list, default: []

  # The card is a div: its main link and the action links must not nest.
  defp stat_card(assigns) do
    ~H"""
    <div id={@id} class="metric">
      <.link navigate={@navigate}>
        <span class="flex items-center gap-2 text-sm"><.icon
          name={@icon}
          class="size-5 shrink-0 text-primary"
        /> {@title}</span>
        <span class="stat-value block text-3xl font-semibold">{@value}</span>
      </.link>
      <div :if={@detail} class="stat-desc">{@detail}</div>
      <div :if={@actions != []} class="stat-desc flex flex-wrap gap-x-3">
        <.link
          :for={action <- @actions}
          navigate={action.path}
          class="link font-medium text-base-content underline decoration-warning decoration-2 underline-offset-2"
        >
          {action.text}
        </.link>
      </div>
    </div>
    """
  end

  attr :type, :string, required: true

  defp activity_badge(assigns) do
    ~H"""
    <span class={[
      "badge badge-sm flex-none",
      SsmWeb.ActivityText.type_class(@type)
    ]}>
      {@type}
    </span>
    """
  end
end
