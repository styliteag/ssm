defmodule Ssm.CertsTest do
  @moduledoc """
  Certificate authorities: the CA line is written only with principals,
  a CA never takes a normal key, split, merge or group grant, and only an
  admin grants it.
  """

  use Ssm.DataCase

  import Ssm.Fixtures

  alias Ssm.{Authorizations, Certs, Grants, Scope, Users}
  alias Ssm.Diffs.Expected
  alias Ssm.Users.BulkOps

  @ca_key "AAAAE2VjZHNhLXNoYTItbmlzdHAzODQAAAAIbmlzdHAzODQAAABhBLZ6XP1Z3ID2Gu+mrvNmniIW09TVfPO4q03NDCa/7xGL/6I5J0Aw2d5cpsBQ2arCmO9y204ffmNd4YGCl7gAVMgojtY+uXnJlp9O+O1LR9v2togJOk2FfAfNyf/FAws4ag=="
  @ca_line ~s(cert-authority,principals="level-3" ecdsa-sha2-nistp384 #{@ca_key} sca-user-ca-202612)

  defp ca_fixture do
    for name <- ~w(level-3 ifp), do: {:ok, _} = Certs.create_principal(%{name: name})
    {:ok, ca} = Certs.create_ca(%{name: "sca-user-ca-202612", key_line: @ca_line})
    ca
  end

  defp grant(ca, host, attrs) do
    Authorizations.create_authorization(
      Map.merge(%{user_id: ca.id, host_id: host.id, login: "root"}, attrs)
    )
  end

  test "create_ca reads a whole cert-authority line and shows the fingerprint" do
    ca = ca_fixture()
    assert ca.kind == "ca"

    assert [%{fingerprint: "SHA256:rv8ckF4lsJen2HxFv6kYvw5DwvOBK542Lsl8UEUOG+A", rows: 0}] =
             Certs.list_cas()

    assert {:error, {:key_line, _}} = Certs.create_ca(%{name: "other", key_line: "nonsense"})
    assert {:error, {:key_line, _}} = Certs.create_ca(%{name: "twice", key_line: @ca_line})
    assert Users.get_user(ca.id)
    refute Enum.any?(Users.list_users(), &(&1.username == "twice"))
  end

  test "the line is rendered with sorted principals, own options after them" do
    ca = ca_fixture()
    host = host_fixture()
    {:ok, _} = grant(ca, host, %{principals: ["level-3", "ifp"], options: ~s(from="10.0.0.0/8")})

    assert Expected.lines(host.id, "root").lines == [
             ~s(cert-authority,principals="ifp,level-3",from="10.0.0.0/8" ) <>
               "ecdsa-sha2-nistp384 #{@ca_key} sca-user-ca-202612"
           ]
  end

  test "a CA row needs principals from the catalog; a person's row takes none" do
    ca = ca_fixture()
    host = host_fixture()

    assert {:error, changeset} = grant(ca, host, %{})
    assert %{principals: ["choose at least one principal"]} = errors_on(changeset)

    assert {:error, changeset} = grant(ca, host, %{principals: ["kunde-x"]})
    assert %{principals: ["not in the catalog: kunde-x"]} = errors_on(changeset)

    assert {:error, changeset} = grant(user_fixture(), host, %{principals: ["level-3"]})
    assert %{principals: [_]} = errors_on(changeset)
  end

  test "a stored CA row without principals is never written, in no form" do
    ca = ca_fixture()
    host = host_fixture()
    {:ok, auth} = grant(ca, host, %{principals: ["level-3"]})
    Ssm.Repo.update_all(Ssm.Authorizations.Authorization, set: [principals: nil])

    assert %{lines: [], refused: [%{reason: "no principals"}]} = Expected.lines(host.id, "root")
    assert auth.principals == ["level-3"]
  end

  test "cert-authority and principals cannot be typed into the options" do
    host = host_fixture()

    for options <- ["cert-authority", ~s(principals="level-3"), ~s(no-pty,Cert-Authority)] do
      assert {:error, changeset} =
               Authorizations.create_authorization(%{
                 user_id: user_fixture().id,
                 host_id: host.id,
                 login: "root",
                 options: options
               })

      assert %{options: [_]} = errors_on(changeset)
    end
  end

  test "only an admin grants a CA or changes its principals" do
    ca = ca_fixture()
    host = host_fixture()
    attrs = %{user_id: ca.id, host_id: host.id, login: "root", principals: ["level-3"]}
    scope = Scope.global()

    assert {:error, _} = Authorizations.create_authorization(scope, attrs, role: "operator")
    assert {:error, _} = Authorizations.create_authorization(scope, attrs)
    assert {:ok, auth} = Authorizations.create_authorization(scope, attrs, role: "admin")

    assert {:error, _} =
             Authorizations.update_authorization(scope, auth, %{principals: ["ifp"]},
               role: "operator"
             )

    assert {:ok, _} =
             Authorizations.update_authorization(scope, auth, %{comment: "x"}, role: "operator")

    assert {:error, _} =
             Authorizations.bulk_grant(scope, [ca.id], [host_fixture().id], "root", nil,
               role: "operator",
               principals: ["level-3"]
             )
  end

  test "removing a principal marks the host revocation pending, adding one does not" do
    ca = ca_fixture()
    host = host_fixture()
    {:ok, auth} = grant(ca, host, %{principals: ["level-3"]})

    {:ok, auth} = Authorizations.update_authorization(auth, %{principals: ["ifp", "level-3"]})
    refute Ssm.Diffs.Revocations.pending?(host.id)

    {:ok, _} = Authorizations.update_authorization(auth, %{principals: ["ifp"]})
    assert Ssm.Diffs.Revocations.pending?(host.id)
  end

  test "a CA takes no normal key, split, merge or group grant" do
    ca = ca_fixture()
    person = user_fixture()
    key = key_fixture(person)
    [ca_key] = Users.list_keys(user_id: ca.id)

    assert {:error, _} =
             Users.create_key(%{user_id: ca.id, key_type: "ssh-ed25519", key_base64: "AAAAX"})

    assert {:error, _} = Users.update_key(key, %{user_id: ca.id})
    assert {:error, _} = Users.update_key(ca_key, %{user_id: person.id})
    assert {:error, _} = Users.delete_key(ca_key)
    assert {:error, :cert_authority} = BulkOps.split_user(ca, "x", [ca_key.id])
    assert {:error, :cert_authority} = BulkOps.merge_users([ca], person)
    assert {:error, :cert_authority} = BulkOps.merge_users([person], ca)

    {:ok, group} = Ssm.Groups.create_group(%{name: "g", slug: "g"})

    assert {:error, %Ecto.Changeset{}} =
             Grants.create_grant(%{role: "admin", actor: "admin", scope: Scope.global()}, %{
               ssh_user_id: ca.id,
               group_id: group.id,
               login: "root"
             })
  end

  test "a principal in use cannot be deleted" do
    ca = ca_fixture()
    {:ok, _} = grant(ca, host_fixture(), %{principals: ["level-3"]})
    [ifp, level3] = Certs.list_principals()

    assert {:error, :in_use} = Certs.delete_principal(level3)
    assert {:ok, _} = Certs.delete_principal(ifp)
    assert {:error, _} = Certs.create_principal(%{name: "Level-3"})
  end
end
