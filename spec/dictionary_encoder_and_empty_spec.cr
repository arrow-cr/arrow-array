require "./spec_helper"

include Arrow

describe "Arrow::StringView public unchecked constructors" do
  it "constructs inline and outline StringViews directly via public methods" do
    with_checked_pool do |pool|
      # Inline lengths 0..12
      (0..12).each do |len|
        str = ("a".."z").to_a.join[0, len]
        v = StringView.make_inline_unchecked(str.to_slice.to_unsafe, len)
        v.inline?.should be_true
        v.length.should eq(len)

        views_buf = AlignedBuffer.allocate(sizeof(StringView).to_i64, pool: pool, zero: false)
        views_buf.as_ptr(StringView)[0] = v
        arr = Utf8ViewArray.new(views_buf, [] of AlignedBuffer, 1, nil)
        begin
          arr[0].should eq(str)
        ensure
          arr.release
        end
      end

      # Outline string (> 12 bytes)
      long_str = "hello_outline_string_view_payload"
      data_buf = AlignedBuffer.allocate(long_str.bytesize.to_i64, pool: pool, zero: false)
      data_buf.data_ptr.copy_from(long_str.to_slice.to_unsafe, long_str.bytesize)
      views_buf = AlignedBuffer.allocate(sizeof(StringView).to_i64, pool: pool, zero: false)
      views_buf.as_ptr(StringView)[0] = StringView.make_outline_unchecked(data_buf.data_ptr, long_str.bytesize, 0, 0)
      arr = Utf8ViewArray.new(views_buf, [data_buf], 1, nil)
      begin
        arr.views_ptr[0].inline?.should be_false
        arr.views_ptr[0].buffer_index.should eq(0)
        arr.views_ptr[0].buffer_offset.should eq(0)
        arr[0].should eq(long_str)
      ensure
        arr.release
      end
    end
  end
end

describe "Arrow::ColumnArray.empty and Arrow::RecordBatch.empty" do
  it "constructs empty arrays for every Arrow TypeKind with zero MemoryPool leaks" do
    all_types = [
      DataType.null,
      DataType.boolean,
      DataType.int8,
      DataType.int16,
      DataType.int32,
      DataType.int64,
      DataType.uint8,
      DataType.uint16,
      DataType.uint32,
      DataType.uint64,
      DataType.float32,
      DataType.float64,
      DataType.date32,
      DataType.timestamp(TimeUnit::Second),
      DataType.timestamp(TimeUnit::Millisecond, "UTC"),
      DataType.timestamp(TimeUnit::Microsecond),
      DataType.timestamp(TimeUnit::Nanosecond, "America/New_York"),
      DataType.duration(TimeUnit::Millisecond),
      DataType.interval(IntervalUnit::YearMonth),
      DataType.interval(IntervalUnit::DayTime),
      DataType.interval(IntervalUnit::MonthDayNano),
      DataType.decimal128(18, 4),
      DataType.utf8_view,
      DataType.binary_view,
      DataType.list(DataType.int64),
      DataType.list(DataType.list(DataType.utf8_view)),
      DataType.struct_type([{"id", DataType.int32}, {"name", DataType.utf8_view}]),
      DataType.map(DataType.utf8_view, DataType.float64),
      DataType.dictionary(DataType.int32, DataType.utf8_view),
      DataType.dictionary(DataType.int32, DataType.int64),
    ]

    with_checked_pool do |pool|
      all_types.each do |dt|
        col = ColumnArray.empty(dt, pool)
        begin
          col.length.should eq(0)
          col.empty?.should be_true
          col.null_count.should eq(0)
          col.data_type.should eq(dt)
        ensure
          col.release
        end
      end
    end
  end

  it "constructs empty RecordBatches for arbitrary schemas and releases cleanly on error" do
    fields = [
      Field.new("n", DataType.null),
      Field.new("b", DataType.boolean, nullable: false),
      Field.new("i", DataType.int64, nullable: false),
      Field.new("s", DataType.utf8_view),
      Field.new("ts", DataType.timestamp(TimeUnit::Microsecond, "UTC")),
      Field.new("dec", DataType.decimal128(10, 2)),
      Field.new("iv", DataType.interval(IntervalUnit::DayTime)),
      Field.new("lst", DataType.list(DataType.int32)),
      Field.new("st", DataType.struct_type([{"k", DataType.utf8_view}, {"v", DataType.float64}])),
      Field.new("mp", DataType.map(DataType.utf8_view, DataType.int64)),
      Field.new("dc", DataType.dictionary(DataType.int32, DataType.utf8_view)),
    ]
    schema = Schema.new(fields)

    with_checked_pool do |pool|
      batch = RecordBatch.empty(schema, pool)
      begin
        batch.row_count.should eq(0)
        batch.physical_row_count.should eq(0)
        batch.empty?.should be_true
        batch.column_count.should eq(fields.size)
        fields.each_with_index do |f, idx|
          batch[idx].length.should eq(0)
          batch[idx].data_type.should eq(f.data_type)
        end
      ensure
        batch.release
      end

      empty_schema_batch = RecordBatch.empty(Schema.new([] of Field), pool)
      begin
        empty_schema_batch.row_count.should eq(0)
        empty_schema_batch.column_count.should eq(0)
      ensure
        empty_schema_batch.release
      end
    end

    # OOM safety: tight memory limit fails cleanly with zero leaked allocations
    with_checked_pool(limit_bytes: 64_i64) do |pool|
      oom_schema = Schema.new([
        Field.new("l1", DataType.list(DataType.int64)),
        Field.new("l2", DataType.list(DataType.int64)),
      ])
      expect_raises(Arrow::MemoryLimitError) do
        RecordBatch.empty(oom_schema, pool)
      end
    end
  end
