require "./spec_helper"

private def generic_to_column(values : Array(T), pool : Arrow::MemoryPool) : Arrow::ColumnArray forall T
  Arrow::ColumnArray.from(values, pool: pool)
end

describe "Arrow::ColumnArray.from" do
  it "builds all primitive, boolean, string, binary, null, decimal, and interval arrays" do
    pool = Arrow::MemoryPool.new

    i8 = Arrow::ColumnArray.from([1_i8, -2_i8], pool: pool)
    i8.should be_a(Arrow::Int8Array)
    i8.to_a.should eq([1_i8, -2_i8])

    i64 = Arrow::ColumnArray.from([10_i64, nil, 30_i64], pool: pool)
    i64.should be_a(Arrow::Int64Array)
    i64.to_a.should eq([10_i64, nil, 30_i64])

    f16 = Arrow::ColumnArray.from([Arrow::Float16.new(1.5), Arrow::Float16.new(-2.0)], pool: pool)
    f16.should be_a(Arrow::Float16Array)
    f16.length.should eq(2)

    f64 = Arrow::ColumnArray.from([1.5, 2.5], pool: pool)
    f64.should be_a(Arrow::Float64Array)
    f64.to_a.should eq([1.5, 2.5])

    u64 = Arrow::ColumnArray.from([1_u64, nil], pool: pool)
    u64.should be_a(Arrow::UInt64Array)
    u64.to_a.should eq([1_u64, nil])

    i256 = Arrow::ColumnArray.from([Arrow::Int256.new(42_i64)], pool: pool)
    i256.should be_a(Arrow::Int256Array)
    i256.length.should eq(1)

    bools = Arrow::ColumnArray.from([true, nil, false], pool: pool)
    bools.should be_a(Arrow::BooleanArray)
    bools.to_a.should eq([true, nil, false])

    strs = Arrow::ColumnArray.from(["us-east", nil, "a-longer-string-over-12-bytes"], pool: pool)
    strs.should be_a(Arrow::Utf8ViewArray)
    strs.to_a.should eq(["us-east", nil, "a-longer-string-over-12-bytes"])

    bins = Arrow::ColumnArray.from([Bytes[1, 2], Bytes[3, 4, 5]], pool: pool)
    bins.should be_a(Arrow::BinaryViewArray)
    bins.to_a.should eq([Bytes[1, 2], Bytes[3, 4, 5]])

    fsb = Arrow::ColumnArray.from([Bytes[1, 2], nil], Arrow::DataType.fixed_size_binary(2), pool: pool)
    fsb.should be_a(Arrow::FixedSizeBinaryArray)
    fsb.as(Arrow::FixedSizeBinaryArray).to_a.should eq([Bytes[1, 2], nil])

    nulls = Arrow::ColumnArray.from([nil, nil, nil], pool: pool)
    nulls.should be_a(Arrow::NullColumnArray)
    nulls.length.should eq(3)
    nulls.null_count.should eq(3)

    dec = Arrow::ColumnArray.from([12345_i128, -50_i128], Arrow::DataType.decimal128(10, 2), pool: pool)
    dec.should be_a(Arrow::Decimal128Array)
    dec.format_value(0).should eq("123.45")
    dec.format_value(1).should eq("-0.50")

    dt_iv = Arrow::ColumnArray.from([Arrow::IntervalDayTime.new(1, 500), Arrow::IntervalDayTime.new(-2, 0)], pool: pool)
    dt_iv.should be_a(Arrow::IntervalArray)
    dt_iv.unit.should eq(Arrow::IntervalUnit::DayTime)

    mdn_iv = Arrow::ColumnArray.from([Arrow::IntervalMonthDayNano.new(1, 2, 3_i64), nil], pool: pool)
    mdn_iv.should be_a(Arrow::IntervalArray)
    mdn_iv.unit.should eq(Arrow::IntervalUnit::MonthDayNano)
    mdn_iv.null_count.should eq(1)

    [i8, i64, f16, f64, u64, i256, bools, strs, bins, fsb, nulls, dec, dt_iv, mdn_iv].each(&.release)
    pool.used_bytes.should eq(0)
  end

  it "converts Time and Time::Span with default and explicit DataType" do
    pool = Arrow::MemoryPool.new

    t0 = Time.unix(0)
    t1 = Time.unix(1_700_000_000) + 123_456_789.nanoseconds
    t_neg = Time.unix(-1) + 500.milliseconds

    ts_ns = Arrow::ColumnArray.from([t0, t1, t_neg], pool: pool)
    ts_ns.should be_a(Arrow::Int64Array)
    ts_ns.data_type.should eq(Arrow::DataType.timestamp(Arrow::TimeUnit::Nanosecond, "UTC"))
    ts_ns.to_a.should eq([0_i64, 1_700_000_000_123_456_789_i64, -500_000_000_i64])

    ts_us = Arrow::ColumnArray.from([t1, nil, t_neg], Arrow::DataType.timestamp(Arrow::TimeUnit::Microsecond, "America/Toronto"), pool: pool)
    ts_us.data_type.should eq(Arrow::DataType.timestamp(Arrow::TimeUnit::Microsecond, "America/Toronto"))
    ts_us.to_a.should eq([1_700_000_000_123_456_i64, nil, -500_000_i64])

    dur_ms = Arrow::ColumnArray.from([1.seconds + 500.milliseconds, nil, -1.seconds - 500.milliseconds], Arrow::DataType.duration(Arrow::TimeUnit::Millisecond), pool: pool)
    dur_ms.should be_a(Arrow::Int64Array)
    dur_ms.data_type.should eq(Arrow::DataType.duration(Arrow::TimeUnit::Millisecond))
    dur_ms.to_a.should eq([1500_i64, nil, -1500_i64])

    [ts_ns, ts_us, dur_ms].each(&.release)
    pool.used_bytes.should eq(0)
  end

  it "recursively builds nested ListArray, MapArray, and StructArray (including empty and nullable)" do
    pool = Arrow::MemoryPool.new

    lists = Arrow::ColumnArray.from([[1_i64, 2_i64], nil, [] of Int64, [3_i64]], pool: pool)
    lists.should be_a(Arrow::ListArray)
    lists.length.should eq(4)
    lists.null?(1).should be_true
    lists.list_length(0).should eq(2)
    lists.list_length(2).should eq(0)
    lists.values.as(Arrow::Int64Array).to_a.should eq([1_i64, 2_i64, 3_i64])

    empty_lists = Arrow::ColumnArray.from([] of Array(String), pool: pool)
    empty_lists.should be_a(Arrow::ListArray)
    empty_lists.length.should eq(0)
    empty_lists.data_type.should eq(Arrow::DataType.list(Arrow::DataType.utf8_view))

    maps = Arrow::ColumnArray.from([{"a" => 1_i64, "b" => 2_i64}, nil, {"c" => nil}], pool: pool)
    maps.should be_a(Arrow::MapArray)
    maps.length.should eq(3)
    maps.null?(1).should be_true
    maps.keys.as(Arrow::Utf8ViewArray).to_a.should eq(["a", "b", "c"])
    maps.values.as(Arrow::Int64Array).to_a.should eq([1_i64, 2_i64, nil])

    structs = Arrow::ColumnArray.from([{id: 1_i64, tag: "x"}, nil, {id: 2_i64, tag: nil}], pool: pool)
    structs.should be_a(Arrow::StructArray)
    structs.length.should eq(3)
    structs.null?(1).should be_true
    structs.field_names.should eq(["id", "tag"])
    structs.child("id").as(Arrow::Int64Array).to_a.should eq([1_i64, nil, 2_i64])
    structs.child("tag").as(Arrow::Utf8ViewArray).to_a.should eq(["x", nil, nil])

    [lists, empty_lists, maps, structs].each(&.release)
    pool.used_bytes.should eq(0)
  end

  it "works from generic methods without knowing T ahead of time" do
    pool = Arrow::MemoryPool.new
    cols = [
      generic_to_column([1_i64, 2_i64], pool),
      generic_to_column(["a", "b"], pool),
      generic_to_column([true, false], pool),
    ]
    cols[0].should be_a(Arrow::Int64Array)
    cols[1].should be_a(Arrow::Utf8ViewArray)
    cols[2].should be_a(Arrow::BooleanArray)
    cols.each(&.release)
    pool.used_bytes.should eq(0)
  end

  it "validates incompatible explicit data types" do
    pool = Arrow::MemoryPool.new
    expect_raises(Arrow::TypeError) { Arrow::ColumnArray.from(["a"], Arrow::DataType.int64, pool: pool) }
    expect_raises(Arrow::TypeError) { Arrow::ColumnArray.from([true], Arrow::DataType.utf8_view, pool: pool) }
    expect_raises(Arrow::TypeError) { Arrow::ColumnArray.from([Time.utc], Arrow::DataType.duration, pool: pool) }
    expect_raises(Arrow::SchemaError) do
      Arrow::ColumnArray.from(
        [{id: 1_i64}],
        Arrow::DataType.struct_type([{"other", Arrow::DataType.int64}]),
        pool: pool,
      )
    end
    pool.used_bytes.should eq(0)
  end
