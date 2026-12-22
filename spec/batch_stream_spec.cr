require "./spec_helper"

describe Arrow::BatchStream do
  it "streams and releases remaining batches cleanly in ArrayBatchStream" do
    with_checked_pool do |pool|
      schema = Arrow::Schema.new([Arrow::Field.new("v", Arrow::DataType.int64, nullable: false)])
      b1 = Arrow::RecordBatch.new(schema, [Arrow::Int64Array.from_values([1_i64, 2_i64], pool: pool).as(Arrow::ColumnArray)])
      b2 = Arrow::RecordBatch.new(schema, [Arrow::Int64Array.from_values([3_i64], pool: pool).as(Arrow::ColumnArray)])

      stream = Arrow::ArrayBatchStream.new(schema, [b1, b2])
      rows = [] of Int64?
      stream.each_batch do |b|
        begin
          rows.concat(b[0].as(Arrow::Int64Array).to_a)
        ensure
          b.release
        end
      end
      rows.should eq([1_i64, 2_i64, 3_i64])

      # Early close releases unconsumed batches with zero leaks
      b3 = Arrow::RecordBatch.new(schema, [Arrow::Int64Array.from_values([10_i64], pool: pool).as(Arrow::ColumnArray)])
      b4 = Arrow::RecordBatch.new(schema, [Arrow::Int64Array.from_values([20_i64], pool: pool).as(Arrow::ColumnArray)])
      stream2 = Arrow::ArrayBatchStream.new(schema, [b3, b4])
      first = stream2.next_batch.not_nil!
      first.row_count.should eq(1)
      first.release
      stream2.close
      stream2.next_batch.should be_nil
    end
  end

  it "streams and releases unconsumed batch cleanly in SingleBatchStream" do
    with_checked_pool do |pool|
      schema = Arrow::Schema.new([Arrow::Field.new("v", Arrow::DataType.int64, nullable: false)])
      b1 = Arrow::RecordBatch.new(schema, [Arrow::Int64Array.from_values([42_i64], pool: pool).as(Arrow::ColumnArray)])

      s1 = Arrow::SingleBatchStream.new(schema, b1)
      got = s1.collect_batches
      got.size.should eq(1)
      got[0][0].as(Arrow::Int64Array).to_a.should eq([42_i64])
      got.each(&.release)

      # Unconsumed batch released on close
      b2 = Arrow::RecordBatch.new(schema, [Arrow::Int64Array.from_values([99_i64], pool: pool).as(Arrow::ColumnArray)])
      s2 = Arrow::SingleBatchStream.new(schema, b2)
      s2.close
      s2.next_batch.should be_nil

      # Empty SingleBatchStream
      s3 = Arrow::SingleBatchStream.new(schema, nil)
      s3.collect_batches.should be_empty
    end
  end

  it "isolates caller array mutations in ArrayBatchStream" do
    with_checked_pool do |pool|
      schema = Arrow::Schema.new([Arrow::Field.new("v", Arrow::DataType.int64, nullable: false)])
      b1 = Arrow::RecordBatch.new(schema, [Arrow::Int64Array.from_values([1_i64], pool: pool).as(Arrow::ColumnArray)])
      caller_arr = [b1]
      stream = Arrow::ArrayBatchStream.new(schema, caller_arr)
      caller_arr.clear

      got = stream.next_batch.not_nil!
      got.row_count.should eq(1)
      got.release
      stream.next_batch.should be_nil
      stream.close
    end
  end

  it "supports scoped with_batches iterator combinators and delegated LeasedBatch API" do
    with_checked_pool do |pool|
      schema = Arrow::Schema.new([
        Arrow::Field.new("id", Arrow::DataType.int64, nullable: false),
      ])

      make_stream = -> do
        batches = [
          Arrow::RecordBatch.new(schema, [Arrow::Int64Array.from_values([1_i64], pool: pool).as(Arrow::ColumnArray)]),
          Arrow::RecordBatch.new(schema, [Arrow::Int64Array.from_values([2_i64, 3_i64], pool: pool).as(Arrow::ColumnArray)]),
          Arrow::RecordBatch.new(schema, [Arrow::Int64Array.from_values([4_i64, 5_i64, 6_i64], pool: pool).as(Arrow::ColumnArray)]),
          Arrow::RecordBatch.new(schema, [Arrow::Int64Array.from_values([7_i64, 8_i64, 9_i64, 10_i64], pool: pool).as(Arrow::ColumnArray)]),
        ]
        Arrow::ArrayBatchStream.new(schema, batches)
      end

      # map(&.row_count).sum
      total_rows = make_stream.call.with_batches do |cursor|
        cursor.schema.should eq(schema)
        cursor.map(&.row_count).sum
      end
      total_rows.should eq(10)

      # select + map
      large_counts = make_stream.call.with_batches do |cursor|
        cursor.select { |b| b.row_count >= 3 }.map(&.row_count).to_a
      end
      large_counts.should eq([3, 4])

      # skip + first(n)
      mid = make_stream.call.with_batches do |cursor|
        cursor.skip(1).first(2).map(&.row_count).to_a
      end
      mid.should eq([2, 3])

      # any? (early exit closes stream cleanly)
      has_three = make_stream.call.with_batches do |cursor|
        cursor.any? { |b| b.row_count == 3 }
      end
      has_three.should be_true

      # find (extracting value while lease is active)
      found_first_val = make_stream.call.with_batches do |cursor|
        if lease = cursor.find { |b| b.row_count == 3 }
          lease["id"].as(Arrow::Int64Array)[0]
        end
      end
      found_first_val.should eq(4_i64)

      # take_while (early exit)
      tw = make_stream.call.with_batches do |cursor|
        cursor.take_while { |b| b.row_count < 3 }.map(&.row_count).to_a
      end
      tw.should eq([1, 2])

      # with_index
      indexed = make_stream.call.with_batches do |cursor|
        cursor.with_index.map { |b, idx| {idx, b.row_count} }.to_a
      end
      indexed.should eq([{0, 1}, {1, 2}, {2, 3}, {3, 4}])

      # size (Iterator#size consumes and closes cleanly)
      make_stream.call.with_batches(&.size).should eq(4)

      # empty? on non-empty and empty streams
      make_stream.call.with_batches(&.empty?).should be_false
      Arrow::SingleBatchStream.new(schema, nil).with_batches(&.empty?).should be_true

      # break inside iteration
      seen = [] of Int32
      make_stream.call.with_batches do |cursor|
        cursor.each do |b|
          seen << b.row_count
          break if b.row_count == 2
        end
      end
      seen.should eq([1, 2])

      # Raised exception inside block releases current lease and closes stream
      expect_raises(Exception, "boom") do
        make_stream.call.with_batches do |cursor|
          cursor.each do |b|
            raise "boom" if b.row_count == 2
          end
        end
      end

      # Delegated LeasedBatch methods (schema, columns, physical_row_count, column_count,
      # selection, ops, empty?, filtered?, changelog?, [], project, slice)
      make_stream.call.with_batches do |cursor|
        lease = cursor.next.as(Arrow::LeasedBatch)
        lease.active?.should be_true
        lease.schema.should eq(schema)
        lease.columns.size.should eq(1)
        lease.row_count.should eq(1)
        lease.physical_row_count.should eq(1)
        lease.column_count.should eq(1)
        lease.selection.should be_nil
        lease.ops.should be_nil
        lease.empty?.should be_false
        lease.filtered?.should be_false
        lease.changelog?.should be_false
        lease[0].as(Arrow::Int64Array)[0].should eq(1_i64)
        lease["id"].as(Arrow::Int64Array)[0].should eq(1_i64)

        proj = lease.project([0])
        proj.row_count.should eq(1)
        proj.release

        sl = lease.slice(0, 1)
        sl.row_count.should eq(1)
        sl.release
      end
    end
  end

  it "invalidates stale LeasedBatch handles and supports take and retain ownership transfer" do
    with_checked_pool do |pool|
      schema = Arrow::Schema.new([Arrow::Field.new("v", Arrow::DataType.int64, nullable: false)])

      make_stream = -> do
        batches = [
          Arrow::RecordBatch.new(schema, [Arrow::Int64Array.from_values([10_i64], pool: pool).as(Arrow::ColumnArray)]),
          Arrow::RecordBatch.new(schema, [Arrow::Int64Array.from_values([20_i64, 30_i64], pool: pool).as(Arrow::ColumnArray)]),
          Arrow::RecordBatch.new(schema, [Arrow::Int64Array.from_values([40_i64], pool: pool).as(Arrow::ColumnArray)]),
        ]
        Arrow::ArrayBatchStream.new(schema, batches)
      end

      # Stale leases from to_a raise Arrow::Error
      stale_all = make_stream.call.with_batches(&.to_a)
      stale_all.size.should eq(3)
      stale_all.each do |lease|
        lease.active?.should be_false
        expect_raises(Arrow::Error) { lease.row_count }
        expect_raises(Arrow::Error) { lease.batch }
      end

      # Stale lease from cons(2): first element expired as soon as second is pulled
      expect_raises(Arrow::Error) do
        make_stream.call.with_batches do |cursor|
          cursor.cons(2).each do |pair|
            pair[0].row_count
          end
        end
      end

      # Stale lease from max_by (expired when cursor advances / exits)
      stale_max = make_stream.call.with_batches do |cursor|
        cursor.max_by(&.row_count)
      end
      stale_max.active?.should be_false
      expect_raises(Arrow::Error) { stale_max.row_count }

      # Escaped lease after block exit raises Arrow::Error
      escaped : Arrow::LeasedBatch? = nil
      make_stream.call.with_batches do |cursor|
        escaped = cursor.first(1).to_a.first
      end
      escaped.not_nil!.active?.should be_false
      expect_raises(Arrow::Error) { escaped.not_nil![0] }

      # map(&.take).to_a transfers ownership out with zero extra refcount bump
      taken = make_stream.call.with_batches do |cursor|
        cursor.map do |lease|
          b = lease.take
          lease.active?.should be_false
          expect_raises(Arrow::Error) { lease.row_count }
          b
        end.to_a
      end
      begin
        taken.map(&.row_count).should eq([1, 2, 1])
        taken[1][0].as(Arrow::Int64Array).to_a.should eq([20_i64, 30_i64])
      ensure
        taken.each(&.release)
      end

      # map(&.retain).to_a keeps lease active during step and returns owned handles
      retained = make_stream.call.with_batches do |cursor|
        cursor.map do |lease|
          b = lease.retain
          lease.active?.should be_true
          lease.row_count.should eq(b.row_count)
          b
        end.to_a
      end
      begin
        retained.map(&.row_count).should eq([1, 2, 1])
        retained[0][0].as(Arrow::Int64Array).to_a.should eq([10_i64])
      ensure
        retained.each(&.release)
      end
    end
  end

  it "recycles slabs before pulling next batch under tight MemoryPool limit_bytes" do
    # Each batch allocates one 1024-byte Int64 buffer (128 * 8 = 1024 bytes).
    # With limit_bytes = 1024, peak memory CANNOT exceed 1 batch at a time!
    with_checked_pool(limit_bytes: 1024_i64) do |pool|
      schema = Arrow::Schema.new([Arrow::Field.new("x", Arrow::DataType.int64, nullable: false)])
      producer = GeneratorBatchStream.new(schema, pool, count: 10, rows_per_batch: 128)

      total_sum = producer.with_batches do |cursor|
        cursor.map do |lease|
          arr = lease[0].as(Arrow::Int64Array)
          arr.compact_map { |v| v }.sum
        end.sum
      end

      expected = (0...10).sum { |b| (0...128).sum { |r| (b * 1000 + r).to_i64 } }
      total_sum.should eq(expected)
      pool.peak_bytes.should eq(1024_i64)
      pool.slab_hits.should be >= 9_i64
    end
  end
end

private class GeneratorBatchStream
  include Arrow::BatchStream

  getter schema : Arrow::Schema
  @pool : Arrow::MemoryPool
  @remaining : Int32
  @rows_per_batch : Int32
  @batch_index : Int32 = 0

  def initialize(@schema : Arrow::Schema, @pool : Arrow::MemoryPool, count : Int32, @rows_per_batch : Int32)
    @remaining = count
  end

  def next_batch : Arrow::RecordBatch?
    return nil if @remaining <= 0
    @remaining -= 1
    b_idx = @batch_index
    @batch_index += 1

    buf = Arrow::AlignedBuffer.allocate(@rows_per_batch.to_i64 * 8_i64, pool: @pool, zero: false)
    ptr = buf.as_ptr(Int64)
    @rows_per_batch.times { |r| ptr[r] = (b_idx * 1000 + r).to_i64 }
    col = Arrow::Int64Array.new(buf, @rows_per_batch, nil)
    Arrow::RecordBatch.new(@schema, [col] of Arrow::ColumnArray)
  end

  def close : Nil
    @remaining = 0
  end
end
