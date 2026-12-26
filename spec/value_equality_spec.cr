require "./spec_helper"

private alias DT = Arrow::DataType
private alias F = Arrow::Field

private def equal?(a : Arrow::ColumnArray, b : Arrow::ColumnArray, **options) : Bool
  forward = a.value_equal?(b, **options)
  b.value_equal?(a, **options).should eq(forward)
  forward
end

private def int64s(values : Array(Int64?), pool) : Arrow::Int64Array
  Arrow::Int64Array.from_nullable(values, pool: pool)
end

describe "ColumnArray#value_equal?" do
  it "ignores slice offsets and the values under nulls" do
    with_checked_pool do |pool|
      a = int64s([1_i64, nil, 3_i64], pool)
      longer = int64s([9_i64, 1_i64, nil, 3_i64, nil], pool)
      b = longer.slice(1, 3)
      equal?(a, b).should be_true
      (a == b).should be_false
      a.value_equal?(a).should be_true

      # Same nulls, other garbage below them.
      validity = Arrow::ValidityBitmap.from_bools([true, false, true], pool: pool)
      garbage = Arrow::Int64Array.from_values([1_i64, 77_i64, 3_i64], pool: pool)
      c = Arrow::Int64Array.new(garbage.values.retain, 3, validity)
      equal?(a, c).should be_true

      equal?(a, garbage).should be_false
      equal?(a, longer).should be_false
      other = int64s([1_i64, nil, 4_i64], pool)
      equal?(a, other).should be_false
      {a, b, c, garbage, longer, other}.each(&.release)
    end
  end

  it "tells types apart even if they are stored alike" do
    with_checked_pool do |pool|
      plain = Arrow::Int32Array.from_values([1], pool: pool)
      date = Arrow::Int32Array.from_values([1], pool: pool, data_type: DT.date32)
      equal?(plain, date).should be_false
      equal?(plain, date, ignore_labels: true).should be_false
      {plain, date}.each(&.release)
    end
  end

  it "treats NaN as equal to NaN unless asked not to, and the zeros as equal" do
    with_checked_pool do |pool|
      a = Arrow::Float64Array.from_values([Float64::NAN, 0.0], pool: pool)
      b = Arrow::Float64Array.from_values([-Float64::NAN, -0.0], pool: pool)
      equal?(a, b).should be_true
      equal?(a, b, nan_equal: false).should be_false
      a.value_equal?(a, nan_equal: false).should be_false
      list = Arrow::FixedSizeListArray.new(a, 2, 1)
      other = Arrow::FixedSizeListArray.new(b, 2, 1)
      equal?(list, other).should be_true
      equal?(list, other, nan_equal: false).should be_false
      {list, other}.each(&.release)

      half = Arrow::Float16Array.from_values([Arrow::Float16.new(Float64::NAN)], pool: pool)
      equal?(half, half).should be_true
      half.release
    end
  end

  it "compares strings, whether inline or in different data buffers" do
    with_checked_pool do |pool|
      a = Arrow::Utf8ViewArray.from_nullable(["short", nil, "long enough to be outside", ""], pool: pool)
      longer = Arrow::Utf8ViewArray.from_nullable(["another long string here", "short", nil, "long enough to be outside", ""], pool: pool)
      b = longer.slice(1, 4)
      c = Arrow::Utf8ViewArray.from_nullable(["short", nil, "long enough to be outsidE", ""], pool: pool)
      equal?(a, b).should be_true
      equal?(a, c).should be_false
      {a, b, c, longer}.each(&.release)
    end
  end

  it "compares lists, list views, maps, and structs by their elements" do
    with_checked_pool do |pool|
      a = Arrow::ListArray.from_int64_lists([[1_i64, 2_i64], nil, [] of Int64, [3_i64]], pool: pool)
      longer = Arrow::ListArray.from_int64_lists([[7_i64], [1_i64, 2_i64], nil, [] of Int64, [3_i64]], pool: pool)
      b = longer.slice(1, 4)
      moved = Arrow::ListArray.from_int64_lists([[1_i64], nil, [2_i64], [3_i64]], pool: pool)
      equal?(a, b).should be_true
      equal?(a, moved).should be_false

      # [3], [1, 2] in either layout of the elements
      x = Arrow::ListViewArrayBuilder.new(pool: pool)
      x.append_view(2, 1)
      x.append_view(0, 2)
      y = Arrow::ListViewArrayBuilder.new(pool: pool)
      y.append_view(0, 1)
      y.append_view(1, 2)
      views = x.finish(int64s([1_i64, 2_i64, 3_i64], pool))
      same = y.finish(int64s([3_i64, 1_i64, 2_i64], pool))
      equal?(views, same).should be_true

      maps = {a, longer}.map do |source|
        entries = Arrow::StructArray.new(["key", "value"], [source.values.retain, source.values.retain] of Arrow::ColumnArray)
        Arrow::MapArray.new(source.offsets.retain, entries, source.length)
      end
      tail = maps[1].slice(3, 2)
      head = maps[0].slice(2, 2)
      equal?(head, tail).should be_true
      equal?(maps[0], maps[1]).should be_false

      parent = Arrow::StructArray.new(["a"], [a.retain] of Arrow::ColumnArray)
      sliced = Arrow::StructArray.new(["a"], [longer.retain] of Arrow::ColumnArray).tap { |array| b.release; b = array.slice(1, 4); array.release }
      equal?(parent, b).should be_true
      {a, b, longer, moved, views, same, maps[0], maps[1], head, tail, parent}.each(&.release)
      sliced.should_not be_nil
    end
  end

  it "looks through dictionaries, runs, constants, and unions" do
    with_checked_pool do |pool|
      ab = Arrow::Utf8ViewArray.from_values(["a", "b"], pool: pool)
      ba = Arrow::Utf8ViewArray.from_nullable(["b", "a", nil], pool: pool)
      a = Arrow::DictionaryArray.new(Arrow::Int32Array.from_nullable([0, 1, nil, nil], pool: pool), ab)
      b = Arrow::DictionaryArray.new(Arrow::Int32Array.from_nullable([1, 0, 2, nil], pool: pool), ba)
      c = Arrow::DictionaryArray.new(Arrow::Int32Array.from_nullable([1, 1, 2, nil], pool: pool), ba.retain)
      equal?(a, b).should be_true
      equal?(a, c).should be_false

      split = Arrow::RunEndEncodedArray.new(Arrow::Int32Array.from_values([1, 3, 4], pool: pool), int64s([5_i64, 5_i64, nil], pool), 4)
      joined = Arrow::RunEndEncodedArray.new(Arrow::Int32Array.from_values([4, 5, 9], pool: pool), int64s([5_i64, nil, 6_i64], pool), 4, 1)
      other = Arrow::RunEndEncodedArray.new(Arrow::Int32Array.from_values([4], pool: pool), int64s([5_i64], pool), 4)
      equal?(split, joined).should be_true
      equal?(split, other).should be_false

      constant = Arrow::ConstantArray.new(int64s([5_i64], pool), 2)
      again = Arrow::ConstantArray.new(int64s([5_i64], pool), 2)
      flat = int64s([5_i64, 5_i64], pool)
      mixed = int64s([5_i64, nil], pool)
      equal?(constant, again).should be_true
      equal?(constant, flat).should be_true
      equal?(constant, mixed).should be_false

      type = DT.union([F.new("a", DT.int64), F.new("b", DT.int64)], Arrow::UnionMode::Dense)
      unions = [{[0, 1], [0, 0]}, {[0, 1], [1, 0]}, {[1, 0], [0, 0]}].map do |ids, offsets|
        id_array = Arrow::Int8Array.from_values(ids.map(&.to_i8), pool: pool)
        offset_array = Arrow::Int32Array.from_values(offsets, pool: pool)
        members = [int64s([5_i64, 5_i64], pool), int64s([5_i64, 5_i64], pool)] of Arrow::ColumnArray
        Arrow::UnionArray.new(id_array.values, members, 2, type, offset_array.values)
      end
      equal?(unions[0], unions[1]).should be_true  # another element, but the same value
      equal?(unions[0], unions[2]).should be_false # the same values, but of other members
      {a, b, c, split, joined, other, constant, again, flat, mixed}.each(&.release)
      unions.each(&.release)
    end
  end
