defmodule SsmWeb.LoginLive do
  @moduledoc """
  Sign-in form. Submits as a plain POST to `SsmWeb.SessionController` because
  session cookies can only be written from a request/response cycle.
  """

  use SsmWeb, :live_view

  alias SsmWeb.Layouts

  @impl true
  def mount(_params, _session, socket) do
    oidc = Ssm.OIDC.Config.get()

    {:ok,
     assign(socket,
       form: to_form(%{"username" => ""}, as: :login),
       page_title: "Sign in",
       oidc_label: oidc && oidc.login_label,
       local_form?: Ssm.OIDC.Config.local_login() != :off
     )}
  end

  @impl true
  def render(assigns) do
    ~H"""
    <Layouts.app flash={@flash}>
      <section class="sign-in">
        <div class="sign-in-brand">
          <div class="brand">
            <span class="brand-symbol"><.icon name="hero-command-line" class="size-6" /></span> SSM
          </div>
          <.server_illustration />
          <div>
            <h1 class="text-2xl font-semibold tracking-tight sm:text-3xl">Secure SSH Manager</h1>
            <p class="mt-2 text-sm leading-relaxed opacity-75">
              Manage public keys, review access and sync changes across your hosts.
            </p>
          </div>
        </div>

        <div class="sign-in-panel">
          <h2 class="mb-6 text-2xl font-semibold tracking-tight">Sign in</h2>
          <div
            :if={message = Phoenix.Flash.get(@flash, :error)}
            id="flash-error"
            role="alert"
            class="mb-5 flex items-start gap-2 rounded-field bg-error/10 p-3 text-sm text-error"
          >
            <.icon name="hero-exclamation-circle" class="size-5 shrink-0" />
            <span>{message}</span>
          </div>
          <a
            :if={@oidc_label}
            id="oidc-login"
            href={~p"/auth/oidc/login"}
            class="btn btn-primary w-full"
          >
            {@oidc_label}
          </a>
          <div :if={@oidc_label && @local_form?} class="divider my-5 text-xs">
            or use a local account
          </div>
          <.form :if={@local_form?} id="sign-in-form" for={@form} action={~p"/session"} method="post">
            <.input
              field={@form[:username]}
              name="username"
              type="text"
              label="Username"
              autocomplete="username"
              required
              autofocus
            />
            <.input
              field={@form[:password]}
              name="password"
              type="password"
              label="Password"
              autocomplete="current-password"
              required
            />
            <button class="btn btn-primary mt-3 w-full" type="submit">
              Sign in <.icon name="hero-arrow-right" class="size-4" />
            </button>
          </.form>
        </div>
      </section>
    </Layouts.app>
    """
  end

  defp server_illustration(assigns) do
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
end