end

describe Arrow::DictionaryEncoder do
  describe ".encode_utf8_view?" do
    it "encodes low-cardinality inline and out-of-line strings (including empty strings and table growth)" do
      with_checked_pool do |pool|
        # Mix empty, inline (<=12B), boundary (12B & 13B), and long out-of-line strings (>64B)
        vocab = [
          "",
          "a",
          "short",
          "exact_12byte",
          "thirteen_byte",
          "a_much_longer_outline_string_payload_" * 3,
        ]
        # Add > 260 distinct values across 2000 rows to exercise hash table + uviews buffer growth
        260.times { |k| vocab << "category_label_#{k}_long_outline_suffix" }

        rows = Array(String).new(2000) { |i| vocab[i % vocab.size] }
        col = Utf8ViewArray.from_values(rows, pool: pool)
        begin
          res = DictionaryEncoder.encode_utf8_view?(col, pool: pool)
          res.should_not be_nil
          r = res.not_nil!
          begin
            r.unique_count.should eq(vocab.size)
            r.code_count.should eq(2000)
            dict = r.dictionary.as(Utf8ViewArray)
            dict.length.should eq(vocab.size)
            codes = r.codes_ptr
            2000.times do |i|
              dict[codes[i].to_i32].should eq(rows[i])
            end
          ensure
            r.release
          end
        ensure
          col.release
        end
      end
    end

    it "handles nullable Utf8ViewArray in both sparse and dense_non_null modes (including unaligned sliced bitmaps)" do
      with_checked_pool do |pool|
        raw = Array(String?).new(150) do |i|
          if i % 5 == 0
            nil
          elsif i % 3 == 0
            "inline_#{i % 4}"
          else
            "outline_value_number_#{i % 4}"
          end
        end
        full = Utf8ViewArray.from_nullable(raw, pool: pool)
        sliced = full.slice(3, 140) # unaligned bit_offset == 3
        begin
          expected = raw[3, 140]
          non_null_expected = expected.compact

          # Sparse codes (length == sliced.length, 0 at nulls)
          res_sparse = DictionaryEncoder.encode_utf8_view?(sliced, pool: pool, dense_non_null: false)
          res_sparse.should_not be_nil
          rs = res_sparse.not_nil!
          begin
            rs.code_count.should eq(140)
            dict = rs.dictionary.as(Utf8ViewArray)
            codes = rs.codes_ptr
            140.times do |i|
              if expected[i].nil?
                codes[i].should eq(0_u32)
              else
                dict[codes[i].to_i32].should eq(expected[i])
              end
            end
          ensure
            rs.release
          end

          # Dense non-null codes (length == non_null_count)
          res_dense = DictionaryEncoder.encode_utf8_view?(sliced, pool: pool, dense_non_null: true)
          res_dense.should_not be_nil
          rd = res_dense.not_nil!
          begin
            rd.code_count.should eq(non_null_expected.size)
            dict = rd.dictionary.as(Utf8ViewArray)
            codes = rd.codes_ptr
            non_null_expected.each_with_index do |exp, k|
              dict[codes[k].to_i32].should eq(exp)
            end
          ensure
            rd.release
          end
        ensure
          sliced.release
          full.release
        end
      end
    end

    it "aborts cleanly with zero MemoryPool leaks on high-cardinality, max_unique_count, max_dict_bytes, empty, and all-null" do
      with_checked_pool do |pool|
        # Empty
        empty_col = Utf8ViewArray.from_values([] of String, pool: pool)
        begin
          DictionaryEncoder.encode_utf8_view?(empty_col, pool: pool).should be_nil
        ensure
          empty_col.release
        end

        # All-null
        null_col = Utf8ViewArray.from_nullable(Array(String?).new(50, nil), pool: pool)
        begin
          DictionaryEncoder.encode_utf8_view?(null_col, pool: pool).should be_nil
        ensure
          null_col.release
        end

        # High cardinality (triggers 1024-slot pre-probe abort)
        hi_col = Utf8ViewArray.from_values(Array(String).new(500) { |i| "unique_trace_id_#{i}" }, pool: pool)
        begin
          DictionaryEncoder.encode_utf8_view?(hi_col, pool: pool).should be_nil
        ensure
          hi_col.release
        end

        # Main-loop max_unique_count abort (below 128 rows so pre-probe doesn't run)
        small_col = Utf8ViewArray.from_values(Array(String).new(40) { |i| "val_#{i % 10}" }, pool: pool)
        begin
          DictionaryEncoder.encode_utf8_view?(small_col, pool: pool, max_unique_count: 5).should be_nil
        ensure
          small_col.release
        end

        # max_dict_bytes abort
        big_str_col = Utf8ViewArray.from_values(Array(String).new(60) { |i| "x" * 100 + (i % 5).to_s }, pool: pool)
        begin
          DictionaryEncoder.encode_utf8_view?(big_str_col, pool: pool, max_dict_bytes: 250_i64).should be_nil
        ensure
          big_str_col.release
        end
      end

      # OOM path releases all intermediate AlignedBuffers cleanly
      source_pool = MemoryPool.new
      col = Utf8ViewArray.from_values(Array(String).new(100) { |i| "repeated_val_#{i % 5}" }, pool: source_pool)
      begin
        with_checked_pool(limit_bytes: 512_i64) do |tight_pool|
          expect_raises(Arrow::MemoryLimitError) do
            DictionaryEncoder.encode_utf8_view?(col, pool: tight_pool)
          end
        end
      ensure
        col.release
        source_pool.used_bytes.should eq(0_i64)
        source_pool.trim_cache
      end
    end
  end

  describe ".encode_primitive?" do
    it "encodes integers, timestamps, and nullable primitives in sparse and dense modes" do
      with_checked_pool do |pool|
        # Int64 with Timestamp logical type and > 260 distinct values (tests growth)
        vals = Array(Int64).new(2000) { |i| (i % 270).to_i64 * 1_000_000_i64 }
        ts_dt = DataType.timestamp(TimeUnit::Microsecond, "UTC")
        col = Int64Array.from_values(vals, pool: pool, data_type: ts_dt)
        begin
          res = DictionaryEncoder.encode_primitive?(col, pool: pool)
          res.should_not be_nil
          r = res.not_nil!
          begin
            r.unique_count.should eq(270)
            r.code_count.should eq(2000)
            dict = r.dictionary.as(Int64Array)
            dict.data_type.should eq(ts_dt)
            codes = r.codes_ptr
            2000.times do |i|
              dict.raw_value(codes[i].to_i32).should eq(vals[i])
            end
          ensure
            r.release
          end
        ensure
          col.release
        end

        # Nullable Int32 (with 0 included to verify key==0 never collides with empty slot)
        nullable_vals = Array(Int32?).new(120) { |i| i % 4 == 0 ? nil : (i % 5) - 2 }
        full = Int32Array.from_nullable(nullable_vals, pool: pool)
        sliced = full.slice(5, 110)
        begin
          exp = nullable_vals[5, 110]
          dense_exp = exp.compact

          r_sparse = DictionaryEncoder.encode_primitive?(sliced, pool: pool, dense_non_null: false).not_nil!
          begin
            r_sparse.code_count.should eq(110)
            dict = r_sparse.dictionary.as(Int32Array)
            codes = r_sparse.codes_ptr
            110.times do |i|
              if exp[i].nil?
                codes[i].should eq(0_u32)
              else
                dict.raw_value(codes[i].to_i32).should eq(exp[i])
              end
            end
          ensure
            r_sparse.release
          end

          r_dense = DictionaryEncoder.encode_primitive?(sliced, pool: pool, dense_non_null: true).not_nil!
          begin
            r_dense.code_count.should eq(dense_exp.size)
            dict = r_dense.dictionary.as(Int32Array)
            codes = r_dense.codes_ptr
            dense_exp.each_with_index do |v, k|
              dict.raw_value(codes[k].to_i32).should eq(v)
            end
          ensure
            r_dense.release
          end
        ensure
          sliced.release
          full.release
        end
      end
    end

    it "handles Float32 and Float64 bitwise keys accurately for +0.0, -0.0, and NaN" do
      with_checked_pool do |pool|
        # Float64: +0.0, -0.0, NaN, Inf, -Inf, normal
        f64_pattern = [0.0_f64, -0.0_f64, Float64::NAN, Float64::INFINITY, -Float64::INFINITY, 3.14_f64]
        f64_rows = Array(Float64).new(60) { |i| f64_pattern[i % f64_pattern.size] }
        col64 = Float64Array.from_values(f64_rows, pool: pool)
        begin
          res = DictionaryEncoder.encode_primitive?(col64, pool: pool).not_nil!
          begin
            res.unique_count.should eq(6)
            dict = res.dictionary.as(Float64Array)
            codes = res.codes_ptr
            60.times do |i|
              got = dict.raw_value(codes[i].to_i32)
              got.unsafe_as(UInt64).should eq(f64_rows[i].unsafe_as(UInt64))
            end
            # +0.0 and -0.0 must have distinct codes!
            codes[0].should_not eq(codes[1])
            # Repeated NaN maps to the exact same code!
            codes[2].should eq(codes[8])
          ensure
            res.release
          end
        ensure
          col64.release
        end

        # Float32: +0.0, -0.0, NaN
        f32_pattern = [0.0_f32, -0.0_f32, Float32::NAN, -1.5_f32]
        f32_rows = Array(Float32).new(40) { |i| f32_pattern[i % f32_pattern.size] }
        col32 = Float32Array.from_values(f32_rows, pool: pool)
        begin
          res = DictionaryEncoder.encode_primitive?(col32, pool: pool).not_nil!
          begin
            res.unique_count.should eq(4)
            dict = res.dictionary.as(Float32Array)
            codes = res.codes_ptr
            40.times do |i|
              got = dict.raw_value(codes[i].to_i32)
              got.unsafe_as(UInt32).should eq(f32_rows[i].unsafe_as(UInt32))
            end
            codes[0].should_not eq(codes[1])
            codes[2].should eq(codes[6])
          ensure
            res.release
          end
        ensure
          col32.release
        end
      end
    end

    it "aborts cleanly with zero MemoryPool leaks on high-cardinality, empty, all-null, and OOM" do
      with_checked_pool do |pool|
        # Empty
        empty_i = Int64Array.from_values([] of Int64, pool: pool)
        begin
          DictionaryEncoder.encode_primitive?(empty_i, pool: pool).should be_nil
        ensure
          empty_i.release
        end

        # All-null
        null_i = Int64Array.from_nullable(Array(Int64?).new(32, nil), pool: pool)
        begin
          DictionaryEncoder.encode_primitive?(null_i, pool: pool).should be_nil
        ensure
          null_i.release
        end

        # High cardinality (> 128 rows triggers pre-probe)
        hi_i = Int64Array.from_values(Array(Int64).new(500) { |i| i.to_i64 }, pool: pool)
        begin
          DictionaryEncoder.encode_primitive?(hi_i, pool: pool).should be_nil
        ensure
          hi_i.release
        end

        # Small high-cardinality (triggers main-loop abort)
        small_hi = UInt16Array.from_values(Array(UInt16).new(40) { |i| i.to_u16 }, pool: pool)
        begin
          DictionaryEncoder.encode_primitive?(small_hi, pool: pool).should be_nil
        ensure
          small_hi.release
        end
      end

      # OOM cleanup
      source_pool = MemoryPool.new
      col = Int64Array.from_values(Array(Int64).new(100) { |i| (i % 4).to_i64 }, pool: source_pool)
      begin
        with_checked_pool(limit_bytes: 512_i64) do |tight_pool|
          expect_raises(Arrow::MemoryLimitError) do
            DictionaryEncoder.encode_primitive?(col, pool: tight_pool)
          end
        end
      ensure
        col.release
        source_pool.used_bytes.should eq(0_i64)
        source_pool.trim_cache
      end
    end
  end
end
