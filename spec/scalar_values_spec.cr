require "./spec_helper"

private def i256(text : String) : Arrow::Int256
  Arrow::Decimal.parse(Arrow::Int256, text, 76, 0)
end

describe Arrow::Int256 do
  it "adds, subtracts, and multiplies exactly, raising when 256 bits do not suffice" do
    a = i256("1234567890123456789012345678901234567890")
    b = i256("-987654321098765432109876543210")
    (a + b).to_s.should eq("1234567889135802467913580246791358024680")
    (a - b).to_s.should eq("1234567891111111110111111111011111111100")
    (a * b).to_s.should eq("-1219326311370217952261850327337448559633622923332237463801111263526900")
    (a * Arrow::Int256.zero).should eq(0)

    max = Arrow::Int256::MAX
    min = Arrow::Int256::MIN
    max.to_s.should eq("57896044618658097711785492504343953926634992332820282019728792003956564819967")
    min.to_s.should eq("-57896044618658097711785492504343953926634992332820282019728792003956564819968")
    one = Arrow::Int256.new(1)
    expect_raises(OverflowError) { max + one }
    expect_raises(OverflowError) { min - one }
    expect_raises(OverflowError) { -min }
    expect_raises(OverflowError) { min.abs }
    expect_raises(OverflowError) { max * Arrow::Int256.new(2) }
    (max &+ one).should eq(min)
    (min &- one).should eq(max)
    min.wrapping_negate.should eq(min)
    (min * one).should eq(min)
  end

  it "divides towards zero" do
    a = i256("-100000000000000000000000000000000000000000000000007")
    b = i256("10000000000000000000000000")
    a.tdiv(b).to_s.should eq("-10000000000000000000000000")
    a.remainder(b).should eq(-7)
    a.tdivmod(-b).should eq({i256("10000000000000000000000000"), Arrow::Int256.new(-7)})
    expect_raises(DivisionByZeroError) { a.tdiv(Arrow::Int256.zero) }
    expect_raises(OverflowError) { Arrow::Int256::MIN.tdiv(Arrow::Int256.new(-1)) }
    Arrow::Int256::MIN.remainder(Arrow::Int256.new(-1)).should eq(0)
  end

  it "compares, converts, and rounds to Float64 correctly" do
    values = ["-1" + "0" * 60, "-5", "0", "7", "340282366920938463463374607431768211456"].map { |text| i256(text) }
    values.shuffle(Random.new(1)).sort!.should eq(values)
    values.last.to_i128!.should eq(0)
    expect_raises(OverflowError) { values.last.to_i128 }
    expect_raises(OverflowError) { Arrow::Int256.new(1_i64 << 40).to_i32 }
    values[1].to_i32.should eq(-5)
    values[1].to_i64.should eq(-5)
    # Exactly between two floats, and just above: only the second one rounds up.
    Arrow::Int256.new((1_i128 << 100) + (1_i128 << 47)).to_f64.should eq(2.0 ** 100)
    Arrow::Int256.new((1_i128 << 100) + (1_i128 << 47) + 1).to_f64.should eq((2.0 ** 100).next_float)
    Arrow::Int256::MIN.to_f64.should eq(-(2.0 ** 255))
    Arrow::Int256.zero.to_f64.should eq(0.0)
  end

  it "is stored little-endian and reads and writes big-endian bytes" do
    value = Arrow::Int256.new(-2)
    pointerof(value).as(UInt8*).to_slice(32).to_a.should eq([0xFE_u8] + [0xFF_u8] * 31)
    value.to_big_endian.to_a.should eq([0xFF_u8] * 31 + [0xFE_u8])
    Arrow::Int256.from_big_endian(Bytes[0xFF, 0x7F]).should eq(-129)
    Arrow::Int256.from_big_endian(Bytes[0x01, 0x00]).should eq(256)
    Arrow::Int256.from_big_endian(Bytes.empty).should eq(0)
    Arrow::Int256.from_big_endian(Bytes.new(40, 0xFF_u8)).should eq(-1)
    expect_raises(ArgumentError) { Arrow::Int256.from_big_endian(Bytes.new(33, 1_u8)) }
    Arrow::Int256.pow10(76).to_s.should eq("1" + "0" * 76)
    expect_raises(ArgumentError) { Arrow::Int256.pow10(77) }
  end
end

