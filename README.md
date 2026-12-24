# arrow-array

Off-GC Apache Arrow columnar arrays, builders, `RecordBatch`, late-materialization `SelectionVector`, streaming `BatchStream`, and zero-leak `DictionaryEncoder` for Crystal.

## Features

- **Flat Columnar Arrays & Builders:**
  - `Arrow::PrimitiveArray(T)` & `PrimitiveArrayBuilder(T)` with typed aliases (`Int8Array`, `Int16Array`, `Int32Array`, `Int64Array`, `UInt8Array`, `UInt16Array`, `UInt32Array`, `UInt64Array`, `Float32Array`, `Float64Array`) and temporal types (`Date32`, `Timestamp`, `Duration`).
  - `Arrow::BooleanArray` & `BooleanArrayBuilder` (bit-packed with word-accelerated `true_count`).
  - `Arrow::Utf8ViewArray` / `Arrow::BinaryViewArray` & builders (German-style 16-byte `StringView` inline <= 12 bytes + 4-byte prefix).
  - `Arrow::Decimal128Array` & `Decimal128ArrayBuilder` (fixed 16-byte `Int128` decimals with zero-allocation parsing & formatting).
  - `Arrow::IntervalArray` & `IntervalArrayBuilder` (`YearMonth`, `IntervalDayTime`, `IntervalMonthDayNano`).
  - `Arrow::NullColumnArray` (zero-allocation all-null column) and `Arrow::ConstantArray` (O(1)-memory broadcast literal).
- **Nested & Encoded Arrays:** `Arrow::ListArray` / `ListArrayBuilder`, `Arrow::StructArray` / `StructArrayBuilder`, `Arrow::MapArray` / `MapArrayBuilder`, and `Arrow::DictionaryArray`.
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

## Testing

```bash
crystal tool format --check src spec
crystal spec
crystal spec -Dexecution_context
```

## License

MIT
