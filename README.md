# arrow-array

Off-GC Apache Arrow columnar arrays, builders, `RecordBatch`, late-materialization `SelectionVector`, streaming `BatchStream`, and zero-leak `DictionaryEncoder` for Crystal.

## Features

- **Flat Columnar Arrays & Builders:**
  - `Arrow::PrimitiveArray(T)` & `PrimitiveArrayBuilder(T)` with typed aliases (`Int8Array`, `Int16Array`, `Int32Array`, `Int64Array`, `UInt8Array`, `UInt16Array`, `UInt32Array`, `UInt64Array`, `Float16Array`, `Float32Array`, `Float64Array`, `Int256Array`). Its `data_type` gives the values their meaning: `Date32`, `Time32`, and `Decimal32` are stored as `Int32`; `Date64`, `Time64`, `Timestamp`, `Duration`, and `Decimal64` as `Int64`; `Decimal256` as `Arrow::Int256`.
  - `Arrow::Decimal.parse` / `.format` for all decimal widths, `Arrow::Float16` (comparable with every other number), and `Arrow::Int256` with checked arithmetic. `Decimal.to_decimal128`, `.to_decimal256`, `.to_float64` and `.to_storage` convert whole columns between the widths, for scales from -128 to 127.
  - `Arrow::FixedSizeBinaryArray` & `FixedSizeBinaryArrayBuilder`.
  - `Arrow::BooleanArray` & `BooleanArrayBuilder` (bit-packed with word-accelerated `true_count`).
  - `Arrow::Utf8ViewArray` / `Arrow::BinaryViewArray` & builders (German-style 16-byte `StringView` inline <= 12 bytes + 4-byte prefix).
  - `Arrow::Decimal128Array` & `Decimal128ArrayBuilder` (fixed 16-byte `Int128` decimals with zero-allocation parsing & formatting).
  - `Arrow::IntervalArray` & `IntervalArrayBuilder` (`YearMonth`, `IntervalDayTime`, `IntervalMonthDayNano`).
  - `Arrow::NullColumnArray` (zero-allocation all-null column) and `Arrow::ConstantArray` (O(1)-memory broadcast literal).
- **Nested & Encoded Arrays:** `Arrow::ListArray` / `ListArrayBuilder`, `Arrow::StructArray` / `StructArrayBuilder`, `Arrow::MapArray` / `MapArrayBuilder`, `Arrow::FixedSizeListArray`, `Arrow::ListViewArray`, `Arrow::UnionArray` (sparse and dense), `Arrow::RunEndEncodedArray` (each with a builder), and `Arrow::DictionaryArray`.
- **Growing Blocks:** `Utf8ViewArrayBuilder` and `BinaryViewArrayBuilder` start with 64 KiB blocks and double them up to 16 MiB, so large columns have few data buffers. A fixed `block_size` can be given.
- **Released Arrays:** Using an array after its `release` raises `Arrow::ReleasedError`; `ensure_readable` asks for that without reading anything.
- **Validation (`validate!`):** Constructors make O(1) checks. `validate!` checks an array or batch completely, for data from untrusted sources, and raises `Arrow::ValidationError`.
- **Value Equality (`value_equal?`):** Compares arrays or batches by their logical content, whatever the slices, selections, or encodings. (`==` compares identity.)
- **Generic Construction (`Arrow::ColumnArray.from`, `Arrow::RecordBatch.from`):** Convert any Crystal `Enumerable(T)` (primitives, `Bool`, `String`, `Bytes`, `Nil`, `Int128`, `Time`, `Time::Span`, intervals, and recursively nested `Array`, `Hash`, and `NamedTuple` — nullable or non-null) into the corresponding concrete `ColumnArray`, or build an entire `RecordBatch` directly from keyword arguments / a `NamedTuple` with automatic schema inference.
- **Record Batches (`Arrow::RecordBatch`):** Equal-length columnar batches with schema validation, zero-copy `project`, `project_with_schema`, `slice`, optional late-materialization `SelectionVector` (`with_selection`), and optional changelog `ops : Int8Array?`.
- **Late-Materialization Selection (`Arrow::SelectionVector`):** Contiguous off-GC `UInt32` row index vector built via hardware-CTZ `from_boolean_array`, with `compose` and `selectivity`.
- **Pull-Based Streaming (`Arrow::BatchStream`):** Ownership-safe `BatchStream` interface with `each_batch`, `collect_batches`, scoped bounded-memory `with_batches` (`BatchCursor` + `LeasedBatch`), `ArrayBatchStream`, and `SingleBatchStream`.
- **Off-GC Dictionary Encoding (`Arrow::DictionaryEncoder`):** Fast stack-probed cardinality check + open-addressed off-GC hash tables (`encode_utf8_view?`, `encode_primitive?`) returning `DictionaryEncodingResult`.

## Installation

Add this to your application's `shard.yml`:

```yaml
dependencies:
  arrow-array:
    github: arrow-cr/arrow-array
    version: ~> 1.0.0
```

## Quick Example

```crystal
require "arrow-array"

pool = Arrow::MemoryPool.new
schema = Arrow::Schema.new([
  Arrow::Field.new("id", Arrow::DataType.int64, nullable: false),
  Arrow::Field.new("city", Arrow::DataType.utf8_view, nullable: true),
  Arrow::Field.new("active", Arrow::DataType.boolean, nullable: false),
])

batch = Arrow::RecordBatch.new(schema, [
  Arrow::Int64Array.from_values([1_i64, 2_i64, 3_i64], pool: pool),
  Arrow::Utf8ViewArray.from_nullable(["Montreal", nil, "Tokyo"], pool: pool),
  Arrow::BooleanArray.from_values([true, false, true], pool: pool),
] of Arrow::ColumnArray)

# Zero-copy filter via SelectionVector
sel = Arrow::SelectionVector.from_boolean_array(batch["active"].as(Arrow::BooleanArray), pool: pool)
filtered = batch.with_selection(sel, pool: pool)
puts "Logical rows: #{filtered.row_count} / physical: #{filtered.physical_row_count}"

# Stream batches with bounded memory using scoped leases
stream = Arrow::SingleBatchStream.new(schema, filtered)
stream.with_batches do |cursor|
  cursor.each do |lease|
    puts "Leased batch rows: #{lease.row_count}"
  end
end

sel.release
batch.release
pool.trim_cache
```

### Validation and equality

```crystal
array = decode_from_somewhere # any Arrow::ColumnArray
array.validate!               # afterwards, reading it cannot leave its buffers
array.validate!(values: true) # also UTF-8, decimal precision, nulls in non-nullable children, ...

a = Arrow::Float64Array.from_values([1.0, Float64::NAN])
b = Arrow::Float64Array.from_values([0.0, 1.0, Float64::NAN]).slice(1, 2)
a.value_equal?(b)                   # => true
a.value_equal?(b, nan_equal: false) # => false, as in IEEE 754
```

NaN equals NaN by default, whatever its bits, so that an array always equals itself. `-0.0` equals `0.0`.

### 64-bit offsets

There is no separate array type for `LargeList` and `LargeListView`. `ListArray.from_large_offsets` and `ListViewArray.from_large` convert their offsets to 32 bits, which always works for a child that fits an array, and raise `ValidationError` otherwise. `Utf8`, `LargeUtf8`, `Binary`, and `LargeBinary` data becomes view arrays.

## Testing

```bash
crystal tool format --check src spec
crystal spec
crystal spec -Dexecution_context
crystal spec --release -Darrow_gc_stress # finds buffers used after they were garbage-collected
```

## License

MIT
