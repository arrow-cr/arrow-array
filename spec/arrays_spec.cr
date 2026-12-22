require "./spec_helper"

private class ArrayBatchStream
  include Arrow::BatchStream

  getter schema : Arrow::Schema
  @batches : Array(Arrow::RecordBatch)
  @idx : Int32 = 0

  def initialize(@schema : Arrow::Schema, @batches : Array(Arrow::RecordBatch))
  end

  def next_batch : Arrow::RecordBatch?
    return nil if @idx >= @batches.size
    b = @batches[@idx]
    @idx += 1
    b
  end
end

describe "Arrow Arrays & RecordBatch" do
  it "builds, slices, and releases PrimitiveArray(Int64) with and without nulls" do
    with_checked_pool do |pool|
      arr = Arrow::Int64Array.from_nullable([10_i64, nil, 30_i64, 40_i64, nil], pool: pool)
      arr.length.should eq(5)
      arr.null_count.should eq(2)
      arr.to_a.should eq([10_i64, nil, 30_i64, 40_i64, nil])

      sub = arr.slice(1, 3)
      sub.to_a.should eq([nil, 30_i64, 40_i64])
      sub.null_count.should eq(1)

      sub.release
      arr.release
    end
  end

  it "stores inline and out-of-line strings in Utf8ViewArray with zero-copy slicing" do
    with_checked_pool do |pool|
      input = [
        "",
        "us-east",
        "123456789012",
        nil,
        "this-is-a-long-out-of-line-string-payload",
        "this-is-another-long-string-sharing-prefix",
      ]
      arr = Arrow::Utf8ViewArray.from_nullable(input, pool: pool)
      arr.length.should eq(6)
      arr.null_count.should eq(1)
      arr.data_buffers.size.should eq(1)
      arr.to_a.should eq(input)

      arr.views_ptr[1].inline?.should be_true
      arr.views_ptr[2].inline?.should be_true
      arr.views_ptr[4].inline?.should be_false

      arr.equals_bytes?(1, "us-east".to_slice).should be_true
      arr.equals_bytes?(4, "this-is-a-long-out-of-line-string-payload".to_slice).should be_true
      arr.equals_bytes?(4, "this-is-another-long-string-sharing-prefix".to_slice).should be_false

      sub = arr.slice(2, 4)
      sub.to_a.should eq(input[2, 4])

      sub.release
      arr.release
    end
  end

  it "builds, slices, and releases BinaryViewArray, Decimal128Array, IntervalArray, BooleanArrayBuilder, and NullColumnArray" do
    with_checked_pool do |pool|
      builder = Arrow::BinaryViewArrayBuilder.new(4, pool: pool)
      builder.append(Bytes.empty)
      builder.append(Bytes[0, 1, 2, 255])
      builder.append_null
      long_payload = Bytes.new(32) { |i| (i * 7 + 3).to_u8 }
      builder.append(long_payload)
      bin = builder.finish
      bin.length.should eq(4)
      bin.null_count.should eq(1)
      bin[0].should eq(Bytes.empty)
      bin[1].should eq(Bytes[0, 1, 2, 255])
      bin[2].should be_nil
      bin[3].should eq(long_payload)
      bin_sub = bin.slice(1, 3)
      bin_sub.to_a.should eq([Bytes[0, 1, 2, 255], nil, long_payload])
      bin_sub.release
      bin.release

      Arrow::Decimal128Array.parse("123.45", 10, 2).should eq(12345_i128)
      Arrow::Decimal128Array.parse("-0.05", 10, 2).should eq(-5_i128)
      Arrow::Decimal128Array.parse("1200", 10, -2).should eq(12_i128)
      expect_raises(Arrow::CastError) { Arrow::Decimal128Array.parse("123.456", 10, 2) }
      expect_raises(Arrow::CastError) { Arrow::Decimal128Array.parse("1000", 3, 0) }
      expect_raises(ArgumentError) { Arrow::Decimal128Array.parse("abc", 10, 2) }

      db = Arrow::Decimal128ArrayBuilder.new(18, 2, pool: pool)
      db.append_parsed("123.45")
      db.append_parsed("-0.05")
      db.append_null
      db.append(0_i128)
      dec = db.finish
      dec.format_value(0).should eq("123.45")
      dec.format_value(1).should eq("-0.05")
      dec.format_value?(2).should be_nil
      dec.format_value(3).should eq("0.00")
      dec_sub = dec.slice(1, 2)
      dec_sub.to_a.should eq([-5_i128, nil])
      dec_sub.release
      dec.release

      bb = Arrow::BooleanArrayBuilder.new(2, pool: pool)
      100.times { |i| i % 5 == 0 ? bb.append_null : bb.append(i.even?) }
      bools = bb.finish
      bools.length.should eq(100)
      bools.null_count.should eq(20)
      bools[0].should be_nil
      bools[1].should eq(false)
      bools[2].should eq(true)
      bools.release

      sizeof(Arrow::IntervalDayTime).should eq(8)
      sizeof(Arrow::IntervalMonthDayNano).should eq(16)
      ib = Arrow::IntervalArrayBuilder.new(Arrow::IntervalUnit::MonthDayNano, pool: pool)
      v1 = Arrow::IntervalMonthDayNano.new(1, 10, 123456_i64)
      v2 = Arrow::IntervalMonthDayNano.new(-1, -2, -50_i64)
      ib.append_month_day_nano(v1)
      ib.append_null
      ib.append_month_day_nano(v2)
      iv = ib.finish
      iv.to_a.should eq([v1, nil, v2])
      iv.release

      na = Arrow::NullColumnArray.new(5)
      na.length.should eq(5)
      na.null_count.should eq(5)
      na.to_a.should eq([nil, nil, nil, nil, nil])
      na_sub = na.slice(1, 3)
      na_sub.length.should eq(3)
      na_sub.release
      na.release
    end
  end

  it "supports zero-copy projection, slicing, SelectionVector composition, and BatchStream" do
    with_checked_pool do |pool|
      schema = Arrow::Schema.new([
        Arrow::Field.new("id", Arrow::DataType.int64, nullable: false, qualifier: "orders"),
        Arrow::Field.new("region", Arrow::DataType.utf8_view, nullable: true, qualifier: "orders"),
        Arrow::Field.new("price", Arrow::DataType.float64, nullable: false, qualifier: "orders"),
      ])

      ids = Arrow::Int64Array.from_values([1_i64, 2_i64, 3_i64, 4_i64, 5_i64], pool: pool)
      regions = Arrow::Utf8ViewArray.from_nullable(["east", "west", "east", "north", "east"], pool: pool)
      prices = Arrow::Float64Array.from_values([10.0, 25.0, 50.0, 15.0, 80.0], pool: pool)

      batch = Arrow::RecordBatch.new(schema, [ids, regions, prices] of Arrow::ColumnArray)
      batch.row_count.should eq(5)
      batch.schema[0].qualified_name.should eq("orders.id")

      sel1 = Arrow::SelectionVector.from_indices([0_u32, 2_u32, 4_u32], pool: pool)
      filtered1 = batch.with_selection(sel1, pool)
      filtered1.row_count.should eq(3)
      filtered1.physical_row_count.should eq(5)

      sel2 = Arrow::SelectionVector.from_indices([1_u32, 2_u32], pool: pool)
      filtered2 = filtered1.with_selection(sel2, pool)
      filtered2.row_count.should eq(2)
      filtered2.selection.not_nil!.to_a.should eq([2_u32, 4_u32])

      projected = filtered2.project([0, 2])
      projected.column_count.should eq(2)
      projected.row_count.should eq(2)

      sliced = batch.slice(1, 2)
      sliced["id"].as(Arrow::Int64Array).to_a.should eq([2_i64, 3_i64])

      stream = ArrayBatchStream.new(schema, [sliced.retain])
      stream.schema.should eq(schema)
      got = stream.next_batch.not_nil!
      got.row_count.should eq(2)
      got.release
      stream.next_batch.should be_nil
      stream.close

      sliced.release
      projected.release
      filtered2.release
      sel2.release
      filtered1.release
      sel1.release
      batch.release
    end
  end

  it "constructs empty arrays for every Arrow::DataType via Arrow.empty_array" do
    with_checked_pool do |pool|
      all_types = [
        Arrow::DataType.null,
        Arrow::DataType.boolean,
        Arrow::DataType.int8,
        Arrow::DataType.int16,
        Arrow::DataType.int32,
        Arrow::DataType.int64,
        Arrow::DataType.uint8,
        Arrow::DataType.uint16,
        Arrow::DataType.uint32,
        Arrow::DataType.uint64,
        Arrow::DataType.float32,
        Arrow::DataType.float64,
        Arrow::DataType.utf8_view,
        Arrow::DataType.binary_view,
        Arrow::DataType.date32,
        Arrow::DataType.timestamp(Arrow::TimeUnit::Millisecond, "UTC"),
        Arrow::DataType.duration(Arrow::TimeUnit::Microsecond),
        Arrow::DataType.decimal128(18, 4),
        Arrow::DataType.interval(Arrow::IntervalUnit::YearMonth),
        Arrow::DataType.interval(Arrow::IntervalUnit::DayTime),
        Arrow::DataType.interval(Arrow::IntervalUnit::MonthDayNano),
        Arrow::DataType.list(Arrow::DataType.int64),
        Arrow::DataType.struct_type([{"a", Arrow::DataType.int32}, {"b", Arrow::DataType.utf8_view}]),
        Arrow::DataType.map(Arrow::DataType.utf8_view, Arrow::DataType.decimal128(10, 2)),
        Arrow::DataType.dictionary(Arrow::DataType.int32, Arrow::DataType.utf8_view),
      ]

      all_types.each do |dt|
        arr = Arrow.empty_array(dt, pool)
        arr.data_type.should eq(dt)
        arr.length.should eq(0)
        arr.empty?.should be_true
        arr.release
      end
    end
  end

  it "releases partial allocations on MemoryLimitError without leaking across array builders" do
    with_checked_pool(limit_bytes: 128_i64) do |pool|
      expect_raises(Arrow::MemoryLimitError) do
        Arrow::Int64Array.from_nullable(Array(Int64?).new(16) { |i| i == 5 ? nil : i.to_i64 }, pool: pool)
      end
    end

    with_checked_pool(limit_bytes: 64_i64) do |pool|
      expect_raises(Arrow::MemoryLimitError) do
        Arrow::BooleanArray.from_nullable([true, false, nil, true] of Bool?, pool: pool)
      end
    end

    with_checked_pool(limit_bytes: 128_i64) do |pool|
      expect_raises(Arrow::MemoryLimitError) do
        Arrow::Utf8ViewArray.from_nullable(
          ["short", "this-is-a-very-long-out-of-line-string-that-triggers-block-allocation", nil],
          pool: pool
        )
      end
    end
  end

  it "validates StringView bounds, null-safe equals_bytes?, and raw_equals_bytes?" do
    with_checked_pool do |pool|
      sizeof(Arrow::StringView).should eq(16)
      dummy = Bytes[1_u8, 2_u8, 3_u8, 4_u8]
      expect_raises(ArgumentError) { Arrow::StringView.make_inline(dummy.to_unsafe, -1) }
      expect_raises(ArgumentError) { Arrow::StringView.make_inline(dummy.to_unsafe, 13) }
      expect_raises(ArgumentError) { Arrow::StringView.make_outline(dummy.to_unsafe, 3, 0, 0) }

      ub = Arrow::Utf8ViewArrayBuilder.new(4, pool: pool)
      expect_raises(ArgumentError) { ub.append_with_bytes(-1) { |_| } }
      ub.append("")
      ub.append_null
      ub.append("a-very-long-out-of-line-string-payload")
      arr = ub.finish

      # NULL slot has length 0 in its StringView, so equals_bytes? MUST return false for ""!
      arr.equals_bytes?(0, "".to_slice).should be_true
      arr.equals_bytes?(1, "".to_slice).should be_false
      arr.equals_bytes?(2, "a-very-long-out-of-line-string-payload".to_slice).should be_true
      arr.raw_equals_bytes?(2, "a-very-long-out-of-line-string-payload".to_slice).should be_true
      arr.raw_equals_bytes?(2, "a-very-long-out-of-line-string-DIFFER!".to_slice).should be_false
      arr.release

      bb = Arrow::BinaryViewArrayBuilder.new(4, pool: pool)
      bb.append(Bytes.empty)
      bb.append_null
      bb.append("long-binary-payload-exceeding-12-bytes".to_slice)
      bin = bb.finish
      bin.equals_bytes?(0, Bytes.empty).should be_true
      bin.equals_bytes?(1, Bytes.empty).should be_false
      bin.equals_bytes?(2, "long-binary-payload-exceeding-12-bytes".to_slice).should be_true
      bin.release
    end
  end

  it "computes zero-alloc BooleanArray#true_count and CTZ SelectionVector.from_boolean_array for nullable & sliced masks" do
    with_checked_pool do |pool|
      items = Array(Bool?).new(250) do |i|
        if i % 7 == 0
          nil
        else
          i % 3 == 0
        end
      end
      ba = Arrow::BooleanArray.from_nullable(items, pool: pool)

      # Zero extra bytes allocated during true_count
      peak_before = pool.peak_bytes
      used_before = pool.used_bytes
      ba.true_count.should eq(items.count(true))
      pool.peak_bytes.should eq(peak_before)
      pool.used_bytes.should eq(used_before)

      sv = Arrow::SelectionVector.from_boolean_array(ba, pool: pool)
      expected = [] of UInt32
      items.each_with_index { |v, i| expected << i.to_u32 if v == true }
      sv.to_slice.to_a.should eq(expected)
      sv.release

      # Sliced unaligned nullable mask
      sliced = ba.slice(5, 190)
      expected_slice = items[5, 190]
      sliced.true_count.should eq(expected_slice.count(true))

      sv_slice = Arrow::SelectionVector.from_boolean_array(sliced, pool: pool)
      expected_idx = [] of UInt32
      expected_slice.each_with_index { |v, i| expected_idx << i.to_u32 if v == true }
      sv_slice.to_slice.to_a.should eq(expected_idx)
      sv_slice.release

      # SelectionVector#compose bounds check
      outer = Arrow::SelectionVector.from_indices([10_u32, 20_u32], pool: pool)
      bad_inner = Arrow::SelectionVector.from_indices([0_u32, 5_u32], pool: pool)
      expect_raises(Arrow::IndexOutOfBoundsError) { outer.compose(bad_inner, pool) }
      bad_inner.release
      outer.release

      sliced.release
      ba.release
    end
  end

  it "folds whole days in IntervalArrayBuilder DayTime for intervals > 25 days and exposes to_slice" do
    with_checked_pool do |pool|
      # 30 days + 500ms in nanoseconds (~2.592e9 ms > Int32::MAX)
      big_ns = 30_i64 * 86_400_000_000_000_i64 + 500_000_000_i64
      neg_ns = -(40_i64 * 86_400_000_000_000_i64 + 250_000_000_i64)

      ib = Arrow::IntervalArrayBuilder.new(Arrow::IntervalUnit::DayTime, pool: pool)
      ib.append(Arrow::IntervalMonthDayNano.new(0, 2, big_ns))
      ib.append(Arrow::IntervalMonthDayNano.new(0, -1, neg_ns))
      arr = ib.finish
      arr.day_time_at(0).should eq(Arrow::IntervalDayTime.new(32, 500))
      arr.day_time_at(1).should eq(Arrow::IntervalDayTime.new(-41, -250))
      arr.release

      pa = Arrow::Int64Array.from_values([10_i64, 20_i64, 30_i64], pool: pool)
      pa.to_slice.to_a.should eq([10_i64, 20_i64, 30_i64])
      pa.release

      da = Arrow::Decimal128Array.from_values([12345_i128, -5_i128], 10, 2, pool: pool)
      da.to_slice.to_a.should eq([12345_i128, -5_i128])
      da.format_value(0).should eq("123.45")
      da.format_value(1).should eq("-0.05")
      da.release

      # RecordBatch negative index guards
      schema = Arrow::Schema.new([Arrow::Field.new("a", Arrow::DataType.int64, nullable: false)])
      col = Arrow::Int64Array.from_values([1_i64], pool: pool)
      batch = Arrow::RecordBatch.new(schema, [col] of Arrow::ColumnArray)
      expect_raises(Arrow::IndexOutOfBoundsError) { batch[-1] }
      expect_raises(Arrow::IndexOutOfBoundsError) { batch.project_with_schema([-1], schema) }
      batch.release
    end
  end
end
