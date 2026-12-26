require "./spec_helper"

private alias DT = Arrow::DataType
private alias F = Arrow::Field

# Slices, retains, and releases `array`, checking that rows and nulls stay with their row.
# Releases `array` in the end.
private def check_array(array : Arrow::ColumnArray, nulls : Array(Bool)) : Nil
  array.length.should eq(nulls.size)
  array.validate!(values: true)
  array.null_count.should eq(nulls.count(true))
  nulls.each_with_index { |null, i| {array.null?(i), array.valid?(i)}.should eq({null, !null}) }
  bitmap = array.validity
  if bitmap
    nulls.each_with_index { |null, i| bitmap.null?(i).should eq(null) }
  else
    nulls.none?.should be_true
  end

  retained = array.retain
  array.release
  (0..nulls.size).each do |from|
    slice = retained.slice(from, nulls.size - from)
    slice.data_type.should eq(retained.data_type)
    slice.length.should eq(nulls.size - from)
    slice.null_count.should eq(nulls[from..].count(true))
    slice.validate!(values: true)
    inner = slice.slice(0, slice.length // 2)
    slice.release
    inner.length.times { |i| inner.null?(i).should eq(nulls[from + i]) }
    inner.release
  end
  expect_raises(Arrow::IndexOutOfBoundsError) { retained.slice(1, nulls.size) }
  expect_raises(Arrow::IndexOutOfBoundsError) { retained.slice(-1, 1) }
  retained.release
end

private def ints(array : Arrow::ColumnArray) : Array(Int64?)
  array.as(Arrow::Int64Array).to_a
end

private def rows(array) : Array(Array(Int64?)?)
  Array.new(array.length) do |i|
    array.list_slice?(i).try do |slice|
      values = ints(slice)
      slice.release
      values
    end
  end
end

describe "PrimitiveArray logical types" do
  it "holds dates, times, and narrow decimals as plain integers" do
    with_checked_pool do |pool|
      {
        DT.time32(Arrow::TimeUnit::Second), DT.time32, DT.decimal32(9, 2), DT.date32,
      }.each do |type|
        array = Arrow::Int32Array.from_nullable([1, nil, 86399], pool: pool, data_type: type)
        array.data_type.should eq(type)
        check_array(array, [false, true, false])
      end
      {
        DT.date64, DT.time64, DT.time64(Arrow::TimeUnit::Microsecond), DT.decimal64(18, 0), DT.timestamp, DT.duration,
      }.each do |type|
        array = Arrow::Int64Array.from_nullable([0_i64, nil, 86_400_000_i64], pool: pool, data_type: type)
        array.data_type.should eq(type)
        check_array(array, [false, true, false])
      end
    end
  end

  it "stores Float16 and Decimal256 values" do
    with_checked_pool do |pool|
      half = Arrow::Float16Array.from_nullable([Arrow::Float16.new(1.5), nil], pool: pool)
      half.data_type.should eq(DT.float16)
      half.values.to_slice.to_a[0, 2].should eq([0x00, 0x3E])
      half[0].try(&.to_f64).should eq(1.5)
      check_array(half, [false, true])

      builder = Arrow::PrimitiveArrayBuilder(Arrow::Int256).new(0, pool: pool, data_type: DT.decimal256(60, 3))
      builder.append_parsed("-123456789012345678901234567890123456789012345678.125")
      builder.append_null
      builder.append(Arrow::Int256.new(7))
      expect_raises(Arrow::CastError) { builder.append_parsed("0.0001") }
      wide = builder.finish
      wide.format_value(0).should eq("-123456789012345678901234567890123456789012345678.125")
      wide.format_value?(1).should be_nil
      wide.format_value(2).should eq("0.007")
      check_array(wide, [false, true, false])
    end
  end

  it "parses and formats Decimal32 and Decimal64" do
    with_checked_pool do |pool|
      small = Arrow::PrimitiveArrayBuilder(Int32).new(pool: pool, data_type: DT.decimal32(5, 2))
      small.append_parsed("-123.45")
      array = small.finish
      array[0].should eq(-12345)
      array.format_value(0).should eq("-123.45")
      array.release

      plain = Arrow::PrimitiveArrayBuilder(Int32).new(pool: pool)
      expect_raises(Arrow::TypeError) { plain.append_parsed("1") }
      plain.release
      numbers = Arrow::Int32Array.from_values([1], pool: pool)
      expect_raises(Arrow::TypeError) { numbers.format_value(0) }
      numbers.release
    end
  end
end

describe Arrow::FixedSizeBinaryArray do
  it "stores values without offsets, nulls as zeros" do
    with_checked_pool do |pool|
      array = Arrow::FixedSizeBinaryArray.from_nullable(["abc".to_slice, nil, "xyz".to_slice], 3, pool: pool)
      array.values.to_slice.to_a.should eq("abc\0\0\0xyz".bytes)
      array[2].should eq("xyz".to_slice)
      array[1].should be_nil
      array.equals_bytes?(0, "abc".to_slice).should be_true
      array.equals_bytes?(1, "\0\0\0".to_slice).should be_false
      expect_raises(ArgumentError) { Arrow::FixedSizeBinaryArray.from_values(["ab".to_slice], 3, pool: pool) }
      check_array(array, [false, true, false])

      check_array(Arrow::FixedSizeBinaryArray.from_values([Bytes.empty, Bytes.empty], 0, pool: pool), [false, false])
    end
  end
end

describe Arrow::FixedSizeListArray do
  it "gives null rows their share of elements" do
    with_checked_pool do |pool|
      builder = Arrow::FixedSizeListArrayBuilder.new(2, pool: pool)
      builder.append_list
      builder.append_null
      builder.append_list
      short = Arrow::Int64Array.from_values([1_i64, 2_i64], pool: pool)
      expect_raises(ArgumentError) { builder.finish(short) }
      short.release
      array = builder.finish(Arrow::Int64Array.from_nullable([1_i64, nil, 0_i64, 0_i64, 5_i64, 6_i64], pool: pool))
      array.data_type.should eq(DT.fixed_size_list(DT.int64, 2))
      array.value_range(2).should eq({4, 6})
      array.list_length(1).should eq(0)
      rows(array).should eq([[1, nil], nil, [5, 6]])
      tail = array.slice(1, 2)
      tail.value_range(1).should eq({2, 4})
      rows(tail).should eq([nil, [5, 6]])
      tail.release
      check_array(array, [false, true, false])

      # Lists of size zero have rows, but no elements.
      empty = Arrow::Int64Array.from_values([] of Int64, pool: pool)
      check_array(Arrow::FixedSizeListArray.new(empty, 0, 3), [false] * 3)
    end
  end
end

describe Arrow::ListViewArray do
  it "supports overlapping and out-of-order views" do
    with_checked_pool do |pool|
      builder = Arrow::ListViewArrayBuilder.new(0, pool: pool)
      builder.append_list(3)
      builder.append_view(1, 2)
      builder.append_null
      builder.append_view(0, 1)
      array = builder.finish(Arrow::Int64Array.from_values([10_i64, 20_i64, 30_i64], pool: pool))
      rows(array).should eq([[10, 20, 30], [20, 30], nil, [10]])

      offsets, elements = array.list_layout(pool)
      offsets.as_ptr(Int32).to_slice(5).to_a.should eq([0, 3, 5, 5, 6])
      elements.to_a.should eq([0, 1, 2, 1, 2, 0])
      offsets.release
      elements.release
      check_array(array, [false, false, true, false])
    end
  end

  it "narrows LargeListView offsets, and leaves the inputs alone if they do not fit" do
    with_checked_pool do |pool|
      values = Arrow::Int64Array.from_values([1_i64, 2_i64, 3_i64], pool: pool)
      offsets = Arrow::Int64Array.from_values([1_i64, 0_i64], pool: pool)
      sizes = Arrow::Int64Array.from_values([2_i64, 1_i64], pool: pool)
      array = Arrow::ListViewArray.from_large(offsets.values, sizes.values, values, 2, pool: pool)
      rows(array).should eq([[2, 3], [1]])
      array.release

      values = Arrow::Int64Array.from_values([1_i64], pool: pool)
      offsets = Arrow::Int64Array.from_values([1_i64 << 33], pool: pool)
      sizes = Arrow::Int64Array.from_values([0_i64], pool: pool)
      expect_raises(Arrow::ValidationError) do
        Arrow::ListViewArray.from_large(offsets.values, sizes.values, values, 1, pool: pool)
      end
      {values, offsets, sizes}.each(&.release)
    end
  end
end

describe Arrow::ListArray do
  it "accepts LargeList offsets that fit its child" do
    with_checked_pool do |pool|
      values = Arrow::Int64Array.from_values([1_i64, 2_i64, 3_i64], pool: pool)
      offsets = Arrow::Int64Array.from_values([9_i64, 0_i64, 2_i64, 3_i64], pool: pool)
      array = Arrow::ListArray.from_large_offsets(offsets.values, values, 2, offset: 1, pool: pool)
      rows(array).should eq([[1, 2], [3]])
      check_array(array, [false, false])

      [[0_i64, 1_i64 << 32], [-1_i64, 0_i64], [0_i64, 4_i64], [2_i64, 1_i64]].each do |bad|
        values = Arrow::Int64Array.from_values([1_i64, 2_i64, 3_i64], pool: pool)
        offsets = Arrow::Int64Array.from_values(bad, pool: pool)
        expect_raises(Arrow::ValidationError) { Arrow::ListArray.from_large_offsets(offsets.values, values, 1, pool: pool) }
        values.release
        offsets.release
      end
    end
  end
end

describe Arrow::UnionArray do
  it "reads rows of sparse and dense unions from the member they belong to" do
    with_checked_pool do |pool|
      {Arrow::UnionMode::Sparse, Arrow::UnionMode::Dense}.each do |mode|
        type = DT.union([F.new("i", DT.int64), F.new("s", DT.utf8)], mode, [5_i8, 2_i8])
        builder = Arrow::UnionArrayBuilder.new(type, 0, pool: pool)
        numbers = Arrow::PrimitiveArrayBuilder(Int64).new(pool: pool)
        strings = Arrow::Utf8ViewArrayBuilder.new(pool: pool)
        ["a", 7_i64, nil, "b"].each do |value|
          row = builder.append(value.is_a?(String) ? 2 : 5)
          if mode.sparse?
            numbers.append(0_i64) if numbers.length < row
            strings.append("") if strings.length < row
          end
          value.is_a?(String) ? strings.append(value) : numbers.append_nullable(value)
        end
        numbers.append(0_i64) if mode.sparse?
        expect_raises(ArgumentError) { builder.append(3) }
        array = builder.finish([numbers.finish, strings.finish] of Arrow::ColumnArray)

        array.mode.should eq(mode)
        array.data_type.should eq(type)
        array.type_ids_ptr.to_slice(4).to_a.should eq([2, 5, 5, 2])
        array.offsets_ptr?.try(&.to_slice(4).to_a).should eq(mode.dense? ? [0, 0, 1, 1] : nil)
        child, row = array.locate(3)
        child.as(Arrow::Utf8ViewArray)[row].should eq("b")
        array.child_index(1).should eq(0)
        array.child_of(2_i8).should be(array.children[1])
        expect_raises(Arrow::IndexOutOfBoundsError) { array.locate(4) }

        tail = array.slice(1, 3)
        child, row = tail.locate(0)
        child.as(Arrow::Int64Array)[row].should eq(7)
        tail.release
        check_array(array, [false, false, true, false])
      end
    end
  end

  it "rejects parts that do not match the type" do
    with_checked_pool do |pool|
      sparse = DT.union([F.new("i", DT.int64)])
      dense = DT.union([F.new("i", DT.int64)], Arrow::UnionMode::Dense)
      ids = Arrow::Int8Array.from_values([0_i8, 0_i8], pool: pool)
      child = Arrow::Int64Array.from_values([1_i64], pool: pool)
      children = [child] of Arrow::ColumnArray
      expect_raises(Arrow::ValidationError) { Arrow::UnionArray.new(ids.values, children, 2, sparse) }
      expect_raises(ArgumentError) { Arrow::UnionArray.new(ids.values, children, 1, dense) }
      expect_raises(ArgumentError) { Arrow::UnionArray.new(ids.values, children, 1, sparse, ids.values) }
      expect_raises(Arrow::SchemaError) { Arrow::UnionArray.new(ids.values, [] of Arrow::ColumnArray, 1, sparse) }
      expect_raises(Arrow::TypeError) { Arrow::UnionArray.new(ids.values, children, 1, DT.int64) }
      ids.release
      child.release
    end
  end
end

describe Arrow::RunEndEncodedArray do
  it "finds rows by run, also in slices" do
    with_checked_pool do |pool|
      {DT.int16, DT.int32, DT.int64}.each do |run_end_type|
        builder = Arrow::RunEndEncodedArrayBuilder.new(run_end_type, 0, pool: pool)
        builder.append_run(3)
        builder.append_run(1)
        builder.append_run(2)
        expect_raises(ArgumentError) { builder.append_run(0) }
        array = builder.finish(Arrow::Int64Array.from_nullable([10_i64, nil, 30_i64], pool: pool))
        array.data_type.should eq(DT.run_end_encoded(DT.int64, run_end_type))
        (0...6).map { |i| array.physical_index(i) }.should eq([0, 0, 0, 1, 2, 2])

        slice = array.slice(2, 3)
        slice.offset.should eq(2)
        runs = [] of {Int32, Int32, Int32}
        slice.each_run { |start, count, run| runs << {start, count, run} }
        runs.should eq([{0, 1, 0}, {1, 1, 1}, {2, 1, 2}])
        indices = slice.value_indices(pool)
        indices.to_a.should eq([0, 1, 2])
        indices.release
        slice.release
        check_array(array, [false, false, false, true, false, false])
      end
    end
  end

  it "raises when a run would end beyond the run end type" do
    with_checked_pool do |pool|
      builder = Arrow::RunEndEncodedArrayBuilder.new(DT.int16, 0, pool: pool)
      builder.append_run(32767)
      expect_raises(OverflowError) { builder.append_run(1) }
      builder.length.should eq(32767)
      builder.release
    end
  end
end

describe "arrays that are null without a bitmap of their own" do
  it "provides one, whatever their length" do
    with_checked_pool do |pool|
      nulls = Arrow::NullColumnArray.new(1000)
      nulls.validity.should_not be_nil
      nulls.validity.try(&.null_count).should eq(1000)
      nulls.validity.try(&.null?(999)).should be_true
      check_array(Arrow::NullColumnArray.new(10), [true] * 10)
      Arrow::NullColumnArray.new(0).null_count.should eq(0)

      check_array(Arrow::ConstantArray.new(Arrow::Int64Array.from_nullable([nil] of Int64?, pool: pool), 9), [true] * 9)
      check_array(Arrow::ConstantArray.new(Arrow::Int64Array.from_values([1_i64], pool: pool), 9), [false] * 9)
    end
  end
end

describe "Arrow.empty_array" do
  it "supports every new type, nested ones included" do
    inner = F.new("x", DT.decimal256(70, 80), nullable: false)
    types = [
      DT.float16, DT.date64, DT.time32, DT.time64, DT.decimal32(9, -3), DT.decimal64(1, 0), inner.data_type,
      DT.fixed_size_binary(16), DT.fixed_size_list(inner, 3), DT.list_view(inner), DT.run_end_encoded(DT.utf8, DT.int16),
      DT.union([inner, F.new("y", DT.fixed_size_binary(0))]), DT.union([inner], Arrow::UnionMode::Dense, [9_i8]),
    ]
    types << DT.struct_type(types.map_with_index { |type, i| F.new("f#{i}", type, nullable: i.odd?) })
    types << DT.map(F.new("k", DT.date64), F.new("v", types.last, nullable: false))
    types << DT.list(F.new("element", types.last, nullable: false))
    with_checked_pool do |pool|
      types.each do |type|
        array = Arrow.empty_array(type, pool)
        array.data_type.should eq(type)
        array.validate!(values: true)
        array.slice(0, 0).tap(&.release).length.should eq(0)
        array.release
      end
    end
  end
end

describe "ColumnArray#with_data_type" do
  it "renames nested fields without copying" do
    with_checked_pool do |pool|
      lists = Arrow::ListArray.from_int64_lists([[1_i64], nil, [2_i64, 3_i64]], pool: pool)
      map = Arrow::MapArray.new(
        lists.offsets.retain,
        Arrow::StructArray.new(["key", "value"], [lists.values.retain, lists.values.retain] of Arrow::ColumnArray), 3
      )
      parent = Arrow::StructArray.new(["l", "m"], [lists, map] of Arrow::ColumnArray)
      element = F.new("element", DT.int64, nullable: false, metadata: {"id" => "1"})
      target = DT.struct_type([
        F.new("a", DT.list(element), nullable: false), F.new("b", DT.map(F.new("k", DT.int64, false), element)),
      ])
      renamed = parent.with_data_type(target).as(Arrow::StructArray)
      renamed.data_type.equals_with_metadata?(target).should be_true
      renamed.child("a").data_type.should eq(DT.list(element))
      renamed.child("b").as(Arrow::MapArray).entries.field_names.should eq(["k", "element"])
      renamed.value_equal?(parent).should be_false
      renamed.value_equal?(parent, ignore_labels: true).should be_true
      expect_raises(Arrow::ValidationError) { renamed.validate!(values: true) } # row 1 of "a" is null
      expect_raises(Arrow::TypeError) { parent.with_data_type(DT.struct_type([F.new("a", DT.int64)])) }
      renamed.release
      parent.release
    end
  end
end

describe "builders after a failed append" do
  it "does not keep the value of a failed BooleanArrayBuilder#append" do
    pool = Arrow::MemoryPool.new(limit_bytes: 4096_i64, max_cache_bytes: 0_i64)
    builder = Arrow::BooleanArrayBuilder.new(1024, pool: pool)
    builder.append_null
    1023.times { builder.append(true) }
    # Enough for the values to grow to 2048 bits, but not for the validity bitmap as well.
    ballast = Arrow::MemoryReservation.new(pool)
    ballast.grow(4096_i64 - pool.used_bytes - 256)
    expect_raises(Arrow::MemoryLimitError) { builder.append(true) }
    builder.length.should eq(1024)
    ballast.release
    builder.append(false)
    array = builder.finish
    array[1024].should be_false
    array.release
    pool.live_allocations.should eq(0)
  end

  it "are left as they were, so that the append can be repeated" do
    limit = 1_i64 << 20
    # Every amount of free memory makes other allocations of the builders fail.
    (0..30).each do |step|
      blocked = 0
      pool = Arrow::MemoryPool.new(limit_bytes: limit, max_cache_bytes: 0_i64)
      ballast = Arrow::MemoryReservation.new(pool)
      ballast.grow(limit)
      attempt = ->(append : Proc(Nil)) do
        begin
          append.call
        rescue Arrow::MemoryLimitError
          blocked += 1
          ballast.release
          append.call
          ballast = Arrow::MemoryReservation.new(pool)
          ballast.grow(Math.max(0_i64, limit - pool.used_bytes - 128 * step))
        end
      end
      begin
        expected = Array(Int64?).new(300) { |i| i % 5 == 3 ? nil : i.to_i64 }
        decimals = Arrow::Decimal128ArrayBuilder.new(38, 0, 0, pool: pool)
        intervals = Arrow::IntervalArrayBuilder.new(Arrow::IntervalUnit::DayTime, 0, pool: pool)
        flags = Arrow::BooleanArrayBuilder.new(0, pool: pool)
        blobs = Arrow::FixedSizeBinaryArrayBuilder.new(8, 0, pool: pool)
        views = Arrow::ListViewArrayBuilder.new(0, pool: pool)
        expected.each do |value|
          attempt.call(-> { value ? decimals.append(value.to_i128) : decimals.append_null })
          attempt.call(-> { value ? intervals.append_day_time(Arrow::IntervalDayTime.new(value.to_i32, 0)) : intervals.append_null })
          attempt.call(-> { value ? flags.append(value.even?) : flags.append_null })
          attempt.call(-> { value ? blobs.append(value.to_s.rjust(8).to_slice) : blobs.append_null })
          attempt.call(-> { value ? views.append_list(1) : views.append_null })
        end
        ballast.release
        arrays = {decimals.finish, intervals.finish, flags.finish, blobs.finish}
        arrays[0].to_a.should eq(expected.map(&.try(&.to_i128)))
        arrays[1].to_a.map(&.try(&.days)).should eq(expected)
        arrays[2].to_a.should eq(expected.map(&.try(&.even?)))
        arrays[3].to_a.map(&.try { |bytes| String.new(bytes).to_i64 }).should eq(expected)
        elements = Arrow::Int64Array.from_values(expected.compact, pool: pool)
        lists = views.finish(elements)
        rows(lists).should eq(expected.map { |value| value ? [value] : nil })
        arrays.each(&.release)
        lists.release
        blocked.should be > 5
        pool.live_allocations.should eq(0)
      ensure
        pool.trim_cache
      end
    end
  end
end
