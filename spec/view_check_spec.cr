require "./spec_helper"

describe Arrow::ViewCheck do
  it "finds the first damaged view wherever it is" do
    rng = Random.new(12)
    data = {Bytes.new(300) { |i| (i % 26 + 97).to_u8 }, Bytes.new(40) { |i| (i % 10 + 48).to_u8 }}
    pointers = data.map(&.to_unsafe).to_a
    sizes = data.map(&.size.to_i64).to_a
    check = Arrow::ViewCheck.new(pointers.to_unsafe, sizes.to_unsafe, 2)
    long = ->(length : Int32, buffer : Int32, offset : Int32) do
      Arrow::StringView.make_outline(data[buffer].to_unsafe + offset, length, buffer, offset)
    end
    short = ->(length : Int32) { Arrow::StringView.make_inline(data[0].to_unsafe, length) }

    { {1.0, 1.0}, {0.0, 0.0}, {0.5, 0.5} }.each do |share, _|
      {1, 511, 512, 513, 1300}.each do |count|
        views = Array.new(count) do
          if rng.rand < share
            buffer = rng.rand(2)
            length = rng.rand(13..data[buffer].size)
            long.call(length, buffer, rng.rand(0..data[buffer].size - length))
          else
            short.call(rng.rand(0..12))
          end
        end
        check.first_invalid(views.to_unsafe, count).should be_nil

        row = rng.rand(count)
        good = views[row]
        # Every byte behind a short value, and each word of a long one, matters.
        damaged = [] of Arrow::StringView
        words = good.unsafe_as(StaticArray(UInt32, 4))
        change = ->(word : Int32, value : UInt32) do
          copy = words
          copy[word] = value
          damaged << copy.unsafe_as(Arrow::StringView)
        end
        change.call(0, UInt32::MAX)
        change.call(0, Int32::MAX.to_u32)
        if good.length <= 12
          (good.length...12).each { |i| change.call(1 + i // 4, words[1 + i // 4] | (1_u32 << (i % 4 * 8))) }
        else
          change.call(1, words[1] ^ 0x01000000)
          change.call(2, 2_u32)
          change.call(2, UInt32::MAX)
          change.call(3, 290_u32)
          change.call(3, UInt32::MAX)
        end
        damaged.each do |view|
          views[row] = view
          check.first_invalid(views.to_unsafe, count).should eq(row)
          check.problem(views.to_unsafe + row).should_not be_nil
        end
      end
    end
  end

  it "empties the views of null rows, also when the bitmap starts within a byte" do
    with_checked_pool do |pool|
      strings = Arrow::Utf8ViewArray.from_values(Array.new(100) { |i| "a value longer than a view #{i}" }, pool: pool)
      wide = Arrow::ValidityBitmap.from_bools(Array.new(105) { |i| i % 3 == 0 }, pool: pool)
      validity = wide.slice(5, 100)
      copy = Array.new(100, Arrow::StringView.new)
      Arrow::ViewCheck.copy_valid(strings.views_ptr, copy.to_unsafe, 100, validity)
      100.times do |i|
        expected = (i + 5) % 3 == 0 ? strings.views_ptr[i] : Arrow::StringView.new
        copy[i].unsafe_as(UInt128).should eq(expected.unsafe_as(UInt128))
      end
      {strings, wide, validity}.each(&.release)
    end
  end
end
