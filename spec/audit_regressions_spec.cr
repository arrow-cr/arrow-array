require "./spec_helper"

include Arrow

describe Arrow::BooleanArray do
  it "defaults length to the values bitmap length" do
    with_checked_pool do |pool|
      arr = BooleanArray.new(ValidityBitmap.from_bools([true, false, true], pool: pool))
      arr.to_a.should eq([true, false, true])
      arr.release
    end
  end

  it "#true_count ignores value bits past the array length" do
    with_checked_pool do |pool|
      arr = BooleanArray.new(ValidityBitmap.from_bools([true, false, true, true], pool: pool), nil, 2)
      arr.true_count.should eq(1)
      arr.to_a.count(true).should eq(1)
      arr.release
    end
  end

  it "builder accepts nulls when capacity exceeds Int32::MAX bits" do
    pool = MemoryPool.new(max_cache_bytes: 0_i64)
    builder = BooleanArrayBuilder.new(Int32::MAX, pool: pool)
    builder.append(true)
    builder.append_null
    arr = builder.finish
    arr.to_a.should eq([true, nil])
    arr.release
    pool.used_bytes.should eq(0_i64)
  end
end

describe "view array builders under a memory limit" do
  # Views (64 slots = 1 KiB) plus one 64 KiB block exactly fill the pool, so the
  # optional copy that shrinks the last block cannot be allocated.
  it "finishes Utf8ViewArrayBuilder when the block-shrinking copy does not fit" do
    with_checked_pool(limit_bytes: 65_536_i64 + 1024) do |pool|
      builder = Utf8ViewArrayBuilder.new(64, pool: pool)
      builder.append("a string beyond twelve bytes")
      arr = builder.finish
      arr.to_a.should eq(["a string beyond twelve bytes"])
      arr.release
    end
  end

  it "finishes BinaryViewArrayBuilder when the block-shrinking copy does not fit" do
    with_checked_pool(limit_bytes: 65_536_i64 + 1024) do |pool|
      builder = BinaryViewArrayBuilder.new(64, pool: pool)
      builder.append("a string beyond twelve bytes".to_slice)
      arr = builder.finish
      arr.to_a.should eq(["a string beyond twelve bytes".to_slice])
      arr.release
    end
  end
end

describe Arrow::IntervalArrayBuilder do
  it "rejects MonthDayNano components the target unit cannot represent instead of dropping them" do
    with_checked_pool do |pool|
      day_time = IntervalArrayBuilder.new(IntervalUnit::DayTime, pool: pool)
      expect_raises(CastError) { day_time.append(IntervalMonthDayNano.new(3, 1, 0_i64)) }
      day_time.append(IntervalMonthDayNano.new(0, 1, 2_000_000_i64))
      arr = day_time.finish
      arr.day_time_at(0).should eq(IntervalDayTime.new(1, 2))
      arr.length.should eq(1)
      arr.release

      year_month = IntervalArrayBuilder.new(IntervalUnit::YearMonth, pool: pool)
      expect_raises(CastError) { year_month.append(IntervalMonthDayNano.new(3, 1, 0_i64)) }
      expect_raises(CastError) { year_month.append(IntervalMonthDayNano.new(3, 0, 1_i64)) }
      year_month.append(IntervalMonthDayNano.new(3, 0, 0_i64))
      arr = year_month.finish
      arr.year_month_at(0).should eq(3)
      arr.length.should eq(1)
      arr.release
    end
  end
end

