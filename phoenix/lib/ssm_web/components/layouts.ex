defmodule SsmWeb.Layouts do
  @moduledoc """
  This module holds layouts and related functionality
  used by your application.
  """
  use SsmWeb, :html

  # Embed all files in layouts/* within this module.
  # The default root.html.heex file contains the HTML
  # skeleton of your application, namely HTML headers
  # and other static content.
  embed_templates "layouts/*"

  @doc """
  Renders your app layout.

  This function is typically invoked from every template,
  and it often contains your application menu, sidebar,
  or similar.

  ## Examples

      <Layouts.app flash={@flash}>
        <h1>Content</h1>
      </Layouts.app>

  """
  attr :flash, :map, required: true, doc: "the map of flash messages"

  attr :current_user, :map,
    default: nil,
    doc: "the logged-in web user (%{username: ...}) or nil"

  attr :active, :atom,
    default: nil,
    doc: "which sidebar entry to highlight (:dashboard, :hosts, ...)"

  attr :pending_sync, :integer,
    default: 0,
    doc: "hosts in scope waiting for a sync after access was taken away (SsmWeb.PendingSync)"

  slot :inner_block, required: true

  def app(assigns) do
    assigns =
      assigns
      |> assign(:read_only, read_only?(assigns.current_user))
      |> assign(:identity, identity(assigns.current_user))

    ~H"""
    <%!-- HEEx does not interpolate inside <style>; the CSS comes from module constants --%>
    {read_only_style(@read_only)}
    <div
      class={["app-shell flex min-h-screen", !@current_user && "signed-out"]}
      data-read-only={@read_only}
    >
      <aside
        :if={@current_user}
        id="desktop-sidebar"
        class="app-sidebar sticky top-0 hidden h-dvh w-56 flex-none flex-col overflow-y-auto lg:flex"
      >
        <.link navigate={~p"/dashboard"} class="brand" aria-label="SSM dashboard">
          <span class="brand-symbol"><.icon name="hero-command-line" class="size-6" /></span><span class="nav-label">SSM</span>
        </.link>
        <nav aria-label="Main" class="flex-1 px-3">
          <.navigation id="sidebar-nav" user={@current_user} active={@active} />
        </nav>
        <span class="nav-label px-6 py-5 font-mono text-xs opacity-70">SSM v{Application.spec(
          :ssm,
          :vsn
        )}</span>
      </aside>

      <div class="flex min-w-0 flex-1 flex-col">
        <header class="app-bar flex items-center justify-between gap-2 px-3 sm:px-6 lg:px-8">
          <div class="flex shrink-0 items-center gap-2">
            <details
              :if={@current_user}
              id="mobile-nav-menu"
              data-popover
              class="relative lg:hidden"
              phx-mounted={JS.ignore_attributes(["open"])}
            >
              <summary class="btn btn-ghost btn-sm list-none" aria-label="Navigation">
                <.icon name="hero-bars-3" class="size-5" />
              </summary>
              <nav class="mobile-panel" aria-label="Main">
                <.navigation id="mobile-nav" user={@current_user} active={@active} />
              </nav>
            </details>
            <div :if={@current_user} class="hidden items-center gap-3 text-sm font-medium lg:flex">
              <button
                type="button"
                class="btn btn-ghost btn-sm btn-square"
                id="toggle-sidebar"
                aria-label="Toggle sidebar"
                title="Toggle sidebar"
                aria-controls="desktop-sidebar"
                aria-expanded="true"
                phx-hook="Sidebar"
                phx-mounted={JS.ignore_attributes(["aria-expanded"])}
              >
                <.icon name="hero-bars-3-bottom-left" class="size-5" />
              </button>
              <span class="text-base-content/70">Secure SSH Manager</span>
            </div>
          </div>
          <div class="min-w-0">
            <ul class="flex items-center gap-1 sm:gap-3">
              <li :if={@current_user && @pending_sync > 0}>
                <.link
                  id="pending-sync"
                  navigate={~p"/hosts?filter=pending"}
                  class="btn btn-warning btn-soft btn-sm"
                  title="Access was taken away on these hosts; the keys stay there until the next sync"
                >
                  <.icon name="hero-clock" class="size-4" />
                  {@pending_sync}
                  <span class="hidden sm:inline">
                    {if @pending_sync == 1, do: "host", else: "hosts"} pending sync
                  </span>
                </.link>
              </li>
              <li><.theme_switcher /></li>
              <li :if={@current_user} id="current-user" class="min-w-0 text-sm">
                <span class="sr-only">Signed in as</span>
                <span
                  class="block truncate sm:inline-block sm:max-w-56 sm:align-bottom"
                  title={@identity.who}
                >
                  {@identity.who}
                </span>
                <span class="hidden sm:inline" aria-hidden="true">·</span>
                <span
                  id="current-role"
                  class="block text-xs capitalize opacity-75 sm:inline sm:text-sm"
                >{@current_user.role}</span>
                <span
                  :if={@identity.scope}
                  class="hidden opacity-75 xl:inline [overflow-wrap:anywhere]"
                >
                  · {@identity.scope}
                </span>
              </li>
              <li :if={@current_user}>
                <.link href={~p"/sign-out"} method="delete" class="btn btn-ghost btn-sm">
                  <.icon name="hero-arrow-right-on-rectangle" class="size-5" />
                  <span class="max-sm:sr-only">Sign out</span>
                </.link>
              </li>
            </ul>
          </div>
        </header>

        <main class="min-w-0 flex-1 px-4 py-6 sm:px-6 lg:px-8 lg:py-8">
          <div class="page-content mx-auto max-w-7xl space-y-5">
            {render_slot(@inner_block)}
          </div>
        </main>
      </div>
    </div>

    <.flash_group flash={@flash} inline_error={!@current_user} />
    """
  end

  def server_illustration(assigns) do
    ~H"""
    <svg class="server-art" viewBox="0 0 360 224" fill="none" aria-hidden="true">
      <defs>
        <pattern id="grid" width="32" height="18" patternUnits="userSpaceOnUse">
          <path d="M0 0L32 18M32 0L0 18" stroke="currentColor" stroke-opacity=".14" stroke-width=".7" />
        </pattern>
      </defs>
      <rect width="360" height="224" fill="url(#grid)" />
      <g stroke="currentColor" stroke-linejoin="round">
        <path d="M7 68L46 90V118L114 156M330 45L292 66V106L242 135M247 151L292 176H322L358 197M135 170L87 197H56L12 222" />
        <circle
          :for={{x, y} <- [{46, 90}, {292, 66}, {322, 176}, {87, 197}]}
          cx={x}
          cy={y}
          r="4"
          fill="var(--color-base-200)"
        />
        <g :for={y <- [96, 60, 24]} transform={"translate(180 #{y})"}>
          <path d="M-78 44V67L0 111L78 67V44" fill="var(--color-base-100)" />
          <path d="M0 88V111L78 67V44" fill="currentColor" fill-opacity=".12" />
          <path d="M0 0L78 44L0 88L-78 44Z" fill="var(--color-base-200)" />
          <path d="M-68 61L-33 81M13 90L68 59" stroke-width="3" stroke-linecap="round" opacity=".55" />
          <circle cx="-19" cy="89" r="2" fill="currentColor" />
          <circle cx="-11" cy="93" r="2" fill="currentColor" />
        </g>
        <path d="M180 24L258 68L180 112L102 68Z" fill="currentColor" fill-opacity=".16" />
        <g transform="translate(180 68) scale(1 .56) rotate(-45)" stroke-width="5">
          <circle cx="-15" r="13" />
          <path d="M-2 0H29V10M17 0V10" />
        </g>
      </g>
    </svg>
    """
  end

  attr :id, :string, required: true
  attr :user, :map, required: true
  attr :active, :atom, required: true

  defp navigation(assigns) do
    ~H"""
    <ul class="app-nav" id={@id}>
      <li :for={{label, path, icon, key} <- nav_items(@user)}>
        <span :if={key == :users} class="nav-group">Identity &amp; access</span>
        <span :if={key == :cert_authorities} class="nav-group">Administration</span>
        <.link
          navigate={path}
          aria-label={label}
          title={label}
          aria-current={@active == key && "page"}
        >
          <.icon name={icon} class="size-[1.125rem]" />
          <span class="nav-label">{label}</span>
        </.link>
      </li>
    </ul>
    """
  end

  # Header text of the signed-in user: e-mail (OIDC) or login name, the role, and
  # for a scoped user the customers and groups it may see (ADR-0014 §3).
  defp identity(nil), do: nil

  defp identity(user) do
    %{who: user[:email] || user.username, scope: scope_text(Ssm.Scope.of(user))}
  end

  defp scope_text(%Ssm.Scope{customers: :all, groups: :all}), do: nil

  defp scope_text(%Ssm.Scope{customers: customers, groups: groups}) do
    [{"customers", customers}, {"groups", groups}]
    |> Enum.reject(fn {_label, slugs} -> slugs == :all end)
    |> Enum.map_join(", ", fn
      {label, []} -> "no #{label}"
      {label, slugs} -> "#{label} #{Enum.join(slugs, ", ")}"
    end)
  end

  # viewers (OIDC role `viewer`) see no write controls (SsmWeb.ReadOnly)
  defp read_only?(%{role: "viewer"}), do: true
  defp read_only?(_user), do: false

  defp read_only_style(true),
    do: Phoenix.HTML.raw("<style>" <> SsmWeb.ReadOnly.hide_css() <> "</style>")

  defp read_only_style(false), do: nil

  defp nav_items(user) do
    items = [
      {"Dashboard", ~p"/dashboard", "hero-squares-2x2", :dashboard},
      {"Hosts", ~p"/hosts", "hero-server", :hosts},
      {"Activity", ~p"/activities", "hero-clock", :activities},
      {"SSH users", ~p"/users", "hero-users", :users},
      {"SSH keys", ~p"/keys", "hero-key", :keys},
      {"Access", ~p"/access", "hero-shield-check", :access},
      {"Grants", ~p"/grants", "hero-user-group", :grants}
    ]

    if match?(%{role: "admin"}, user),
      do:
        items ++
          [
            {"Certificates", ~p"/cert-authorities", "hero-identification", :cert_authorities},
            {"API tokens", ~p"/settings/api-tokens", "hero-link", :api_tokens}
          ],
      else: items
  end

  @doc """
  Shows the flash group with standard titles and content.

  ## Examples

      <.flash_group flash={@flash} />
  """
  attr :flash, :map, required: true, doc: "the map of flash messages"
  attr :id, :string, default: "flash-group", doc: "the optional id of flash container"

  attr :inline_error, :boolean, default: false

  def flash_group(assigns) do
    ~H"""
    <div id={@id} aria-live="polite">
      <.flash kind={:info} flash={@flash} />
      <.flash kind={:warning} flash={@flash} />
      <.flash :if={!@inline_error} kind={:error} flash={@flash} />

      <.flash
        id="client-error"
        kind={:error}
        title={gettext("We can't find the internet")}
        phx-disconnected={
          show(".phx-client-error #client-error")
          |> JS.remove_attribute("hidden", to: ".phx-client-error #client-error")
        }
        phx-connected={hide("#client-error") |> JS.set_attribute({"hidden", ""})}
        hidden
      >
        {gettext("Attempting to reconnect")}
        <.icon name="hero-arrow-path" class="ml-1 size-3 motion-safe:animate-spin" />
      </.flash>

      <.flash
        id="server-error"
        kind={:error}
        title={gettext("Something went wrong!")}
        phx-disconnected={
          show(".phx-server-error #server-error")
          |> JS.remove_attribute("hidden", to: ".phx-server-error #server-error")
        }
        phx-connected={hide("#server-error") |> JS.set_attribute({"hidden", ""})}
        hidden
      >
        {gettext("Attempting to reconnect")}
        <.icon name="hero-arrow-path" class="ml-1 size-3 motion-safe:animate-spin" />
      </.flash>
    </div>
    """
  end

  @doc """
  Design × mode theme switcher (SsmWeb.Design). Plain POST forms — no JS
  needed to switch; app.js only marks the active buttons client-side from
  the html element's data-theme (LiveViews don't carry the design assigns,
  and the DOM attribute is the single truth anyway).
  """
  def theme_switcher(assigns) do
    ~H"""
    <details
      id="theme-switcher"
      data-popover
      class="relative"
      phx-mounted={JS.ignore_attributes(["open"])}
    >
      <summary class="btn btn-ghost btn-sm list-none" title="Theme" aria-label="Theme">
        <.icon name="hero-swatch" class="size-4" />
        <span class="hidden sm:inline">Theme</span>
      </summary>
      <div class="fixed inset-x-3 top-14 z-30 mx-auto sm:absolute sm:inset-auto sm:right-0 sm:mt-2 sm:w-60 rounded-box border border-base-300 bg-base-100 p-3 shadow-lg">
        <div class="mb-1 text-xs font-semibold uppercase tracking-wide opacity-60">Design</div>
        <div class="grid grid-cols-2 gap-1">
          <form :for={design <- SsmWeb.Design.all()} method="post" action={~p"/design"}>
            <input type="hidden" name="_csrf_token" value={Phoenix.Controller.get_csrf_token()} />
            <input type="hidden" name="design" value={design.id} />
            <button data-theme-design={design.id} class="btn btn-ghost btn-sm w-full justify-start">
              {design.name}
            </button>
          </form>
        </div>
        <div class="mt-3 mb-1 text-xs font-semibold uppercase tracking-wide opacity-60">Mode</div>
        <div class="grid grid-cols-3 gap-1">
          <form
            :for={{label, value} <- [{"Auto", ""}, {"Light", "light"}, {"Dark", "dark"}]}
            method="post"
            action={~p"/design/mode"}
          >
            <input type="hidden" name="_csrf_token" value={Phoenix.Controller.get_csrf_token()} />
            <input type="hidden" name="mode" value={value} />
            <button data-theme-mode={value} class="btn btn-ghost btn-sm w-full">
              {label}
            </button>
          </form>
        </div>
      </div>
    </details>
    """
  end
end
