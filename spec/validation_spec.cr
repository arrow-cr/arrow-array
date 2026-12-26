require "./spec_helper"

private alias DT = Arrow::DataType
private alias F = Arrow::Field

private def ints(values : Array(Int32), pool) : Arrow::Int32Array
  Arrow::Int32Array.from_values(values, pool: pool)
end

private def int64s(values : Array(Int64?), pool) : Arrow::Int64Array
  Arrow::Int64Array.from_nullable(values, pool: pool)
end

private def expect_invalid(array : Arrow::ColumnArray, message : Regex, values : Bool = false) : Nil
  array.validate! if values # only the values are wrong
  expect_raises(Arrow::ValidationError, message) { array.validate!(values: values) }
  # The parent must notice as well.
  parent = Arrow::StructArray.new(["f"], [array] of Arrow::ColumnArray)
  expect_raises(Arrow::ValidationError, message) { parent.validate!(values: values) }
  parent.release
end

describe "O(1) checks in constructors" do
  it "reject list offsets that do not fit the child" do
    with_checked_pool do |pool|
      child = int64s([1_i64, 2_i64], pool)
      entries = Arrow::StructArray.new(["key", "value"], [child.retain, child.retain] of Arrow::ColumnArray)
      [[-1, 2], [0, 3], [2, 1]].each do |bad|
        offsets = ints(bad, pool)
        expect_raises(Arrow::ValidationError) { Arrow::ListArray.new(offsets.values, child, 1) }
        expect_raises(Arrow::ValidationError) { Arrow::MapArray.new(offsets.values, entries, 1) }
        offsets.release
      end
      expect_raises(Arrow::ValidationError) { Arrow::FixedSizeListArray.new(child, 2, 2) }
      expect_raises(Arrow::ValidationError) { Arrow::FixedSizeListArray.new(child, Int32::MAX, Int32::MAX) }
      entries.release
      child.release
    end
  end

  it "reject keys without a dictionary and runs that end too early" do
    with_checked_pool do |pool|
      keys = ints([0], pool)
      empty = int64s([] of Int64?, pool)
      expect_raises(Arrow::ValidationError) { Arrow::DictionaryArray.new(keys, empty) }
      one = int64s([1_i64], pool)
      expect_raises(Arrow::ValidationError) { Arrow::RunEndEncodedArray.new(keys, one, 1) }
      expect_raises(Arrow::ValidationError) { Arrow::RunEndEncodedArray.new(keys, empty, 0) }
      expect_raises(Arrow::TypeError) { Arrow::RunEndEncodedArray.new(one.retain.tap(&.release), one, 0, data_type: DT.int64) }
      {keys, empty, one}.each(&.release)

      # An all-null column may well have an empty dictionary.
      nulls = Arrow::DictionaryArray.new(Arrow::Int32Array.from_nullable([nil] of Int32?, pool: pool), int64s([] of Int64?, pool))
      nulls.validate!(values: true)
      nulls.release
    end
  end

  it "reject selections outside the batch" do
    with_checked_pool do |pool|
      schema = Arrow::Schema.new([F.new("a", DT.int64)])
      batch = Arrow::RecordBatch.new(schema, [int64s([1_i64, 2_i64, 3_i64], pool)] of Arrow::ColumnArray)
      good = Arrow::SelectionVector.from_indices([2_u32, 0_u32], pool: pool)
      bad = Arrow::SelectionVector.from_indices([2_u32, 3_u32], pool: pool)
      huge = Arrow::SelectionVector.from_indices([UInt32::MAX], pool: pool)
      expect_raises(Arrow::IndexOutOfBoundsError, /index 3 out of bounds/) { batch.with_selection(bad, pool) }
      expect_raises(Arrow::IndexOutOfBoundsError) { batch.with_selection(huge, pool) }
      filtered = batch.with_selection(good, pool)
      # Indices of a second selection count selected rows, of which there are two.
      expect_raises(Arrow::IndexOutOfBoundsError) { filtered.with_selection(bad, pool) }
      columns = batch.columns.map { |column| column.as(Arrow::ColumnArray) }
      expect_raises(Arrow::IndexOutOfBoundsError) { Arrow::RecordBatch.new(schema, columns, selection: bad) }
      filtered.validate!
      {good, bad, huge, filtered, batch}.each(&.release)
    end
  end
end

