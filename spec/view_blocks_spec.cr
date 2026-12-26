require "./spec_helper"

private def view_text(length : Int32, seed : Int32) : String
  String.build { |io| length.times { |i| io << ('a' + (i * 7 + seed) % 26) } }
end

describe "view array builders" do
  it "grow their payload blocks, so long columns stay in few buffers" do
    pool = Arrow::MemoryPool.new
    payload = Bytes.new(100_000) { |i| (i % 251).to_u8 }
    text = Arrow::Utf8ViewArrayBuilder.new(0, pool: pool)
    binary = Arrow::BinaryViewArrayBuilder.new(0, pool: pool)
    400.times do |i|
      payload[0] = (i % 256).to_u8
      text.append_bytes(payload)
      binary.append(payload)
    end
    strings = text.finish
    bytes = binary.finish
    # 40 MB: blocks of 64 KiB would be about 400 buffers.
    strings.data_buffers.size.should be <= 11
    bytes.data_buffers.size.should be <= 11
    {0, 1, 199, 399}.each do |i|
      payload[0] = (i % 256).to_u8
      strings.raw_bytes(i).should eq(payload)
      bytes.raw_bytes(i).should eq(payload)
    end
    strings.data_buffers.sum(&.byte_length).should eq(40_000_000)
    strings.release
    bytes.release
    pool.used_bytes.should eq(0)
  end

  it "keep an explicit block size" do
    builder = Arrow::BinaryViewArrayBuilder.new(0, block_size: 128)
    20.times { |i| builder.append(Bytes.new(64, i.to_u8)) }
    array = builder.finish
    array.data_buffers.size.should eq(10)
    array.to_a.should eq(Array.new(20) { |i| Bytes.new(64, i.to_u8) })
    array.release
  end

  it "build binary values in place" do
    builder = Arrow::BinaryViewArrayBuilder.new
    {0, 3, 12, 13, 40}.each { |size| builder.append_with_bytes(size) { |target| size.times { |i| target[i] = i.to_u8 } } }
    builder.append_nullable(nil)
    array = builder.finish
    array.to_a.should eq([0, 3, 12, 13, 40].map { |size| Bytes.new(size) { |i| i.to_u8 } } + [nil])
    array.release
  end
end

describe "view equality" do
  it "finds a difference at every position of every length" do
    (0..40).each do |length|
      value = view_text(length, length)
      texts = [value] + Array.new(length) { |i| value.sub(i, '!') }
      array = Arrow::Utf8ViewArray.from_values(texts)
      array.raw_equals_bytes?(0, value.to_slice).should be_true
      (1..length).each { |i| array.raw_equals_bytes?(i, value.to_slice).should be_false }
      array.raw_equals_bytes?(0, view_text(length + 1, length).to_slice).should be_false
      array.release
    end
  end
end

describe "Arrow::Decimal.parse" do
  it "gives the same digits however the text is spelled" do
    random = Random.new(11)
    2000.times do
      digits = random.rand(1..38)
      text = String.build { |io| digits.times { io << random.rand(10) } }
      scale = random.rand(0..digits)
      dotted = scale == 0 ? text : "#{text[0, digits - scale]}.#{text[digits - scale, scale]}"
      sign = {"", "-", "+"}.sample(random)
      expected = (sign == "-" ? "-" : "") + (text.lstrip('0').presence || "0")
      expected = "0" if expected == "-0"
      # Leading blanks take the general path, plain text the short one.
      {"#{sign}#{dotted}", " #{sign}#{dotted}"}.each do |spelling|
        Arrow::Decimal.parse(Int128, spelling, 38, scale).to_s.should eq(expected)
        Arrow::Decimal.parse(Arrow::Int256, spelling, 76, scale).to_s.should eq(expected)
      end
    end
  end

  it "rejects what does not fit or parse on either path" do
    {"", "-", ".", "+.", "1..2", "1.2.3", "1e5", "--1", "1-", "٣"}.each do |text|
      expect_raises(ArgumentError) { Arrow::Decimal.parse(Int32, text, 9, 2) }
    end
    expect_raises(Arrow::CastError, "overflows") { Arrow::Decimal.parse(Int32, "12345678.00", 9, 2) }
    expect_raises(Arrow::CastError, "exceeds scale") { Arrow::Decimal.parse(Int32, "1.234", 9, 2) }
    Arrow::Decimal.parse(Int32, "1.230", 9, 2).should eq(123)
    Arrow::Decimal.parse(Int32, "9999999.99", 9, 2).should eq(999_999_999)
    expect_raises(Arrow::CastError, "overflows") { Arrow::Decimal.parse(Int128, "1" + "0" * 38, 38, 0) }
    Arrow::Decimal.parse(Int128, "0" * 40 + "7", 38, 0).should eq(7)
  end
end
