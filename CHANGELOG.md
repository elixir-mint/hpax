# Changelog

## v1.1.1

  * Address `CVE-2026-144493`: copy strings decoded from a header block before adding them to the dynamic table, so table entries no longer keep the block, and the socket read it arrived in, alive. See also GitHub advisory [GHSA-w8f2-6855-r9xf](https://github.com/elixir-mint/hpax/security/advisories/GHSA-w8f2-6855-r9xf).
  * Address `CVE-2026-129527`: encode headers given the `:never_store` action as never-indexed literals that reference only the static table, so their encoded size no longer shows whether a matching value is in the dynamic table. See also GitHub advisory [GHSA-7989-xcgc-c464](https://github.com/elixir-mint/hpax/security/advisories/GHSA-7989-xcgc-c464).
  * Address `CVE-2026-139970`: `HPAX.resize/2` no longer grows an encoding table past the `max_table_size` given to `HPAX.new/2`, so a peer's `SETTINGS_HEADER_TABLE_SIZE` can't make it grow without bound. To use a larger encoding table when the peer allows it, create the table with that size and resize it to the peer's current limit. See also GitHub advisory [GHSA-q77q-96f5-6mh9](https://github.com/elixir-mint/hpax/security/advisories/GHSA-q77q-96f5-6mh9).
  * Evict dynamic table entries and look them up by index without walking the table, so both no longer take time proportional to the number of entries.
  * Fix the `HPAX.new/2` typespec, which declared the options as a list of keyword lists.

## v1.1.0

  * Add `HPAX.protocol_resize/2`, to use instead of `HPAX.resize/2` when the maximum size of a decoding table changes. After a reduction, `HPAX.decode/2` requires the next block to start with a dynamic table size update, as RFC 9113 requires.
  * Return an error from `HPAX.decode/2` for malformed Huffman-coded strings and dynamic table size updates instead of raising or throwing.
  * Decode static table entries with no defined value, such as `:authority`, as an empty binary instead of `nil`.
  * Speed up Huffman decoding and table index lookups.

## v1.0.4

  * Address `CVE-2026-58226`—cap any HPACK variable-length unbounded integers. See also GitHub advisory [GHSA-jj2p-32j7-whj2](https://github.com/elixir-mint/hpax/security/advisories/GHSA-jj2p-32j7-whj2).

## v1.0.3

  * Silence warnings on (upcoming, at this time) Elixir 1.19+.

## v1.0.2

  * The changes in v1.0.1 introduced some subtle compression errors with HPACK encoding. This has been fixed in this version. See [this issue](https://github.com/elixir-mint/hpax/issues/20) for more details.

## v1.0.1

  * Fix some issues with dynamic table resizing. You should not need to do anything to your code, it should Just Work™. If you want to read more, [this issue](https://github.com/elixir-mint/hpax/issues/18) has all the context.

## v1.0.0

  * Silence warnings on Elixir 1.17+.
  * Require Elixir 1.12+.

## v0.2.0

  * Add `HPAX.new/2`, which supports a list of options. For now, the only option
    is `:huffman_encoding`, to choose whether to use Huffman encoding or not.
  * Add `HPAX.encode/3`, which supports encoding all headers with the same
    action.
  * Add the `HPAX.table/0` opaque type.

## v0.1.2

  * Fix `use Bitwise` deprecation warning.

## v0.1.1

  * Improve checking of dynamic resize updates.
