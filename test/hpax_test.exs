defmodule HPAXTest do
  use ExUnit.Case, async: true
  use ExUnitProperties

  test "new/1" do
    assert %HPAX.Table{} = HPAX.new(100)
  end

  describe "new/2" do
    test "raises for unknown options" do
      assert_raise ArgumentError, "unknown option: :unknown", fn ->
        HPAX.new(100, unknown: :option)
      end
    end
  end

  # https://http2.github.io/http2-spec/compression.html#rfc.section.C.2.1
  test "decode/2 with an example from the spec" do
    table = HPAX.new(1000)

    dump =
      <<0x40, 0x0A, 0x63, 0x75>> <>
        <<0x73, 0x74, 0x6F, 0x6D>> <>
        <<0x2D, 0x6B, 0x65, 0x79>> <>
        <<0x0D, 0x63, 0x75, 0x73>> <>
        <<0x74, 0x6F, 0x6D, 0x2D>> <> <<0x68, 0x65, 0x61, 0x64>> <> <<0x65, 0x72>>

    assert {:ok, headers, %HPAX.Table{}} = HPAX.decode(dump, table)
    assert headers == [{"custom-key", "custom-header"}]
  end

  test "decode/2 doesn't keep the binary the header block was taken from in the table" do
    name = :binary.copy("n", 65)
    value = :binary.copy("v", 65)

    # A string name, then the static name "user-agent" (index 58), each with a raw value.
    entries = [
      <<0b01000000, 0::1, 65::7, name::binary, 0::1, 65::7, value::binary>>,
      <<0b01::2, 58::6, 0::1, 65::7, value::binary>>
    ]

    entries = IO.iodata_to_binary(entries)

    <<block::binary-size(byte_size(entries)), _rest::binary>> =
      entries <> :binary.copy(<<0>>, 100_000)

    assert {:ok, [{^name, ^value}, {"user-agent", ^value}], table} =
             HPAX.decode(block, HPAX.new(4096))

    dynamic_table_start = length(HPAX.Table.__static_table__()) + 1

    assert {:ok, {"user-agent", indexed_name_value}} =
             HPAX.Table.lookup_by_index(table, dynamic_table_start)

    assert {:ok, {stored_name, stored_value}} =
             HPAX.Table.lookup_by_index(table, dynamic_table_start + 1)

    assert :binary.referenced_byte_size(stored_name) == 65
    assert :binary.referenced_byte_size(stored_value) == 65
    assert :binary.referenced_byte_size(indexed_name_value) == 65
  end

  test "decode/2 doesn't let an appended-to Huffman-decoded value grow the table entry" do
    value = :binary.copy("v", 256)
    encoded_value = IO.iodata_to_binary(HPAX.Types.encode_binary(value, true))
    block = <<0b01000000, 0::1, 1::7, "a">> <> encoded_value

    assert {:ok, [{"a", decoded_value}], table} = HPAX.decode(block, HPAX.new(4096))
    assert decoded_value == value

    _appended = decoded_value <> :binary.copy("x", 100_000)

    assert {:ok, {"a", stored_value}} =
             HPAX.Table.lookup_by_index(table, length(HPAX.Table.__static_table__()) + 1)

    assert :binary.referenced_byte_size(stored_value) == 256
  end

  test "decode/2 doesn't copy a name it takes from the table for every header" do
    name = :binary.copy("n", 3964)
    store = IO.iodata_to_binary([<<0b01000000>>, HPAX.Types.encode_binary(name, false), <<0>>])
    {:ok, _headers, table} = HPAX.decode(store, HPAX.new(4096))

    # Two literals with incremental indexing that take their name from dynamic index 62.
    assert {:ok, [{name1, ""}, {name2, ""}], table} = HPAX.decode(<<0x7E, 0, 0x7E, 0>>, table)

    dynamic_table_start = length(HPAX.Table.__static_table__()) + 1
    assert {:ok, {stored_name, ""}} = HPAX.Table.lookup_by_index(table, dynamic_table_start)
    assert :erts_debug.same(name1, stored_name)
    assert :erts_debug.same(name2, stored_name)
  end

  test "decode/2 of a fully-indexed reference to a static entry with no defined value returns an empty binary, not nil" do
    table = HPAX.new(1000)

    # Index 58 is "user-agent" (RFC 7541, Appendix A), which has no defined default value.
    # A peer is allowed to reference it via a plain Indexed Header Field Representation
    # (section 6.1); the decoded value must be a binary per this module's documented contract,
    # not the atom `nil`.
    assert {:ok, [{"user-agent", value}], %HPAX.Table{}} = HPAX.decode(<<0xBA>>, table)
    assert value == ""
  end

  # https://http2.github.io/http2-spec/compression.html#rfc.section.C.3.1
  test "encode/2 with a literal example from the spec" do
    table = HPAX.new(1000, huffman_encoding: :never)

    headers = [
      {:store, ":method", "GET"},
      {:store, ":scheme", "http"},
      {:store, ":path", "/"},
      {:store, ":authority", "www.example.com"}
    ]

    assert {encoded, %HPAX.Table{}} = HPAX.encode(headers, table)

    expected =
      <<0x82, 0x86, 0x84, 0x41, 0x0F, 0x77, 0x77, 0x77, 0x2E, 0x65, 0x78, 0x61, 0x6D, 0x70, 0x6C,
        0x65, 0x2E, 0x63, 0x6F, 0x6D>>

    assert IO.iodata_to_binary(encoded) == expected
  end

  test "encode/2 emits a compact indexed reference for a header whose value matches a static entry with no defined default value" do
    table = HPAX.new(1000, huffman_encoding: :never)

    # Index 58 is "user-agent" (RFC 7541, Appendix A), which has no defined default value in
    # the static table. Encoding it with a literal "" value should still find a full match
    # there and produce a single indexed-header-field byte (section 6.1), rather than falling
    # back to a longer literal representation.
    assert {encoded, %HPAX.Table{}} = HPAX.encode([{:store, "user-agent", ""}], table)
    assert IO.iodata_to_binary(encoded) == <<0xBA>>
  end

  test "encode/2 with :never_store doesn't depend on what the table holds" do
    empty = HPAX.new(1000, huffman_encoding: :never)

    {stored, with_entries} =
      HPAX.encode([{:store, ":path", "/secret"}, {:store, "x-secret", "value"}], empty)

    # Never-indexed literals (RFC 7541, section 6.2.3) with the name's static index (4 for
    # ":path"), or a literal name when it isn't in the static table, whether or not the header
    # is in the dynamic table.
    path = <<0b0001::4, 4::4, 7, "/secret">>
    secret = <<0b0001::4, 0::4, 8, "x-secret", 5, "value">>

    for table <- [empty, with_entries] do
      assert {encoded, _table} = HPAX.encode([{:never_store, ":path", "/secret"}], table)
      assert IO.iodata_to_binary(encoded) == path

      assert {encoded, _table} = HPAX.encode([{:never_store, "x-secret", "value"}], table)
      assert IO.iodata_to_binary(encoded) == secret
    end

    assert {encoded, _table} = HPAX.encode([{:never_store, ":method", "GET"}], empty)
    assert IO.iodata_to_binary(encoded) == <<0b0001::4, 2::4, 3, "GET">>

    {:ok, _headers, decode_table} = HPAX.decode(IO.iodata_to_binary(stored), HPAX.new(1000))

    assert {:ok, [{":path", "/secret"}, {"x-secret", "value"}], _table} =
             HPAX.decode(path <> secret, decode_table)
  end

  # https://http2.github.io/http2-spec/compression.html#rfc.section.C.4.1
  test "encode/2 with a Huffman example from the spec" do
    table = HPAX.new(1000, huffman_encoding: :always)

    headers = [
      {:store, ":method", "GET"},
      {:store, ":scheme", "http"},
      {:store, ":path", "/"},
      {:store, ":authority", "www.example.com"}
    ]

    assert {encoded, %HPAX.Table{}} = HPAX.encode(headers, table)

    expected =
      <<0x82, 0x86, 0x84, 0x41, 0x8C, 0xF1, 0xE3, 0xC2, 0xE5, 0xF2, 0x3A, 0x6B, 0xA0, 0xAB, 0x90,
        0xF4, 0xFF>>

    assert IO.iodata_to_binary(encoded) == expected
  end

  test "manually doing operations on the table that property-based testing would be " <>
         "so much better at doing :( we need stateful testing folks" do
    enc_table = HPAX.new(1000)
    dec_table = HPAX.new(1000)

    {encoded, enc_table} = HPAX.encode([{:store, "a", "A"}], enc_table)
    encoded = IO.iodata_to_binary(encoded)
    assert {:ok, [{"a", "A"}], dec_table} = HPAX.decode(encoded, dec_table)
    assert dynamic_entries(dec_table) == [{"a", "A"}]

    {encoded, enc_table} = HPAX.encode([{:store_name, "a", "other"}], enc_table)
    encoded = IO.iodata_to_binary(encoded)
    assert {:ok, [{"a", "other"}], dec_table} = HPAX.decode(encoded, dec_table)
    assert dynamic_entries(dec_table) == [{"a", "A"}]

    {encoded, enc_table} = HPAX.encode([{:store_name, "b", "B"}], enc_table)
    encoded = IO.iodata_to_binary(encoded)
    assert {:ok, [{"b", "B"}], dec_table} = HPAX.decode(encoded, dec_table)
    assert dynamic_entries(dec_table) == [{"b", "B"}, {"a", "A"}]

    {encoded, _enc_table} = HPAX.encode([{:no_store, "c", "C"}], enc_table)
    encoded = IO.iodata_to_binary(encoded)
    assert {:ok, [{"c", "C"}], dec_table} = HPAX.decode(encoded, dec_table)
    assert dynamic_entries(dec_table) == [{"b", "B"}, {"a", "A"}]
  end

  test "encode/3 with invalid headers" do
    table = HPAX.new(1000)

    assert_raise ArgumentError,
                 ~s(expected header name/value to be strings, got: :foo/"bar"),
                 fn ->
                   HPAX.encode([{:store, :foo, "bar"}], table)
                 end

    assert_raise ArgumentError,
                 ~s(expected header name/value to be strings, got: "foo"/:bar),
                 fn ->
                   HPAX.encode([{:store, "foo", :bar}], table)
                 end
  end

  property "encode/3 with a single action" do
    table = HPAX.new(500)

    check all action <- store_action(),
              headers <- list_of(header()) do
      assert {encoded, table} = HPAX.encode(action, headers, table)
      encoded = IO.iodata_to_binary(encoded)
      assert {:ok, decoded, _table} = HPAX.decode(encoded, table)
      assert decoded == headers
    end
  end

  property "encode/3 prepends dynamic resizes at the start of a block" do
    # The encoder can grow its table up to 30,000 bytes, and starts at 20,000.
    enc_table = HPAX.new(30_000) |> HPAX.resize(20_000)
    dec_table = HPAX.new(20_000)

    # Put a record in both to prime the pump. The table sizes should match
    {encoded, enc_table} = HPAX.encode([{:store, "bogus", "BOGUS"}], enc_table)
    encoded = IO.iodata_to_binary(encoded)
    assert {:ok, _decoded, dec_table} = HPAX.decode(encoded, dec_table)
    assert dec_table.size == enc_table.size
    assert enc_table.max_table_size == 20_000
    assert dec_table.max_table_size == 20_000

    # Scenario 1: Simulate the decoder growing the table via settings

    # First, the decoder resizes its table to some maximum size
    dec_table = HPAX.resize(dec_table, 40_000)

    # It then communicates that size to the encoder, who chooses a smaller size
    enc_table = HPAX.resize(enc_table, 30_000)

    # Now, encode a header
    {encoded, enc_table} = HPAX.encode([{:store, "lame", "LAME"}], enc_table)
    encoded = IO.iodata_to_binary(encoded)

    # Ensure that we encoded a resize on the wire
    assert <<0b001::3, rest::bitstring>> = encoded
    assert {:ok, 30_000, _rest} = HPAX.Types.decode_integer(rest, 5)

    # Finally, ensure that the decoder makes proper sense of this encoding and that it resizes
    # back down to the size chosen by the encoder
    assert {:ok, _decoded, dec_table} = HPAX.decode(encoded, dec_table)
    assert dec_table.size == enc_table.size
    assert enc_table.max_table_size == 30_000
    assert dec_table.max_table_size == 30_000

    # Scenario 2: Simulate the decoder shrinking the table ia settings

    # First, the decoder resizes its table to some maximum size
    dec_table = HPAX.resize(dec_table, 10_000)

    # It then communicates that size to the encoder, who chooses a smaller size
    enc_table = HPAX.resize(enc_table, 0)

    # It then changes its mind and goes back up to a size still smaller than the decoder's choice
    enc_table = HPAX.resize(enc_table, 1234)

    # Now, encode a header
    {encoded, enc_table} = HPAX.encode([{:store, "lame", "LAME"}], enc_table)
    encoded = IO.iodata_to_binary(encoded)

    # Ensure that we encoded two resizes in order on the wire
    assert <<0b001::3, rest::bitstring>> = encoded
    assert {:ok, 0, rest} = HPAX.Types.decode_integer(rest, 5)
    assert <<0b001::3, rest::bitstring>> = rest
    assert {:ok, 1234, _rest} = HPAX.Types.decode_integer(rest, 5)

    # Finally, ensure that the decoder makes proper sense of this encoding
    assert {:ok, _decoded, dec_table} = HPAX.decode(encoded, dec_table)
    assert dec_table.size == enc_table.size
    assert enc_table.max_table_size == 1234
    assert dec_table.max_table_size == 1234
  end

  test "resize/2 doesn't grow an encoding table past the size it was created with" do
    table = HPAX.new(4096) |> HPAX.resize(4_294_967_295)

    {encoded, table} = HPAX.encode([{:store, "x-request-id", "0"}], table)
    assert <<0b001::3, rest::bitstring>> = IO.iodata_to_binary(encoded)
    assert {:ok, 4096, _rest} = HPAX.Types.decode_integer(rest, 5)

    table =
      Enum.reduce(1..1000, table, fn index, table ->
        {_encoded, table} = HPAX.encode([{:store, "x-request-id", "#{index}"}], table)
        table
      end)

    assert table.max_table_size == 4096
    assert table.size <= 4096
  end

  # https://datatracker.ietf.org/doc/html/rfc7541#section-4.2
  property "decode/2 accepts dynamic resizes at the start of a block" do
    enc_table = HPAX.new(20_000)
    # Start with a non-empty decode table
    dec_table = HPAX.new(20_000)

    # Put a record in both to prime the pump. The table sizes should match
    {encoded, enc_table} = HPAX.encode([{:store, "bogus", "BOGUS"}], enc_table)
    encoded = IO.iodata_to_binary(encoded)
    assert {:ok, _decoded, dec_table} = HPAX.decode(encoded, dec_table)
    assert dec_table.size == enc_table.size
    assert enc_table.max_table_size == 20_000
    assert dec_table.max_table_size == 20_000

    # Encode a record but prepend a resize to it. The decode side will now be
    # smaller since it only contains the newly added record
    old_enc_table_size = enc_table.size
    {encoded, _enc_table} = HPAX.encode([{:store, "lame", "LAME"}], dec_table)
    encoded = <<0b001::3, 0::5>> <> IO.iodata_to_binary(encoded)
    assert {:ok, _decoded, dec_table} = HPAX.decode(encoded, dec_table)
    assert dec_table.size == enc_table.size - old_enc_table_size
    assert enc_table.max_table_size == 20_000
    assert dec_table.max_table_size == 0
  end

  # https://datatracker.ietf.org/doc/html/rfc7541#section-4.2
  property "decode/2 rejects dynamic resizes anywhere but at the start of a block" do
    enc_table = HPAX.new(20_000)
    dec_table = HPAX.new(20_000)

    check all headers_to_encode <- list_of(header_with_store(), min_length: 1) do
      assert {encoded, _enc_table} = HPAX.encode(headers_to_encode, enc_table)

      encoded = IO.iodata_to_binary(encoded) <> <<0b001::3, 0::5>>
      assert {:error, :protocol_error} = HPAX.decode(encoded, dec_table)
    end
  end

  # https://datatracker.ietf.org/doc/html/rfc7541#section-6.2
  property "decode/2 rejects dynamic resizes larger than the original table size" do
    enc_table = HPAX.new(29)
    dec_table = HPAX.new(29)

    check all headers_to_encode <- list_of(header_with_store(), min_length: 1) do
      assert {encoded, _enc_table} = HPAX.encode(headers_to_encode, enc_table)

      encoded = <<0b001::3, 0b11110::5>> <> IO.iodata_to_binary(encoded)
      assert {:error, :protocol_error} = HPAX.decode(encoded, dec_table)
    end
  end

  describe "protocol_resize/2" do
    # ":status: 404" stored with incremental indexing, 42 bytes in the dynamic table.
    @store_404 <<0x48, 3, "404">>
    # ":status: 500" stored the same way.
    @store_500 <<0x48, 3, "500">>
    # Indexed references to the first and second entries of the dynamic table.
    @indexed_62 <<0xBE>>
    @indexed_63 <<0xBF>>
    # Indexed reference to ":status: 200" in the static table.
    @indexed_200 <<0x88>>

    test "raising the maximum leaves the size of the table to the encoder" do
      table = HPAX.new(4096)

      # The encoder picks a 64 byte table, which fits one of the entries below.
      assert {:ok, [{":status", "404"}], table} =
               HPAX.decode(size_update(64) <> @store_404, table)

      table = HPAX.protocol_resize(table, 8192)
      assert table.max_table_size == 64

      # The encoder didn't ask for more room, so storing the second entry evicts the first.
      assert {:ok, [{":status", "500"}], table} = HPAX.decode(@store_500, table)
      assert {:ok, [{":status", "500"}], table} = HPAX.decode(@indexed_62, table)
      assert {:error, {:index_not_found, 63}} = HPAX.decode(@indexed_63, table)
    end

    test "lowering the maximum evicts entries and requires a size update" do
      assert {:ok, _headers, table} = HPAX.decode(@store_404, HPAX.new(4096))
      assert table.size == 42

      table = HPAX.protocol_resize(table, 0)
      assert table.max_table_size == 0
      assert table.size == 0

      assert {:error, :missing_size_update} = HPAX.decode(@indexed_200, table)
      assert {:error, :missing_size_update} = HPAX.decode(<<>>, table)

      assert {:ok, [{":status", "200"}], table} =
               HPAX.decode(size_update(0) <> @indexed_200, table)

      assert {:ok, [{":status", "200"}], _table} = HPAX.decode(@indexed_200, table)
    end

    test "a size update is required even when the entries fit the new maximum" do
      assert {:ok, _headers, table} = HPAX.decode(@store_404, HPAX.new(4096))

      table = HPAX.protocol_resize(table, 100)
      assert table.max_table_size == 100
      assert table.size == 42

      assert {:error, :missing_size_update} = HPAX.decode(@indexed_200, table)

      assert {:ok, [{":status", "200"}], _table} =
               HPAX.decode(size_update(100) <> @indexed_200, table)
    end

    test "no size update is required while the encoder stays below the new maximum" do
      assert {:ok, _headers, table} = HPAX.decode(size_update(64) <> @store_404, HPAX.new(4096))

      table = HPAX.protocol_resize(table, 100)
      assert table.max_table_size == 64

      assert {:ok, [{":status", "200"}], _table} = HPAX.decode(@indexed_200, table)
    end

    test "the smallest maximum has to be signalled when it changes more than once" do
      assert {:ok, _headers, table} = HPAX.decode(@store_404, HPAX.new(4096))

      table =
        table
        |> HPAX.protocol_resize(40)
        |> HPAX.protocol_resize(0)
        |> HPAX.protocol_resize(4096)

      assert {:error, :missing_size_update} =
               HPAX.decode(size_update(40) <> @indexed_200, table)

      assert {:ok, [{":status", "200"}], table} =
               HPAX.decode(size_update(0) <> size_update(4096) <> @indexed_200, table)

      assert table.max_table_size == 4096
    end

    test "a size update above the maximum is rejected" do
      table = HPAX.protocol_resize(HPAX.new(4096), 100)

      assert {:error, :protocol_error} = HPAX.decode(size_update(101), table)
      assert {:ok, [], _table} = HPAX.decode(size_update(100), table)
    end

    defp size_update(size) do
      <<0b001::3, HPAX.Types.encode_integer(size, 5)::bitstring>>
    end
  end

  describe "decode/2 of a dynamic table size update" do
    test "returns an error for an integer that never ends" do
      assert {:error, :bad_integer_encoding} = HPAX.decode(<<0x3F>>, HPAX.new(4096))

      assert {:error, :bad_integer_encoding} =
               HPAX.decode(<<0x20, 0x3F>>, HPAX.new(4096))
    end
  end

  property "encoding then decoding headers is circular" do
    table = HPAX.new(500)

    check all headers_to_encode <- list_of(header_with_action()),
              headers = for({_action, name, value} <- headers_to_encode, do: {name, value}) do
      assert {encoded, table} = HPAX.encode(headers_to_encode, table)
      encoded = IO.iodata_to_binary(encoded)
      assert {:ok, decoded, _table} = HPAX.decode(encoded, table)
      assert decoded == headers
    end
  end

  describe "interacting with joedevivo/hpack" do
    property "encoding through joedevivo/hpack and decoding through HPACK" do
      encode_table = :hpack.new_context(10_000)
      decode_table = HPAX.new(10_000)

      header_with_no_empty_value = filter(header(), fn {_name, value} -> value != "" end)

      check all headers <- list_of(header_with_no_empty_value) do
        {:ok, {encoded, _encode_table}} = :hpack.encode(headers, encode_table)
        assert {:ok, ^headers, _} = HPAX.decode(encoded, decode_table)
      end
    end

    property "encoding through HPACK and decoding through joedevivo/hpack" do
      encode_table = HPAX.new(10_000)
      decode_table = :hpack.new_context(10_000)

      check all headers_with_action <- list_of(header_with_action(), min_length: 1),
                headers = for({_action, name, value} <- headers_with_action, do: {name, value}) do
        {encoded, _encode_table} = HPAX.encode(headers_with_action, encode_table)

        assert {:ok, {^headers, _decode_table}} =
                 :hpack.decode(IO.iodata_to_binary(encoded), decode_table)
      end
    end
  end

  defp header_with_store() do
    map(header(), fn {name, value} -> {:store, name, value} end)
  end

  # Header generator.
  defp header_with_action() do
    action = store_action()
    bind(header(), fn {name, value} -> {action, constant(name), constant(value)} end)
  end

  defp header() do
    header_from_static_table =
      bind(member_of(HPAX.Table.__static_table__()), fn
        {name, ""} -> {constant(name), binary()}
        {name, value} -> constant({name, value})
      end)

    random_header = {string(0..127, min_length: 1), binary()}

    frequency([
      {1, header_from_static_table},
      {2, random_header}
    ])
  end

  defp store_action do
    member_of([:store, :store_name, :no_store, :never_store])
  end

  defp dynamic_entries(table) do
    for index <- 62..(61 + table.length)//1 do
      {:ok, entry} = HPAX.Table.lookup_by_index(table, index)
      entry
    end
  end
end
