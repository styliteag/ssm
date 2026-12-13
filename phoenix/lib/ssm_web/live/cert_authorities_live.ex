defmodule SsmWeb.CertAuthoritiesLive do
  @moduledoc """
  Certificates: the SSH user certificate authorities (`Ssm.Certs`) and the
  catalog of principals their access rows may carry. Admin only, checked on
  mount and in every event. The page shows no host data, only how many
  access rows an authority or a principal has.

  An authority is added from a pasted public key (or a whole
  `cert-authority …` line); its SHA256 fingerprint is shown before it is
  saved, to compare with the CA's own. Access is granted on the Access page.
  """

  use SsmWeb, :live_view

  alias Ssm.Activity
  alias Ssm.Activity.{Actions, Entries}
  alias Ssm.{Certs, Users}
  alias Ssm.Certs.Principal
  alias SsmWeb.Layouts

  @not_admin "Only administrators can manage certificate authorities."

  @impl true
  def mount(_params, _session, socket) do
    if admin?(socket) do
      {:ok,
       socket
       |> assign(page_title: "Certificates", ca: blank_ca(), preview: nil)
       |> assign(:principal_form, principal_form())
       |> load()}
    else
      {:ok, socket |> put_flash(:error, @not_admin) |> redirect(to: ~p"/dashboard")}
    end
  end

  @impl true
  def handle_event(event, params, socket) do
    if admin?(socket),
      do: {:noreply, act(event, params, socket)},
      else: {:noreply, put_flash(socket, :error, @not_admin)}
  end

  defp act("ca-change", %{"ca" => params}, socket) do
    ca = Map.merge(blank_ca(), Map.take(params, ~w(name key_line comment)))
    assign(socket, ca: ca, preview: preview(ca["key_line"]))
  end

  defp act("ca-save", %{"ca" => params}, socket) do
    attrs = %{
      name: params["name"],
      key_line: params["key_line"] || "",
      comment: params["comment"]
    }

    case Certs.create_ca(attrs) do
      {:ok, user} ->
        Entries.user(:create, user, actor(socket), %{kind: "certificate authority"})

        socket
        |> assign(ca: blank_ca(), preview: nil)
        |> put_flash(:info, "Certificate authority #{user.username} added.")
        |> load()

      {:error, {:name, message}} ->
        put_flash(socket, :error, "Name #{message}.")

      {:error, {:key_line, message}} ->
        put_flash(socket, :error, "Public key: #{message}.")
    end
  end

  defp act("ca-toggle", %{"id" => id}, socket) do
    with_ca(socket, id, fn user ->
      {:ok, updated} = Users.update_user(user, %{enabled: not user.enabled})
      action = if updated.enabled, do: :enable, else: :disable
      Entries.user(action, updated, actor(socket), %{kind: "certificate authority"})

      put_flash(socket, :info, toggle_text(updated))
    end)
  end

  defp act("ca-delete", %{"id" => id}, socket) do
    with_ca(socket, id, fn user ->
      {:ok, _} = Users.delete_user(user)
      Entries.user(:delete, user, actor(socket), %{kind: "certificate authority"})

      put_flash(
        socket,
        :info,
        "Certificate authority #{user.username} deleted. Its lines leave the hosts at their next sync."
      )
    end)
  end

  defp act("principal-change", %{"principal" => params}, socket),
    do: assign(socket, :principal_form, principal_form(params, :validate))

  defp act("principal-save", %{"principal" => params}, socket) do
    case Certs.create_principal(params) do
      {:ok, principal} ->
        log_principal(socket, :create, principal)
        socket |> assign(:principal_form, principal_form()) |> load()

      {:error, changeset} ->
        assign(socket, :principal_form, to_form(changeset, as: :principal))
    end
  end

  defp act("principal-delete", %{"id" => id}, socket) do
    with %Principal{} = principal <- Certs.get_principal(parse_id(id)),
         {:ok, _} <- Certs.delete_principal(principal) do
      log_principal(socket, :delete, principal)
      load(socket)
    else
      {:error, :in_use} ->
        put_flash(socket, :error, "This principal is still used by an access entry.")

      _missing ->
        socket |> put_flash(:error, "Principal not found.") |> load()
    end
  end

  defp act(_event, _params, socket), do: socket

  defp with_ca(socket, id, fun) do
    case Users.get_user(parse_id(id)) do
      %Users.User{kind: "ca"} = user -> user |> fun.() |> load()
      _other -> socket |> put_flash(:error, "Certificate authority not found.") |> load()
    end
  end

  defp toggle_text(%{enabled: true, username: name}),
    do: "#{name} enabled. Its lines reach the hosts at their next sync."

  defp toggle_text(%{username: name}),
    do: "#{name} disabled. Its lines leave the hosts at their next sync."

  defp log_principal(socket, action, principal) do
    Activity.log(%{
      activity_type: "auth",
      action: Actions.name(action),
      target: "certificate principal #{principal.name}",
      actor_username: actor(socket)
    })
  end

  defp load(socket) do
    assign(socket,
      cas: Certs.list_cas(),
      principals: Certs.list_principals(),
      usage: Certs.principal_usage()
    )
  end

  defp blank_ca, do: %{"name" => "", "key_line" => "", "comment" => ""}

  defp preview(line) when line in [nil, ""], do: nil

  defp preview(line), do: Certs.parse_key(line)

  defp principal_form(params \\ %{}, action \\ nil) do
    %Principal{}
    |> Certs.change_principal(params)
    |> Map.put(:action, action)
    |> to_form(as: :principal)
  end

  defp parse_id(id) when is_integer(id), do: id

  defp parse_id(id) when is_binary(id) do
    case Integer.parse(id) do
      {int, ""} -> int
      _other -> 0
    end
  end

  defp parse_id(_id), do: 0

  defp admin?(socket), do: match?(%{role: "admin"}, socket.assigns[:current_user])
  defp actor(socket), do: socket.assigns.current_user.actor

  @impl true
  def render(assigns) do
    ~H"""
    <Layouts.app
      flash={@flash}
      current_user={@current_user}
      pending_sync={@pending_sync}
      active={:cert_authorities}
    >
      <.header>
        Certificates
        <:subtitle>
          Hosts that trust a certificate authority admit everyone who holds a certificate of it
          with a matching principal
        </:subtitle>
      </.header>

      <section id="cert-authorities" class="card border border-base-300 bg-base-100">
        <div class="card-body gap-4">
          <h2 class="card-title">Certificate authorities</h2>
          <p class="text-sm opacity-75">
            An authority is trusted on a login once it has access there: grant it on the
            <.link navigate={~p"/access"} class="link">Access</.link>
            page and choose the principals. ssm then writes <code>cert-authority,principals="…"</code>
            in front of its key.
          </p>

          <p :if={@cas == []} id="cert-authorities-empty" class="text-sm opacity-70">
            No certificate authority yet.
          </p>

          <div :if={@cas != []} class="overflow-x-auto">
            <table class="table table-sm">
              <thead>
                <tr>
                  <th>Name</th>
                  <th>Key type</th>
                  <th>Fingerprint</th>
                  <th>Access entries</th>
                  <th>State</th>
                  <th></th>
                </tr>
              </thead>
              <tbody>
                <tr :for={ca <- @cas} id={"ca-#{ca.user.id}"}>
                  <td>
                    <span class="font-mono text-sm">{ca.user.username}</span>
                    <div :if={ca.user.comment} class="text-xs opacity-60">{ca.user.comment}</div>
                  </td>
                  <td class="font-mono text-xs">{ca.key && ca.key.key_type}</td>
                  <td class="font-mono text-xs break-all">{ca.fingerprint || "no key"}</td>
                  <td>
                    <.link navigate={~p"/access?user_id=#{ca.user.id}"} class="link">
                      {ca.rows}
                    </.link>
                  </td>
                  <td>
                    <span class={[
                      "badge badge-sm",
                      (ca.user.enabled && "badge-success") || "badge-ghost"
                    ]}>
                      {if ca.user.enabled, do: "enabled", else: "disabled"}
                    </span>
                  </td>
                  <td class="whitespace-nowrap text-right">
                    <button
                      id={"ca-toggle-#{ca.user.id}"}
                      type="button"
                      class="btn btn-ghost btn-xs"
                      phx-click="ca-toggle"
                      phx-value-id={ca.user.id}
                      data-confirm={
                        ca.user.enabled &&
                          "Disable #{ca.user.username}? Its lines leave every host at the next sync; certificates of it stop working there."
                      }
                    >
                      {if ca.user.enabled, do: "Disable", else: "Enable"}
                    </button>
                    <button
                      id={"ca-delete-#{ca.user.id}"}
                      type="button"
                      class="btn btn-ghost btn-xs text-error"
                      phx-click="ca-delete"
                      phx-value-id={ca.user.id}
                      data-confirm={"Delete #{ca.user.username} and its #{ca.rows} access entries? Its lines leave every host at the next sync."}
                    >
                      Delete
                    </button>
                  </td>
                </tr>
              </tbody>
            </table>
          </div>

          <form id="ca-form" phx-change="ca-change" phx-submit="ca-save" class="space-y-2">
            <h3 class="font-medium">Add a certificate authority</h3>
            <div class="grid gap-3 sm:grid-cols-2">
              <.input
                type="text"
                id="ca-name"
                name="ca[name]"
                value={@ca["name"]}
                label="Name (also the comment of the line)"
                placeholder="e.g. sca-user-ca-202612"
                required
              />
              <.input
                type="text"
                id="ca-comment"
                name="ca[comment]"
                value={@ca["comment"]}
                label="Comment"
              />
            </div>
            <.input
              type="textarea"
              id="ca-key-line"
              name="ca[key_line]"
              value={@ca["key_line"]}
              label="Public key of the authority (or the whole cert-authority line)"
              required
            />
            <.key_preview preview={@preview} />
            <button
              type="submit"
              id="ca-save"
              class="btn btn-primary btn-sm"
              disabled={not match?({:ok, _}, @preview)}
            >
              Add certificate authority
            </button>
          </form>
        </div>
      </section>

      <section id="cert-principals" class="card mt-6 border border-base-300 bg-base-100">
        <div class="card-body gap-4">
          <h2 class="card-title">Principals</h2>
          <p class="text-sm opacity-75">
            The names an access entry of an authority can carry. They must match the groups the
            authority signs into its certificates.
          </p>

          <p :if={@principals == []} id="cert-principals-empty" class="text-sm opacity-70">
            No principal yet.
          </p>

          <div :if={@principals != []} class="overflow-x-auto">
            <table class="table table-sm">
              <thead>
                <tr>
                  <th>Name</th>
                  <th>Description</th>
                  <th>Access entries</th>
                  <th></th>
                </tr>
              </thead>
              <tbody>
                <tr :for={principal <- @principals} id={"principal-#{principal.id}"}>
                  <td class="font-mono text-sm">{principal.name}</td>
                  <td>{principal.description || "—"}</td>
                  <td>{Map.get(@usage, principal.name, 0)}</td>
                  <td class="text-right">
                    <button
                      id={"principal-delete-#{principal.id}"}
                      type="button"
                      class="btn btn-ghost btn-xs text-error"
                      phx-click="principal-delete"
                      phx-value-id={principal.id}
                      disabled={Map.has_key?(@usage, principal.name)}
                      title={
                        if Map.has_key?(@usage, principal.name),
                          do: "In use by an access entry",
                          else: "Delete principal"
                      }
                      data-confirm={"Delete the principal #{principal.name}?"}
                    >
                      Delete
                    </button>
                  </td>
                </tr>
              </tbody>
            </table>
          </div>

          <.form
            for={@principal_form}
            id="principal-form"
            phx-change="principal-change"
            phx-submit="principal-save"
            class="grid items-end gap-3 sm:grid-cols-[1fr_2fr_auto]"
          >
            <.input
              field={@principal_form[:name]}
              type="text"
              label="Name"
              placeholder="e.g. level-3"
              required
            />
            <.input field={@principal_form[:description]} type="text" label="Description" />
            <button type="submit" id="principal-save" class="btn btn-primary btn-sm mb-2">
              Add principal
            </button>
          </.form>
        </div>
      </section>
    </Layouts.app>
    """
  end

  attr :preview, :any, required: true

  defp key_preview(%{preview: nil} = assigns), do: ~H""

  defp key_preview(%{preview: {:ok, _parsed}} = assigns) do
    ~H"""
    <div id="ca-preview" class="rounded-box bg-base-200 px-3 py-2 text-sm">
      <div>
        Fingerprint: <span class="font-mono break-all">{elem(@preview, 1).fingerprint}</span>
      </div>
      <div class="text-xs opacity-70">
        {elem(@preview, 1).key_type}. Compare the fingerprint with the authority's own before
        you add it.
      </div>
    </div>
    """
  end

  defp key_preview(%{preview: {:error, _message}} = assigns) do
    ~H"""
    <p id="ca-preview-error" class="text-sm text-error">
      Not a public key: {elem(@preview, 1)}.
    </p>
    """
  end
end