describe Arrow::Float16 do
  it "compares with other numbers by value" do
    half = Arrow::Float16.new(1.5)
    (half == 1.5).should be_true
    (1.5 == half).should be_true
    (half == 1).should be_false
    (Arrow::Float16.zero == 0).should be_true
    (0 == -Arrow::Float16.zero).should be_true
    (half > 1 && half < 2_u8 && half <= 1.5_f32).should be_true
    (half <=> 2).should eq(-1)
    (2 <=> half).should eq(1)
    nan = Arrow::Float16.new(Float64::NAN)
    (nan == 0 || 0 == nan || nan == Float64::NAN).should be_false
    (nan <=> 0).should be_nil
    (nan < 0 || nan >= 0).should be_false
    [half, Arrow::Float16.new(2)].index(2).should eq(1)
    {1.5 => "found"}.has_key?(half.to_f64).should be_true
  end

  it "converts every bit pattern to Float32 and Float64 and back" do
    65536.times do |bits|
      half = Arrow::Float16.from_bits(bits.to_u16)
      half.to_f32.to_f64.should eq(half.to_f64) unless half.nan?
      Arrow::Float16.new(half.to_f64).bits.should eq(bits) unless half.nan?
      Arrow::Float16.new(half.to_f64).nan?.should be_true if half.nan?
    end
    Arrow::Float16.from_bits(0x3555_u16).to_f64.should eq(0.333251953125)
    Arrow::Float16.from_bits(0x0001_u16).to_f64.should eq(2.0 ** -24)
  end

  it "rounds to nearest, ties to even, and overflows to infinity" do
    Arrow::Float16.new(1.0 + 2.0 ** -11).bits.should eq(0x3C00)
    Arrow::Float16.new(1.0 + 3 * 2.0 ** -11).bits.should eq(0x3C02)
    Arrow::Float16.new((1.0 + 2.0 ** -11).next_float).bits.should eq(0x3C01)
    Arrow::Float16.new(65519.99).bits.should eq(0x7BFF)
    Arrow::Float16.new(65520.0).infinite?.should be_true
    Arrow::Float16.new(2.0 ** -25).bits.should eq(0)
    Arrow::Float16.new((2.0 ** -25).next_float).bits.should eq(1)
    Arrow::Float16.new(-0.0).bits.should eq(0x8000)
  end

  it "compares like a float" do
    nan = Arrow::Float16.new(Float64::NAN)
    (nan == nan).should be_false
    (nan <=> nan).should be_nil
    Arrow::Float16.new(-0.0).should eq(Arrow::Float16.zero)
    Arrow::Float16.new(-0.0).hash.should eq(Arrow::Float16.zero.hash)
    (Arrow::Float16.new(1.5) < Arrow::Float16.new(2)).should be_true
    Arrow::Float16.new(1.5).to_s.should eq("1.5")
  end
end

describe Arrow::Decimal do
  it "formats and parses all four widths alike" do
    [{"-123.45", 5, 2}, {"0.00", 9, 2}, {"-0.00012", 2, 5}, {"1200", 2, -2}, {"999999999", 9, 0}].each do |text, precision, scale|
      Arrow::Decimal.format(Arrow::Decimal.parse(Int32, text, precision, scale), scale).should eq(text)
      Arrow::Decimal.format(Arrow::Decimal.parse(Int64, text, precision, scale), scale).should eq(text)
      Arrow::Decimal.format(Arrow::Decimal.parse(Int128, text, precision, scale), scale).should eq(text)
      Arrow::Decimal.format(Arrow::Decimal.parse(Arrow::Int256, text, precision, scale), scale).should eq(text)
    end
    wide = "-" + "9" * 40 + "." + "9" * 36
    Arrow::Decimal.format(Arrow::Decimal.parse(Arrow::Int256, wide, 76, 36), 36).should eq(wide)
    Arrow::Decimal.format(Int32::MIN, 3).should eq("-2147483.648")
  end

  it "rejects values that do not fit the type" do
    expect_raises(Arrow::CastError, /overflows Decimal32\(4, 1\)/) { Arrow::Decimal.parse(Int32, "1000.0", 4, 1) }
    expect_raises(Arrow::CastError) { Arrow::Decimal.parse(Arrow::Int256, "1" + "0" * 76, 76, 0) }
    expect_raises(Arrow::CastError) { Arrow::Decimal.parse(Int64, "0.123", 10, 2) }
    expect_raises(ArgumentError) { Arrow::Decimal.parse(Int32, "1", 10, 0) }
    expect_raises(ArgumentError) { Arrow::Decimal.parse(Int32, "1x", 5, 0) }
  end
end
