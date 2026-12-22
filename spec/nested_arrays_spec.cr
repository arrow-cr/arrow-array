require "./spec_helper"

include Arrow

describe "Nested & Encoded Arrow Arrays" do
  describe ListArray do
    it "builds, slices, handles nulls/empty lists, and releases with zero leaks" do
      with_checked_pool do |pool|
        list = ListArray.from_int64_lists(
          [
            [10_i64, 20_i64],
            [] of Int64,
            nil,
            [30_i64, 40_i64, 50_i64],
          ],
          pool: pool
        )

        begin
          list.length.should eq(4)
          list.null_count.should eq(1)
          list.data_type.should eq(DataType.list(DataType.int64))
          list.valid?(0).should be_true
          list.valid?(1).should be_true
          list.null?(2).should be_true
          list.valid?(3).should be_true

          list.value_range(0).should eq({0, 2})
          list.value_range(1).should eq({2, 2})
          list.value_range(2).should eq({2, 2})
          list.value_range(3).should eq({2, 5})

          s0 = list.list_slice(0).as(Int64Array)
          begin
            s0.to_a.should eq([10_i64, 20_i64])
          ensure
            s0.release
          end

          list.list_slice?(2).should be_nil

          s3 = list.list_slice(3).as(Int64Array)
          begin
            s3.to_a.should eq([30_i64, 40_i64, 50_i64])
          ensure
            s3.release
          end

          sliced = list.slice(1, 3)
          begin
            sliced.length.should eq(3)
            sliced.offset.should eq(1)
            sliced.null_count.should eq(1)
            sliced.valid?(0).should be_true
            sliced.null?(1).should be_true
            sliced.valid?(2).should be_true
            sliced.value_range(2).should eq({2, 5})

            sub = sliced.list_slice(2).as(Int64Array)
            begin
              sub.to_a.should eq([30_i64, 40_i64, 50_i64])
            ensure
              sub.release
            end
          ensure
            sliced.release
          end
        ensure
          list.release
        end
      end
    end
  end

  describe StructArray do
    it "supports named and indexed child access, zero-copy slicing, builder, and clean release" do
      with_checked_pool do |pool|
        c_id = Int64Array.from_values([1_i64, 2_i64, 3_i64, 4_i64], pool: pool)
        c_name = Utf8ViewArray.from_nullable(["alice", "bob", nil, "diana_long_name_value"], pool: pool)
        validity = ValidityBitmap.from_bools([true, true, false, true], pool: pool)

        sa = StructArray.new(
          ["id", "name"],
          [c_id.as(ColumnArray), c_name.as(ColumnArray)],
          4,
          validity
        )
        begin
          sa.length.should eq(4)
          sa.field_count.should eq(2)
          sa.null_count.should eq(1)
          sa.valid?(0).should be_true
          sa.null?(2).should be_true
          sa.data_type.should eq(DataType.struct_type([{"id", DataType.int64}, {"name", DataType.utf8_view}]))

          sa.child("id").as(Int64Array).to_a.should eq([1_i64, 2_i64, 3_i64, 4_i64])
          sa.child(1).as(Utf8ViewArray).to_a.should eq(["alice", "bob", nil, "diana_long_name_value"])

          sliced = sa.slice(1, 3)
          begin
            sliced.length.should eq(3)
            sliced.null_count.should eq(1)
            sliced.null?(1).should be_true
            sliced.child("id").as(Int64Array).to_a.should eq([2_i64, 3_i64, 4_i64])
            sliced.child("name").as(Utf8ViewArray).to_a.should eq(["bob", nil, "diana_long_name_value"])
          ensure
            sliced.release
          end
        ensure
          sa.release
        end

        sb = StructArrayBuilder.new(["a", "b"], 4, pool: pool)
        sb.append_valid
        sb.append_null
        sb.append_valid
        ca = Int32Array.from_values([1_i32, 2_i32, 3_i32], pool: pool)
        cb = Utf8ViewArray.from_values(["x", "y", "z"], pool: pool)
        built = sb.finish([ca, cb] of ColumnArray)
        built.length.should eq(3)
        built.null_count.should eq(1)
        built.null?(1).should be_true
        built.release
      end
    end
  end

  describe MapArray do
    it "builds and slices MapArray with nulls and empty entries" do
      with_checked_pool do |pool|
        mb = MapArrayBuilder.new(4, pool: pool)
        mb.append_map(2)
        mb.append_null
        mb.append_map(0)
        mb.append_map(1)
        mk = Utf8ViewArray.from_values(["k1", "k2", "k3"], pool: pool)
        mv = Int64Array.from_values([10_i64, 20_i64, 30_i64], pool: pool)
        map_arr = mb.finish(mk, mv)
        map_arr.length.should eq(4)
        map_arr.null_count.should eq(1)
        map_arr.data_type.should eq(DataType.map(DataType.utf8_view, DataType.int64))
        map_arr.map_length(0).should eq(2)
        map_arr.map_length(1).should eq(0)
        map_arr.map_length(2).should eq(0)
        map_arr.map_length(3).should eq(1)
        map_arr.map_slice?(1).should be_nil

        s0 = map_arr.map_slice(0)
        s0.child("key").as(Utf8ViewArray).to_a.should eq(["k1", "k2"])
        s0.child("value").as(Int64Array).to_a.should eq([10_i64, 20_i64])
        s0.release

        sliced = map_arr.slice(1, 3)
        sliced.null?(0).should be_true
        sliced.map_length(2).should eq(1)
        sliced.release
        map_arr.release
      end
    end
  end

  describe DictionaryArray do
    it "encodes/decodes Utf8ViewArray with nulls, slicing, and high compression ratio" do
      with_checked_pool do |pool|
        palette = [
          "us-east-1-production-cluster",
          "eu-west-1-production-cluster",
          "ap-south-1-staging-cluster",
          "short",
        ]
        raw_items = Array(String?).new(1_000) do |i|
          (i % 25 == 0) ? nil : palette[i % palette.size]
        end

        src = Utf8ViewArray.from_nullable(raw_items, pool: pool)
        begin
          dict = DictionaryArray.encode(src, pool: pool)
          begin
            dict.length.should eq(1_000)
            dict.dictionary_size.should eq(palette.size)
            dict.null_count.should eq(40)
            dict.data_type.should eq(DataType.dictionary(DataType.int32, DataType.utf8_view))
            dict.compression_ratio.should be > 5.0

            dict.null?(0).should be_true
            dict.value_string_at?(0).should be_nil
            dict.value_string_at(1).should eq("eu-west-1-production-cluster")
            dict.key_at(1).should eq(dict.key_at(5))

            decoded = dict.decode_utf8(pool: pool)
            begin
              decoded.to_a.should eq(raw_items)
            ensure
              decoded.release
            end

            sliced = dict.slice(24, 4)
            begin
              sliced.length.should eq(4)
              sliced.valid?(0).should be_true
              sliced.null?(1).should be_true
              sliced.value_string_at(0).should eq(raw_items[24])
              sliced.value_string_at?(1).should be_nil
              sliced.value_string_at(2).should eq(raw_items[26])
              sliced.value_string_at(3).should eq(raw_items[27])
            ensure
              sliced.release
            end
          ensure
            dict.release
          end
        ensure
          src.release
        end
      end
    end
  end
end
