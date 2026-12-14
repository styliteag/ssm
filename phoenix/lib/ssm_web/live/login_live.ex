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
          <Layouts.server_illustration />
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
end
