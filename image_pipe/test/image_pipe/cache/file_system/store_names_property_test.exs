defmodule ImagePipe.Cache.FileSystem.StoreNamesPropertyTest do
  use ExUnit.Case, async: true
  use ExUnitProperties

  alias ImagePipe.Cache.FileSystem.Store

  property "an entry filename parses back to its parts" do
    check all hash <- hex64(),
              body_sha256 <- hex64(),
              size <- non_negative_integer(),
              cost <- non_negative_integer(),
              meta <- positive_integer() do
      name = Store.entry_filename(hash, body_sha256, size, cost, meta)
      row = {decode(hash), size, cost, decode(body_sha256), meta}

      assert {:ok,
              %{
                key_hash: ^hash,
                body_sha256: ^body_sha256,
                size_bytes: ^size,
                cost_us: ^cost,
                meta_bytes: ^meta,
                filename: ^name
              }} = Store.parse_filename(name)

      assert Store.entry_row(name) == {:ok, row}
      assert Store.classify(name) == {:entry, hash, row}
    end
  end

  property "a hash that isn't lowercase hex is rejected" do
    check all hash <- hex64(),
              body_sha256 <- hex64(),
              in_sha? <- boolean(),
              position <- integer(0..63),
              char <- member_of(~c"ABCDEFG.-+ /\0") do
      {hash, body_sha256} =
        if in_sha?,
          do: {hash, replace_at(body_sha256, position, char)},
          else: {replace_at(hash, position, char), body_sha256}

      name = Store.entry_filename(hash, body_sha256, 10, 20, 30)

      assert Store.parse_filename(name) == {:error, :invalid_filename}
      assert Store.entry_row(name) == :error
      assert Store.classify(name) == :unrelated
    end
  end

  property "a size, cost, or metadata length that isn't plain digits is rejected" do
    check all hash <- hex64(),
              body_sha256 <- hex64(),
              digits <- string(?0..?9, min_length: 1),
              bad <- member_of(["", "-" <> digits, "+" <> digits, digits <> "x", "1.5", " 1"]),
              field <- member_of([:size, :cost, :meta]) do
      fields = %{size: digits, cost: digits, meta: "1" <> digits} |> Map.put(field, bad)
      name = "#{hash}.#{body_sha256}.#{fields.size}.#{fields.cost}.#{fields.meta}.entry"

      assert Store.parse_filename(name) == {:error, :invalid_filename}
      assert Store.entry_row(name) == :error
      assert Store.classify(name) == :unrelated
    end
  end

  test "classifies temp, legacy, and unrelated names" do
    hash = String.duplicate("a", 64)
    body_sha256 = String.duplicate("b", 64)

    assert Store.classify(".#{hash}.Ab_c-dE.tmp") == :temp
    assert Store.classify(hash <> ".meta") == :legacy
    assert Store.classify("#{hash}.#{body_sha256}.body") == :legacy
    assert Store.classify("#{hash}.#{body_sha256}.10.20.body") == :legacy

    for name <- [
          String.upcase(hash) <> ".meta",
          "notes.meta",
          ".#{hash}..tmp",
          ".#{hash}.a.b.tmp",
          ".image-pipe-Ab_c-dE.tmp",
          "#{hash}.#{body_sha256}.10.20.0.entry",
          "#{hash}.#{body_sha256}.10.20.entry",
          "aa"
        ],
        do: assert(Store.classify(name) == :unrelated, name)
  end

  defp hex64, do: map(binary(length: 32), &Base.encode16(&1, case: :lower))

  defp decode(hex), do: Base.decode16!(hex, case: :lower)

  defp replace_at(string, position, char) do
    <<before::binary-size(^position), _old, rest::binary>> = string
    <<before::binary, char, rest::binary>>
  end
end