describe Arrow::DictionaryEncoder do
  it "does not reject columns well inside max_unique_ratio / max_unique_count because of sampling" do
    with_checked_pool do |pool|
      rng = Random.new(7)
      ints = Array(Int64).new(60_000) { rng.rand(6_000).to_i64 }
      col = Int64Array.from_values(ints, pool: pool)
      res = DictionaryEncoder.encode_primitive?(col, pool: pool).not_nil!
      res.unique_count.should eq(ints.uniq.size)
      dict = res.dictionary.as(Int64Array)
      ints.each_with_index { |v, i| raise "row #{i}" unless dict.raw_value(res.codes_ptr[i].to_i32) == v }
      res.release
      col.release

      texts = ints.map { |v| "k%05d" % v }
      text_col = Utf8ViewArray.from_values(texts, pool: pool)
      text_res = DictionaryEncoder.encode_utf8_view?(text_col, pool: pool).not_nil!
      text_res.unique_count.should eq(texts.uniq.size)
      text_dict = text_res.dictionary.as(Utf8ViewArray)
      texts.each_with_index do |v, i|
        raise "row #{i}" unless text_dict.equals_bytes?(text_res.codes_ptr[i].to_i32, v.to_slice)
      end
      text_res.release
      text_col.release
    end
  end

  it "still rejects all-distinct columns from the sample alone" do
    with_checked_pool do |pool|
      col = Int64Array.from_values(Array(Int64).new(60_000, &.to_i64), pool: pool)
      before = pool.slab_hits + pool.slab_misses
      DictionaryEncoder.encode_primitive?(col, pool: pool).should be_nil
      (pool.slab_hits + pool.slab_misses).should eq(before)
      col.release
    end
  end
end

describe Arrow::Decimal128Array do
  it "formats and parses exactly around the 19-digit group boundaries and Int128 limits" do
    limit = 10_i128 ** 38 - 1
    group = 10_i128 ** 19
    values = [0_i128, 1_i128, UInt64::MAX.to_i128, UInt64::MAX.to_i128 + 1, group - 1, group, group + 1,
              group * 10, group * group - 1, limit, limit - 9]
    (values + values.map { |v| -v }).each do |v|
      {0, 1, 7, 19, 20, 37, 38}.each do |scale|
        digits = v.abs.to_s.rjust(scale + 1, '0')
        expected = scale == 0 ? digits : "#{digits[0, digits.size - scale]}.#{digits[digits.size - scale, scale]}"
        expected = "-#{expected}" if v < 0
        Decimal128Array.format_i128(v, scale).should eq(expected)
        Decimal128Array.parse(expected, 38, scale).should eq(v)
      end
    end
    Decimal128Array.format_i128(Int128::MIN, 0).should eq(Int128::MIN.to_s)
    Decimal128Array.format_i128(Int128::MAX, 0).should eq(Int128::MAX.to_s)
    expect_raises(CastError) { Decimal128Array.parse((limit + 1).to_s, 38, 0) }
    expect_raises(CastError) { Decimal128Array.parse("10", 1, 0) }
  end
end

describe Arrow::FixedSizeBinaryArray do
  it "builds from an iterator, which can be walked only once" do
    with_checked_pool do |pool|
      items = [Bytes[1, 2], Bytes[3, 4]]
      array = FixedSizeBinaryArray.from_values(items.each, 2, pool)
      array.to_a.should eq(items)
      array.release
    end
  end
end

describe Arrow::DictionaryEncoder do
  it "rejects views that point outside their data buffers" do
    with_checked_pool do |pool|
      { {20, 0, 1 << 30}, {20, 3, 0}, {20, -1, 0}, {-1, 0, 0} }.each do |length, index, offset|
        views = AlignedBuffer.allocate(4_i64 * sizeof(StringView), pool: pool, zero: true)
        views.as_ptr(StringView)[1] = StringView.new(length, 0_u32, index, offset)
        array = Utf8ViewArray.new(views, [AlignedBuffer.allocate(64_i64, pool: pool, zero: true)], 4)
        expect_raises(IndexOutOfBoundsError) { DictionaryEncoder.encode_utf8_view?(array, pool: pool, max_unique_ratio: 1.0) }
        array.release
      end
    end
  end
end

describe Arrow::Decimal do
  # The argument is not typed as a `ColumnArray` on purpose: this did not compile.
  it "takes a Float64Array for what it is" do
    array = Float64Array.from_values([1.5, -0.0])
    (copy = Decimal.to_float64(array)).to_a.should eq([1.5, -0.0])
    copy.release
    array.release
  end
end

describe Arrow::ListViewArrayBuilder do
  it "holds nothing when there is only memory for one of its buffers" do
    with_checked_pool(limit_bytes: 64_i64) do |pool|
      expect_raises(MemoryLimitError) { ListViewArrayBuilder.new(1, pool) }
      pool.used_bytes.should eq(0)
      type = DataType.union([Field.new("a", DataType.int64)], UnionMode::Dense)
      expect_raises(MemoryLimitError) { UnionArrayBuilder.new(type, 1, pool) }
      pool.used_bytes.should eq(0)
    end
  end
end
