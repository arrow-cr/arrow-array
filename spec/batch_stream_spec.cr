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
end