end

describe "RecordBatch#value_equal?" do
  it "compares logical rows, applying selections and including changelog operations" do
    with_checked_pool do |pool|
      schema = Arrow::Schema.new([F.new("a", DT.int64), F.new("b", DT.utf8)])
      build = ->(numbers : Array(Int64), ops : Array(Int8)?) do
        strings = Arrow::Utf8ViewArray.from_values(numbers.map(&.to_s), pool: pool)
        Arrow::RecordBatch.new(
          schema, [Arrow::Int64Array.from_values(numbers, pool: pool), strings] of Arrow::ColumnArray,
          ops: ops.try { |codes| Arrow::Int8Array.from_values(codes, pool: pool) }
        )
      end
      full = build.call([0_i64, 1_i64, 2_i64, 3_i64, 9_i64], nil)
      selection = Arrow::SelectionVector.from_indices([1_u32, 2_u32, 4_u32], pool: pool)
      filtered = full.with_selection(selection, pool)
      compact = build.call([1_i64, 2_i64, 9_i64], nil)
      swapped = build.call([2_i64, 1_i64, 9_i64], nil)
      filtered.value_equal?(compact).should be_true
      compact.value_equal?(filtered).should be_true
      filtered.value_equal?(filtered).should be_true
      filtered.value_equal?(swapped).should be_false
      full.value_equal?(compact).should be_false
      (filtered == compact).should be_false

      inserts = build.call([1_i64], [1_i8])
      deletes = build.call([1_i64], [2_i8])
      plain = build.call([1_i64], nil)
      inserts.value_equal?(inserts).should be_true
      inserts.value_equal?(deletes).should be_false
      inserts.value_equal?(plain).should be_false

      renamed = Arrow::RecordBatch.new(
        Arrow::Schema.new([F.new("x", DT.int64), F.new("b", DT.utf8)]), plain.columns.map { |column| column.retain.as(Arrow::ColumnArray) }
      )
      renamed.value_equal?(plain).should be_false
      renamed.value_equal?(plain, ignore_labels: true).should be_true
      {full, selection, filtered, compact, swapped, inserts, deletes, plain, renamed}.each(&.release)
    end
  end
end
