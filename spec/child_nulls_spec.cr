require "./spec_helper"

private alias DT = Arrow::DataType
private alias F = Arrow::Field

# A dense union, a sparse union, and run-end encoded columns of three rows, the second null.
private def derived_nulls(pool : Arrow::MemoryPool) : Array(Arrow::ColumnArray)
  ints = -> { Arrow::Int32Array.from_nullable([1, nil, 3], pool: pool).as(Arrow::ColumnArray) }
  members = [F.new("a", DT.int32)]
  zeros = Arrow::AlignedBuffer.allocate(3, pool: pool, zero: true)
  offsets = Arrow::Int32Array.from_values([0, 1, 2], pool: pool).values
  ends = Arrow::Int32Array.from_values([1, 2, 3], pool: pool)
  [
    Arrow::UnionArray.new(zeros, [ints.call], 3, DT.union(members, Arrow::UnionMode::Dense, [0_i8]), offsets),
    Arrow::UnionArray.new(zeros.retain, [ints.call], 3, DT.union(members, Arrow::UnionMode::Sparse, [0_i8])),
    Arrow::RunEndEncodedArray.new(ends, ints.call, 3),
  ] of Arrow::ColumnArray
end

# Neither unions nor run-end encoded arrays have nulls of their own in the format, so a field
# that is not nullable allows those of their children.
describe "Non-nullable unions and run-end encoded columns" do
  it "may have children with nulls in a batch, a projection, and a struct" do
    with_checked_pool do |pool|
      derived_nulls(pool).each do |column|
        column.null_count.should eq(1)
        column.own_null_count.should eq(0)
        type = column.data_type
        schema = Arrow::Schema.new([F.new("c", type, nullable: false)])
        batch = Arrow::RecordBatch.new(schema, [column] of Arrow::ColumnArray)
        projected = batch.project_with_schema([0], schema)
        projected.validate!(values: true)
        projected.release

        struct_type = DT.struct_type([F.new("c", type, nullable: false)])
        nested = Arrow::StructArray.new(["c"], [batch[0]] of Arrow::ColumnArray, 3, nil, struct_type)
        nested.validate!(values: true)
        list_type = DT.list(F.new("item", type, nullable: false))
        ends = Arrow::Int32Array.from_values([0, 3], pool: pool).values
        list = Arrow::ListArray.new(ends, batch[0], 1, nil, 0, list_type)
        list.validate!(values: true)
        ends.release
        batch.release
      end
    end
  end

  it "still refuses nulls of other columns" do
    with_checked_pool do |pool|
      values = Arrow::Int32Array.from_nullable([1, nil, 3], pool: pool)
      values.own_null_count.should eq(1)
      schema = Arrow::Schema.new([F.new("c", DT.int32, nullable: false)])
      expect_raises(Arrow::SchemaError, /Non-nullable column "c" contains 1 null/) do
        Arrow::RecordBatch.new(schema, [values] of Arrow::ColumnArray)
      end
      values.release
    end
  end
end