end

describe "Arrow::RecordBatch.from" do
  it "infers schema and nullability from keyword arguments" do
    pool = Arrow::MemoryPool.new
    batch = Arrow::RecordBatch.from(
      region: ["us-east", "eu-west", "us-east"],
      amount: [120.5, nil, 210.0],
      tags: [["a", "b"], [] of String, ["c"]],
      pool: pool,
    )
    begin
      batch.row_count.should eq(3)
      batch.schema.column_names.should eq(["region", "amount", "tags"])
      batch.schema[0].data_type.should eq(Arrow::DataType.utf8_view)
      batch.schema[0].nullable?.should be_false
      batch.schema[1].data_type.should eq(Arrow::DataType.float64)
      batch.schema[1].nullable?.should be_true
      batch.schema[2].data_type.should eq(Arrow::DataType.list(Arrow::DataType.utf8_view))
      batch.schema[2].nullable?.should be_false
    ensure
      batch.release
    end
    pool.used_bytes.should eq(0)
  end

  it "accepts a NamedTuple (allowing columns named pool or schema) and an explicit schema" do
    pool = Arrow::MemoryPool.new
    schema = Arrow::Schema.new([
      Arrow::Field.new("pool", Arrow::DataType.decimal128(10, 2), nullable: false),
      Arrow::Field.new("ts", Arrow::DataType.timestamp(Arrow::TimeUnit::Microsecond, "UTC"), nullable: false),
    ])
    batch = Arrow::RecordBatch.from(
      {pool: [10050_i128, 25000_i128], ts: [Time.unix(10), Time.unix(20)]},
      pool: pool,
      schema: schema,
    )
    begin
      batch.schema.should eq(schema)
      batch["pool"].as(Arrow::Decimal128Array).format_value(0).should eq("100.50")
      batch["ts"].as(Arrow::Int64Array).to_a.should eq([10_000_000_i64, 20_000_000_i64])
    ensure
      batch.release
    end
    pool.used_bytes.should eq(0)
  end

  it "releases already-built columns if validation fails" do
    pool = Arrow::MemoryPool.new
    expect_raises(Arrow::SchemaError) do
      Arrow::RecordBatch.from(a: [1_i64, 2_i64], b: ["only-one"], pool: pool)
    end
    pool.used_bytes.should eq(0)
  end

  it "supports empty batches" do
    pool = Arrow::MemoryPool.new
    batch = Arrow::RecordBatch.from(pool: pool)
    batch.column_count.should eq(0)
    batch.row_count.should eq(0)
    batch.release
    pool.used_bytes.should eq(0)
  end
end
