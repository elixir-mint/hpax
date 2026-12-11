defmodule HPAX.TableTest do
  use ExUnit.Case, async: true
  use ExUnitProperties

  alias HPAX.Table

  test "new/1" do
    assert %Table{} = Table.new(100, :always)
  end

  test "adding headers and fetching them by value" do
    table = Table.new(10_000, :always)

    # These are in the static table.
    assert {:full, _} = Table.lookup_by_header(table, ":status", "200")
    # :authority has no defined value in the static table (RFC 7541, Appendix A), which is
    # represented as the empty binary, so it's a full match against "" and a name-only match
    # against anything else.
    assert {:full, _} = Table.lookup_by_header(table, ":authority", "")
    assert {:name, _} = Table.lookup_by_header(table, ":authority", "https://example.com")

    assert Table.lookup_by_header(table, "my-nonexistent-header", "") == :not_found
    assert Table.lookup_by_header(table, "my-nonexistent-header", "my-value") == :not_found

    table = Table.add(table, ":my-header", "my-value")

    assert {:full, _} = Table.lookup_by_header(table, ":my-header", "my-value")
    assert {:name, _} = Table.lookup_by_header(table, ":my-header", "other-value")
    assert {:name, _} = Table.lookup_by_header(table, ":my-header", "")
  end

  test "lookup_static_name/1 returns the first static index for a name" do
    # ":status" is at indexes 8 to 14 (RFC 7541, Appendix A).
    assert Table.lookup_static_name(":status") == {:ok, 8}
    assert Table.lookup_static_name("authorization") == {:ok, 23}
    assert Table.lookup_static_name("x-custom") == :error
  end

  test "LRU eviction" do
    dynamic_table_start = length(Table.__static_table__()) + 1

    # This fits two headers that have name and value of 4 bytes (4 + 4 + 32, twice).
    table = Table.new(80, :always)

    table = Table.add(table, "aaaa", "AAAA")
    table = Table.add(table, "bbbb", "BBBB")
    assert Table.lookup_by_index(table, dynamic_table_start + 1) == {:ok, {"aaaa", "AAAA"}}
    assert Table.lookup_by_index(table, dynamic_table_start) == {:ok, {"bbbb", "BBBB"}}

    # We need to remove one now.
    table = Table.add(table, "cccc", "CCCC")
    assert Table.lookup_by_index(table, dynamic_table_start) == {:ok, {"cccc", "CCCC"}}
    assert Table.lookup_by_index(table, dynamic_table_start + 1) == {:ok, {"bbbb", "BBBB"}}
    assert Table.lookup_by_index(table, dynamic_table_start + 2) == :error
  end

  describe "looking headers up by index" do
    test "with an index out of bounds" do
      assert Table.lookup_by_index(Table.new(100, :never), 1000) == :error
    end

    test "with an index in the static table" do
      table = Table.new(100, :never)

      for {header, index} <- Enum.with_index(Table.__static_table__(), 1) do
        assert Table.lookup_by_index(table, index) == {:ok, header}
      end
    end

    test "with shallow and deep indices in the dynamic table" do
      dynamic_table_start = length(Table.__static_table__()) + 1

      table =
        Enum.reduce(1..64, Table.new(10_000, :never), fn index, table ->
          Table.add(table, "header-#{index}", "value-#{index}")
        end)

      assert Table.lookup_by_index(table, dynamic_table_start) ==
               {:ok, {"header-64", "value-64"}}

      assert Table.lookup_by_index(table, dynamic_table_start + 63) ==
               {:ok, {"header-1", "value-1"}}

      assert Table.lookup_by_index(table, dynamic_table_start + 64) == :error
    end
  end

  property "adding a header and then looking it up always returns the index of that header" do
    check all {name, value} <- {string(0..127, min_length: 1), binary()} do
      assert %Table{} = table = Table.new(10_000, :never)
      assert %Table{} = table = Table.add(table, name, value)
      assert {:full, 62} = Table.lookup_by_header(table, name, value)
    end
  end

  property "adding and evicting entries matches a list of entries, newest first" do
    check all operations <-
                list_of(
                  one_of([
                    tuple({constant(:add), header_name(), binary(max_length: 40)}),
                    tuple({constant(:dynamic_resize), integer(0..300)})
                  ]),
                  max_length: 100
                ) do
      added = for {:add, name, value} <- operations, do: {name, value}

      Enum.reduce(operations, {Table.new(300, :never), []}, fn operation, {table, expected} ->
        {table, expected} =
          case operation do
            {:add, name, value} ->
              {Table.add(table, name, value),
               evict([{name, value} | expected], table.max_table_size)}

            {:dynamic_resize, size} ->
              {Table.dynamic_resize(table, size), evict(expected, size)}
          end

        assert table.length == length(expected)
        assert table.size == Enum.sum(Enum.map(expected, &entry_size/1))

        for {entry, index} <- Enum.with_index(expected, 62) do
          assert Table.lookup_by_index(table, index) == {:ok, entry}
        end

        assert Table.lookup_by_index(table, 62 + length(expected)) == :error

        for {name, value} <- added do
          assert Table.lookup_by_header(table, name, value) ==
                   expected_lookup_by_header(expected, name, value)
        end

        {table, expected}
      end)
    end
  end

  test "evicted entries kept in the list never add up to more than the table's maximum size" do
    # Entries of decreasing size keep the live entries outnumbering the evicted ones, so this
    # checks the evicted entries by size, not by count.
    table =
      Enum.reduce(1..184, Table.new(4096, :never), fn index, table ->
        Table.add(table, "", :binary.copy("v", max(trunc(5909 / index), 32) - 32))
      end)

    retained = Enum.sum(Enum.map(table.entries, &entry_size/1))
    assert table.size <= 4096
    assert retained - table.size <= 4096
  end

  describe "resizing" do
    test "increasing the protocol max table size past the size the table was created with" do
      table = Table.new(4096, :never)
      table = Table.add(table, "aaaa", "AAAA")
      table = Table.resize(table, 8192)
      assert table.size == 40
      assert table.max_table_size == 4096
      assert table.protocol_max_table_size == 8192
    end

    test "increasing the protocol max table size up to the size the table was created with" do
      table = Table.new(8192, :never)
      table = Table.resize(table, 4096)
      assert table.max_table_size == 4096

      table = Table.resize(table, 16384)
      assert table.max_table_size == 8192
      assert table.protocol_max_table_size == 16384
    end

    test "decreasing the protocol max table size but above table size" do
      table = Table.new(4096, :never)
      table = Table.add(table, "aaaa", "AAAA")
      table = Table.resize(table, 2048)
      assert table.size == 40
      assert table.max_table_size == 2048
      assert table.protocol_max_table_size == 2048
    end

    test "decreasing the protocol max table size below current size should evict" do
      table = Table.new(4096, :never)
      table = Table.add(table, "aaaa", "AAAA")
      table = Table.add(table, "bbbb", "BBBB")
      table = Table.resize(table, 60)
      assert table.size == 40
      assert table.max_table_size == 60
      assert table.protocol_max_table_size == 60
    end
  end

  describe "dynamically resizing" do
    test "decreasing the max table size but above table size" do
      table = Table.new(4096, :never)
      table = Table.add(table, "aaaa", "AAAA")
      table = Table.dynamic_resize(table, 2048)
      assert table.size == 40
      assert table.max_table_size == 2048
      assert table.protocol_max_table_size == 4096
    end

    test "decreasing the protocol max table size below current size should evict" do
      table = Table.new(4096, :never)
      table = Table.add(table, "aaaa", "AAAA")
      table = Table.add(table, "bbbb", "BBBB")
      table = Table.dynamic_resize(table, 60)
      assert table.size == 40
      assert table.max_table_size == 60
      assert table.protocol_max_table_size == 4096
    end
  end

  defp evict(entries, max_size) do
    if Enum.sum(Enum.map(entries, &entry_size/1)) > max_size do
      evict(Enum.drop(entries, -1), max_size)
    else
      entries
    end
  end

  defp entry_size({name, value}), do: byte_size(name) + byte_size(value) + 32

  # Names that aren't in the static table, so lookups only depend on the dynamic table.
  defp header_name do
    map(string(:alphanumeric, max_length: 4), &("x-" <> &1))
  end

  defp expected_lookup_by_header(entries, name, value) do
    indexed = Enum.with_index(entries, 62)

    case Enum.find(indexed, fn {entry, _index} -> entry == {name, value} end) do
      {_entry, index} ->
        {:full, index}

      nil ->
        case Enum.filter(indexed, fn {{entry_name, _}, _index} -> entry_name == name end) do
          [] -> :not_found
          matches -> {:name, matches |> List.last() |> elem(1)}
        end
    end
  end
end