describe "ColumnArray#validate!" do
  it "finds list offsets that decrease in the middle" do
    with_checked_pool do |pool|
      list = Arrow::ListArray.new(ints([0, 2, 1, 2], pool).values, int64s([1_i64, 2_i64], pool), 3)
      expect_raises(Arrow::ValidationError, /at row 1/) { list.value_range(1) }
      expect_raises(Arrow::ValidationError) { list.value_equal?(list) }
      expect_invalid(list, /decrease at row 1/)
      child = int64s([1_i64, 2_i64], pool)
      entries = Arrow::StructArray.new(["key", "value"], [child, child.retain] of Arrow::ColumnArray)
      expect_invalid(Arrow::MapArray.new(ints([0, 2, 0, 2], pool).values, entries, 3), /decrease at row 1/)
    end
  end

  it "finds list views outside the child, and reading them is safe anyway" do
    with_checked_pool do |pool|
      [{0, 3}, {2, 1}, {-1, 1}, {0, -1}, {Int32::MAX, Int32::MAX}].each do |offset, size|
        views = Arrow::ListViewArray.new(ints([offset], pool).values, ints([size], pool).values, int64s([1_i64, 2_i64], pool), 1)
        expect_raises(Arrow::ValidationError) { views.list_slice(0) }
        expect_raises(Arrow::ValidationError) { views.list_layout(pool) }
        expect_invalid(views, /ListView row 0/)
      end
      # Sizes that cancel each other out must not fool the size computation.
      views = Arrow::ListViewArray.new(ints([0, 0], pool).values, ints([2, -2], pool).values, int64s([1_i64, 2_i64], pool), 2)
      expect_raises(Arrow::ValidationError) { views.list_layout(pool) }
      views.release
    end
  end

  it "finds dictionary keys, union rows, and run ends out of range" do
    with_checked_pool do |pool|
      [-1, 2, Int32::MAX].each do |key|
        dictionary = Arrow::DictionaryArray.new(ints([0, key], pool), int64s([1_i64, 2_i64], pool))
        expect_invalid(dictionary, /key #{key} at row 1/)
      end
      # What a null row has for a key does not matter.
      validity = Arrow::ValidityBitmap.from_bools([true, false], pool: pool)
      hidden = Arrow::DictionaryArray.new(ints([0, 99], pool), int64s([1_i64], pool), validity)
      hidden.validate!
      hidden.release

      type = DT.union([F.new("a", DT.int64)], Arrow::UnionMode::Dense, [4_i8])
      [{4, 2}, {4, -1}, {0, 0}, {-1, 0}].each do |id, offset|
        ids = Arrow::Int8Array.from_values([4_i8, id.to_i8], pool: pool)
        members = [int64s([1_i64, nil], pool)] of Arrow::ColumnArray
        union = Arrow::UnionArray.new(ids.values, members, 2, type, ints([0, offset], pool).values)
        expect_raises(Arrow::ValidationError) { union.null?(1) }
        expect_raises(Arrow::ValidationError) { union.validity }
        expect_invalid(union, id == 4 ? /element #{offset}/ : /Type id #{id}/)
      end

      [[1, 1, 3], [2, 1, 3], [0, 1, 3], [-5, 1, 3]].each do |ends|
        runs = Arrow::RunEndEncodedArray.new(ints(ends, pool), int64s([1_i64, 2_i64, 3_i64], pool), 3)
        expect_invalid(runs, /does not exceed/)
      end
    end
  end

  it "finds string views outside their buffers, and reading them is safe anyway" do
    with_checked_pool do |pool|
      data = Arrow::AlignedBuffer.allocate(32_i64, pool: pool)
      text = "0123456789abcdefghijklmnopqrstuv"
      data.to_slice.copy_from(text.to_slice)
      prefix = IO::ByteFormat::LittleEndian.decode(UInt32, text.to_slice)
      good = Arrow::StringView.new(20, prefix, 0, 0)
      {
        Arrow::StringView.new(20, prefix, 1, 0)                  => /buffer/,
        Arrow::StringView.new(20, prefix, -1, 0)                 => /buffer/,
        Arrow::StringView.new(20, prefix, 0, 13)                 => /./,
        Arrow::StringView.new(20, prefix, 0, -1)                 => /./,
        Arrow::StringView.new(Int32::MAX, prefix, 0, Int32::MAX) => /./,
        Arrow::StringView.new(-1, 0_u32, 0, 0)                   => /./,
      }.each do |view, message|
        views = Arrow::AlignedBuffer.allocate(32_i64, pool: pool)
        views.as_ptr(Arrow::StringView)[0] = good
        views.as_ptr(Arrow::StringView)[1] = view
        strings = Arrow::Utf8ViewArray.new(views, [data.retain], 2)
        strings[0].should eq(text[0, 20])
        expect_raises(Arrow::Error) { strings.raw_bytes(1) }
        blobs = Arrow::BinaryViewArray.new(views.retain, [data.retain], 2)
        expect_raises(Arrow::Error) { blobs.raw_bytes(1) }
        expect_invalid(strings, message)
        expect_invalid(blobs, message)
      end
      # Right place, but the prefix does not match, so that comparisons would go wrong.
      views = Arrow::AlignedBuffer.allocate(16_i64, pool: pool)
      views.as_ptr(Arrow::StringView)[0] = Arrow::StringView.new(20, prefix &+ 1, 0, 0)
      expect_invalid(Arrow::Utf8ViewArray.new(views, [data], 1), /prefix/)
    end
  end

  it "finds children that are not of the declared type, and wrong null counts" do
    with_checked_pool do |pool|
      list = Arrow::ListArray.new(ints([0, 1], pool).values, int64s([1_i64], pool), 1, data_type: DT.list(DT.utf8))
      expect_invalid(list, /child 0 has type Int64/)
      fields = DT.struct_type([F.new("a", DT.int64)])
      wrong = Arrow::StructArray.new(["a"], [ints([1], pool)] of Arrow::ColumnArray, data_type: fields)
      expect_invalid(wrong, /child 0 has type Int32/)

      bits = Arrow::AlignedBuffer.allocate(1_i64, pool: pool, zero: true)
      values = int64s([1_i64, 2_i64], pool)
      array = Arrow::Int64Array.new(values.values.retain, 2, Arrow::ValidityBitmap.new(bits, 0, 2, 1))
      values.release
      expect_invalid(array, /null/i)
    end
  end

  it "checks values on request" do
    with_checked_pool do |pool|
      seconds = Arrow::Int32Array.from_values([86_400], pool: pool, data_type: DT.time32(Arrow::TimeUnit::Second))
      expect_invalid(seconds, /not within a day/, values: true)
      date = Arrow::Int64Array.from_values([86_400_001_i64], pool: pool, data_type: DT.date64)
      expect_invalid(date, /not a whole day/, values: true)
      narrow = Arrow::Int32Array.from_values([-999, 1000], pool: pool, data_type: DT.decimal32(3, 0))
      expect_invalid(narrow, /1000 at row 1 exceeds/, values: true)
      wide = Arrow::Int256Array.from_values([Arrow::Int256.pow10(5)], pool: pool, data_type: DT.decimal256(5, 0))
      expect_invalid(wide, /exceeds/, values: true)
      medium = Arrow::Decimal128Array.from_values([100_i128], 2, 0, pool: pool)
      expect_invalid(medium, /exceeds/, values: true)

      builder = Arrow::Utf8ViewArrayBuilder.new(pool: pool)
      builder.append_bytes(Bytes[0x61, 0xFF])
      expect_invalid(builder.finish, /not valid UTF-8/, values: true)

      strict = DT.list(F.new("item", DT.int64, nullable: false))
      list = Arrow::ListArray.new(ints([0, 1], pool).values, int64s([nil] of Int64?, pool), 1, data_type: strict)
      expect_invalid(list, /non-nullable/, values: true)
      fields = DT.struct_type([F.new("a", DT.int64, nullable: false)])
      children = [int64s([1_i64, nil], pool)] of Arrow::ColumnArray
      # A null in a row that is itself null is fine.
      masked = Arrow::StructArray.new(["a"], children, 2, Arrow::ValidityBitmap.from_bools([true, false], pool: pool), fields)
      masked.validate!(values: true)
      bare = Arrow::StructArray.new(["a"], children.map { |child| child.retain.as(Arrow::ColumnArray) }, 2, nil, fields)
      masked.release
      expect_invalid(bare, /non-nullable field a at row 1/, values: true)
    end
  end

  it "names the column of a batch" do
    with_checked_pool do |pool|
      schema = Arrow::Schema.new([F.new("ok", DT.int64), F.new("codes", DT.dictionary(DT.int32, DT.int64))])
      bad = Arrow::DictionaryArray.new(ints([5], pool), int64s([1_i64], pool))
      batch = Arrow::RecordBatch.new(schema, [int64s([1_i64], pool), bad] of Arrow::ColumnArray)
      expect_raises(Arrow::ValidationError, /Column "codes".*key 5/) { batch.validate! }
      batch.release
    end
  end
end

describe Arrow::DictionaryEncoder do
  it "encodes Float16 and a column of nothing but empty strings" do
    with_checked_pool do |pool|
      halves = Arrow::Float16Array.from_values(Array.new(200) { |i| Arrow::Float16.new(i % 3) }, pool: pool)
      encoded = Arrow::DictionaryEncoder.encode_primitive?(halves, pool: pool)
      encoded.try(&.unique_count).should eq(3)
      encoded.try(&.release)
      halves.release

      blank = Arrow::Utf8ViewArray.from_values([""] * 1000, pool: pool)
      encoded = Arrow::DictionaryEncoder.encode_utf8_view?(blank, pool: pool)
      encoded.try(&.unique_count).should eq(1)
      encoded.try(&.release)
      blank.release
    end
  end
end
