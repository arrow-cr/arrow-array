require "./spec_helper"

private alias DT = Arrow::DataType
private alias D = Arrow::Decimal

private def int256(text : String) : Arrow::Int256
  negative = text.starts_with?('-')
  value = text.lchop('-').each_char.reduce(Arrow::Int256.new(0)) { |sum, char| sum * Arrow::Int256.new(10) + Arrow::Int256.new(char.to_i) }
  negative ? Arrow::Int256.new(0) - value : value
end

describe Arrow::Decimal do
  it "tells which decimal type holds a column" do
    D.type_of(DT.int8).should eq(DT.decimal128(3))
    D.type_of(DT.uint64).should eq(DT.decimal128(20))
    D.type_of(DT.decimal64(9, 3)).should eq(DT.decimal64(9, 3))
    D.type_of(DT.float64).should be_nil
    D.type_like(DT.decimal32(9, 2), 5, -3).should eq(DT.decimal32(5, -3))
    {DT.decimal32 => 9, DT.decimal64 => 18, DT.decimal128 => 38, DT.decimal256 => 76}.each do |type, precision|
      D.max_precision(type).should eq(precision)
    end
    expect_raises(Arrow::TypeError) { D.max_precision(DT.int32) }
    expect_raises(Arrow::TypeError) { D.type_like(DT.int32, 1, 0) }
  end

  it "widens and narrows columns, and names the first value that does not fit" do
    with_checked_pool do |pool|
      column = Arrow::Int32Array.from_nullable([125, nil, -7], pool: pool, data_type: DT.decimal32(5, 2))
      wide = D.to_decimal128(column, pool)
      wide.data_type.should eq(DT.decimal128(5, 2))
      {wide.raw_value(0), wide.null?(1), wide.raw_value(2)}.should eq({125, true, -7})
      widest = D.to_decimal256(column, pool)
      widest.data_type.should eq(DT.decimal256(5, 2))
      widest.raw_value(2).should eq(Arrow::Int256.new(-7))
      {wide, widest}.each do |source|
        back = D.to_storage(source, DT.decimal32(3, 2), pool) { |_, _| raise "fits" }
        back.as(Arrow::Int32Array).to_a.should eq([125, nil, -7])
        back.release
        expect_raises(OverflowError, "0: 125") do
          D.to_storage(source, DT.decimal32(2, 2), pool) { |row, value| raise OverflowError.new("#{row}: #{value}") }
        end
        expect_raises(ArgumentError, "scale") { D.to_storage(source, DT.decimal32(3, 1), pool) { |_, _| raise "fits" } }
      end
      {widest, wide, column}.each(&.release)
    end
  end

  it "gives the nearest float for every scale" do
    D.to_float(155_i128, 2, Float64).should eq(1.55)
    D.to_float(155_i128, -2, Float32).should eq(15500_f32)
    D.to_float(9007199254740993_i128, 0, Float64).should eq(9007199254740992.0)
    D.to_float(9007199254740993_i128, 20, Float64).should eq(9007199254740993e-20)
    D.to_float(3_i128, 127, Float64).should eq(3e-127)
    D.to_float(3_i128, -128, Float64).should eq(3e128)
    # Beyond the range: infinity, or zero of the same sign.
    D.to_float(-3_i128, -128, Float32).should eq(-Float32::INFINITY)
    D.to_float(int256("9" * 61), 1, Float32).should eq(Float32::INFINITY)
    D.to_float(int256("9" * 40), 100, Float32).should eq(0_f32)
    (1 / D.to_float(-3_i128, 127, Float32)).should eq(-Float32::INFINITY)
  end

  it "converts columns to Float64 by value" do
    with_checked_pool do |pool|
      {DT.decimal64(18, 2) => 1.25, DT.int64 => 125.0}.each do |type, expected|
        column = Arrow::Int64Array.from_nullable([125_i64, nil], pool: pool, data_type: type)
        floats = D.to_float64(column, pool)
        floats.to_a.should eq([expected, nil])
        {floats, column}.each(&.release)
      end
      stamps = Arrow::Int64Array.from_values([1_i64], pool: pool, data_type: DT.timestamp(Arrow::TimeUnit::Second))
      expect_raises(Arrow::TypeError) { D.to_float64(stamps, pool) }
      stamps.release
    end
  end
end

describe "Arrow::Int256 decimal scaling" do
  it "multiplies through 512 bits" do
    a = int256("9" * 76)
    a.mul_pow10(a, 0).should be_nil
    a.mul_pow10(a, -76).should eq(int256("9" * 75 + "8"))
    a.mul_pow10(a, -76, half_up: true).should eq(int256("9" * 75 + "8"))
    a.mul_pow10(int256("-5"), -1).should eq(int256("-4" + "9" * 75))
    a.mul_pow10(int256("-5"), -1, half_up: true).should eq(int256("-5" + "0" * 75))
    a.mul_pow10(a, -152).should eq(int256("0"))
    a.mul_pow10(a, -152, half_up: true).should eq(int256("1"))
    a.mul_pow10(a, -155, half_up: true).should eq(int256("0"))
  end

  it "divides after scaling the dividend" do
    int256("1").div_pow10(int256("3"), 50).should eq(int256("3" * 50))
    int256("2").div_pow10(int256("-3"), 50, half_up: true).should eq(int256("-" + "6" * 49 + "7"))
    int256("7" * 76).div_pow10(int256("7" * 76), 76).should eq(Arrow::Int256.pow10(76))
    int256("7" * 76).div_pow10(int256("1"), 5).should be_nil
    int256("12345").div_pow10(int256("1"), -4).should eq(int256("1"))
    int256("15").div_pow10(int256("1"), -1, half_up: true).should eq(int256("2"))
    int256("15").div_pow10(int256("1"), -90).should eq(int256("0"))
    int256("9" * 76).div_pow10(int256("-1"), -77, half_up: true).should eq(int256("0"))
    int256("5" + "0" * 76).div_pow10(int256("-1"), -77, half_up: true).should eq(int256("-1"))
    int256("5" + "0" * 76).div_pow10(int256("1"), -77).should eq(int256("0"))
    Arrow::Int256::MIN.div_pow10(int256("-1"), -77, half_up: true).should eq(int256("1"))
    Arrow::Int256::MIN.div_pow10(int256("2"), -77, half_up: true).should eq(int256("0"))
    expect_raises(DivisionByZeroError) { int256("1").div_pow10(int256("0"), 0) }
  end

  it "rescales" do
    int256("125").rescale(3).should eq(int256("125000"))
    int256("-125").rescale(-1).should eq(int256("-12"))
    int256("-125").rescale(-1, half_up: true).should eq(int256("-13"))
    int256("1").rescale(77).should be_nil
    int256("0").rescale(127).should eq(int256("0"))
  end
end
