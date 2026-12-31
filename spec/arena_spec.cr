require "./spec_helper"

private class CustomReleasable
  getter? released = false

  def release : Nil
    @released = true
  end
end

describe "Arrow::Arena and block-scoped array/batch/stream APIs" do
  it "releases all tracked arrays, batches, buffers, and custom releasables on exit" do
    pool = Arrow::MemoryPool.new
    custom = CustomReleasable.new

    total = Arrow::Arena.open(pool) do |arena|
      ids = arena.array([1_i64, 2_i64, 3_i64])
      ids.should be_a(Arrow::Int64Array)
      batch = arena.batch(region: ["east", "west", "east"], amount: [10.0, 25.0, 15.0])
      arena.track(Arrow::AlignedBuffer.allocate(256, pool: pool))
      arena.track(custom)
      pool.used_bytes.should be > 0
      batch.row_count + ids.length
    end

    total.should eq(6)
    custom.released?.should be_true
    pool.used_bytes.should eq(0)
  end

  it "supports keep and adopt to transfer ownership safely across arenas" do
    pool = Arrow::MemoryPool.new

    Arrow::Arena.open(pool) do |outer|
      escaped = Arrow::Arena.open(pool) do |inner|
        tmp = inner.array([1_i64, 2_i64])
        kept = inner.batch(x: [10.0, 20.0])
        # Retain into outer before inner closes, AND test keep on another batch
        adopted = outer.adopt(kept)
        adopted.row_count.should eq(2)
        tmp.length.should eq(2)
        inner.keep(inner.array(["survived"]))
      end

      outer.track(escaped)
      escaped.to_a.should eq(["survived"])
      pool.used_bytes.should be > 0
    end

    pool.used_bytes.should eq(0)
  end

  it "releases tracked resources on exception and rejects tracking after close" do
    pool = Arrow::MemoryPool.new
    closed_arena : Arrow::Arena? = nil

    expect_raises(Exception, "fail") do
      Arrow::Arena.open(pool) do |arena|
        closed_arena = arena
        arena.array([1_i64, 2_i64, 3_i64])
        raise "fail"
      end
    end

    pool.used_bytes.should eq(0)
    expect_raises(Arrow::Error) do
      closed_arena.not_nil!.array([1_i64])
    end
    pool.used_bytes.should eq(0)
  end

  it "supports block-scoped ColumnArray.from, RecordBatch.from, #use, and BatchStream helpers" do
    pool = Arrow::MemoryPool.new

    len = Arrow::ColumnArray.from(["a", "b", "c"], pool: pool) do |col|
      col.should be_a(Arrow::Utf8ViewArray)
      col.length
    end
    len.should eq(3)
    pool.used_bytes.should eq(0)

    fmt = Arrow::ColumnArray.from([12345_i128], Arrow::DataType.decimal128(10, 2), pool: pool) do |col|
      col.format_value(0)
    end
    fmt.should eq("123.45")
    pool.used_bytes.should eq(0)

    rows = Arrow::RecordBatch.from(a: [1_i64, 2_i64], b: [true, false], pool: pool) do |batch|
      batch.row_count
    end
    rows.should eq(2)
    pool.used_bytes.should eq(0)

    rows2 = Arrow::RecordBatch.from({pool: [1_i64, 2_i64]}, pool: pool) do |batch|
      batch.row_count
    end
    rows2.should eq(2)
    pool.used_bytes.should eq(0)

    # BatchStream#each_leased_batch and block collect_batches
    b1 = Arrow::RecordBatch.from(x: [1_i64, 2_i64], pool: pool)
    b2 = Arrow::RecordBatch.from(x: [3_i64], pool: pool)
    stream = Arrow::ArrayBatchStream.new(b1.schema, [b1, b2])
    sum = 0
    stream.each_leased_batch { |lease| sum += lease.row_count }
    sum.should eq(3)
    pool.used_bytes.should eq(0)

    b3 = Arrow::RecordBatch.from(x: [1_i64, 2_i64], pool: pool)
    stream2 = Arrow::ArrayBatchStream.new(b3.schema, [b3])
    count = stream2.collect_batches { |batches| batches.sum(&.row_count) }
    count.should eq(2)
    pool.used_bytes.should eq(0)
  end
end
