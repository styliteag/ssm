defmodule Ssm.Certs.PrincipalsTest do
  use ExUnit.Case, async: true

  alias Ssm.Certs.Principals

  test "names: lower-case, at most 64 characters, no leading punctuation" do
    for name <- ["level-3", "sty-vm", "kunde-a", "a", "a.b_c-1", String.duplicate("a", 64)],
        do: assert(Principals.valid_name?(name), name)

    for name <- [
          "",
          "Level-3",
          "-x",
          "a b",
          "a,b",
          ~s(a"b),
          "a\n",
          String.duplicate("a", 65),
          nil
        ],
        do: refute(Principals.valid_name?(name), inspect(name))
  end

  test "normalize sorts and drops duplicates and blanks" do
    assert Principals.normalize(["ifp", "", "level-3", "ifp"]) == ["ifp", "level-3"]
    assert Principals.normalize([]) == nil
    assert Principals.normalize(nil) == nil
  end

  test "validate refuses a bad name and more than 32" do
    assert Principals.validate(["level-3"]) == :ok
    assert {:error, _} = Principals.validate(["level-3", "a b"])
    assert {:error, _} = Principals.validate(Enum.map(1..33, &"p#{&1}"))
  end

  test "options: comma list without spaces, own options after it" do
    assert Principals.options(["level-3", "ifp"], nil) ==
             {:ok, ~s(cert-authority,principals="ifp,level-3")}

    assert Principals.options(["level-3"], ~s(from="10.0.0.0/8")) ==
             {:ok, ~s(cert-authority,principals="level-3",from="10.0.0.0/8")}
  end

  test "options: never a line without principals or with a bad name" do
    assert Principals.options(nil, nil) == {:error, :no_principals}
    assert Principals.options([], "no-pty") == {:error, :no_principals}
    assert Principals.options([~s(a",no-pty x)], nil) == {:error, :invalid_principals}
  end
end
