defmodule SsmWeb.AddAccessDialog do
  @moduledoc """
  The diff page's "Add access" dialog for one login of the shown host: an
  SSH user, or for an admin a certificate authority with its principals
  (`SsmWeb.PrincipalPicker`), gets an access entry for that login. Host and
  login are fixed when the dialog opens; the form only picks the SSH user,
  options, comment and principals (`attrs/2`). SSH users that already hold
  access as the login here are not offered.

  `SsmWeb.DiffLive` runs the events (`add-access-open|validate|save|cancel`)
  and the write (`Ssm.Authorizations.create_authorization/3`): a database
  write only, the host follows at its next sync.
  """

  use SsmWeb, :html

  import SsmWeb.PrincipalPicker

  alias Ssm.Authorizations
  alias Ssm.Authorizations.Authorization

  @fields ~w(user_id options comment principals)

  @doc """
  The dialog for `login` on `host`: `users` are all SSH users, `taken` the
  user ids already holding access as the login here. Certificate
  authorities are offered to admins only: their principals are admin-only
  (`Ssm.Certs.Access.validate_role/2`).
  """
  @spec open(Ssm.Hosts.Host.t(), String.t(), [Ssm.Users.User.t()], MapSet.t(), boolean()) ::
          map()
  def open(host, login, users, taken, admin?) do
    offered =
      Enum.reject(users, &(MapSet.member?(taken, &1.id) or (&1.kind == "ca" and not admin?)))

    ca_ids = for %{kind: "ca", id: id} <- offered, into: MapSet.new(), do: id

    %{
      host_id: host.id,
      host_name: host.name,
      login: login,
      ca_ids: ca_ids,
      options: user_options(offered),
      principals: if(MapSet.size(ca_ids) > 0, do: Ssm.Certs.list_principals(), else: []),
      form: to_form(Authorizations.change_authorization(%Authorization{}), as: :access)
    }
  end

  @doc "The dialog after a form change."
  @spec change(map(), map()) :: map()
  def change(dialog, params) do
    form =
      %Authorization{}
      |> Authorizations.change_authorization(attrs(dialog, params))
      |> Map.put(:action, :validate)
      |> to_form(as: :access)

    %{dialog | form: form}
  end

  @doc "The dialog showing a refused write."
  @spec refused(map(), Ecto.Changeset.t()) :: map()
  def refused(dialog, changeset), do: %{dialog | form: to_form(changeset, as: :access)}

  @doc "Attributes for the write: the form's fields plus the dialog's host and login."
  @spec attrs(map(), map()) :: map()
  def attrs(dialog, params) do
    params
    |> Map.take(@fields)
    |> Map.merge(%{"host_id" => dialog.host_id, "login" => dialog.login})
  end

  @doc "Is a certificate authority selected?"
  @spec ca?(map()) :: boolean()
  def ca?(%{form: form, ca_ids: ca_ids}) do
    case Integer.parse(to_string(form[:user_id].value)) do
      {id, ""} -> MapSet.member?(ca_ids, id)
      _ -> false
    end
  end

  # persons first, then certificate authorities; a flat list without CAs
  defp user_options(users) do
    {cas, persons} = Enum.split_with(users, &(&1.kind == "ca"))
    persons = Enum.map(persons, &user_option/1)

    case cas do
      [] -> persons
      cas -> [{"SSH users", persons}, {"Certificate authorities", Enum.map(cas, &user_option/1)}]
    end
  end

  defp user_option(%{enabled: false} = user), do: {"#{user.username} (disabled)", user.id}
  defp user_option(user), do: {user.username, user.id}

  attr :dialog, :map, required: true

  def add_access_modal(assigns) do
    assigns = assign(assigns, :ca, ca?(assigns.dialog))

    assigns =
      assign(assigns, :warning, assigns.ca && personal_login_warning(assigns.dialog.login))

    ~H"""
    <.modal id="add-access-modal" on_cancel={JS.push("add-access-cancel")}>
      <:title>Add access as {@dialog.login} on {@dialog.host_name}</:title>
      <p class="mb-3 text-sm opacity-70">
        The SSH user's keys (or the certificate authority's line) are written to {@dialog.login}'s authorized_keys at the next sync.
      </p>
      <.form
        for={@dialog.form}
        id="add-access-form"
        phx-change="add-access-validate"
        phx-submit="add-access-save"
        class="space-y-2"
      >
        <.input
          field={@dialog.form[:user_id]}
          id="add-access-user"
          type="select"
          searchable
          label="SSH user or certificate authority"
          prompt="Select"
          options={@dialog.options}
          required
        />
        <p :if={@dialog.options == []} class="text-sm opacity-70">
          Every SSH user already has access as {@dialog.login} here.
        </p>
        <.principal_picker
          :if={@ca}
          id="add-access-principals"
          name="access[principals][]"
          principals={@dialog.principals}
          selected={List.wrap(@dialog.form[:principals].value)}
          errors={Enum.map(@dialog.form[:principals].errors, &translate_error/1)}
          warning={@warning}
        />
        <.input
          field={@dialog.form[:options]}
          type="text"
          label={if @ca, do: "Additional restrictions (optional)", else: "authorized_keys options"}
          placeholder={~s(e.g. no-pty,from="10.0.0.0/8")}
        />
        <.input field={@dialog.form[:comment]} type="text" label="Comment" />
        <div class="modal-action">
          <button type="button" class="btn btn-ghost" phx-click="add-access-cancel">Cancel</button>
          <button id="add-access-save" type="submit" class="btn btn-primary" data-confirm={@warning}>
            Add access
          </button>
        </div>
      </.form>
    </.modal>
    """
  end
end
