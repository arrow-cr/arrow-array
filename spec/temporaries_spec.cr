require "./spec_helper"
require "arrow-buffer/arrow/eager_gc"

# Arrays that nothing else refers to may be collected while one of their methods runs,
# together with their memory. Only optimised builds do so (`crystal spec --release`).

private module Temporary
  # Not inlined, or the caller may still have the address of the result on its stack.
  @[NoInline]
  def self.int64 : Arrow::Int64Array
    Arrow::Int64Array.from_nullable(Array(Int64?).new(300) { |i| i % 5 == 0 ? nil : i.to_i64 })
  end

  @[NoInline]
  def self.decimal : Arrow::Decimal128Array
    Arrow::Decimal128Array.from_nullable(Array(Int128?).new(300) { |i| i % 5 == 0 ? nil : i.to_i128 }, 20, 2)
  end

  @[NoInline]
  def self.texts : Arrow::Utf8ViewArray
    Arrow::Utf8ViewArray.from_nullable(Array(String?).new(300) { |i| i % 5 == 0 ? nil : "a value of some length #{i}" })
  end

  @[NoInline]
  def self.binary : Arrow::BinaryViewArray
    Arrow::BinaryViewArray.from_nullable(Array(Bytes?).new(300) { |i| i % 5 == 0 ? nil : "a value of some length #{i}".to_slice })
  end

  @[NoInline]
  def self.rows : Arrow::SelectionVector
    Arrow::SelectionVector.from_indices(Array(UInt32).new(300) { |i| (i * 7).to_u32 })
  end

  {% for name in %w(int64 decimal texts binary rows) %}
    @[NoInline]
    def self.{{name.id}}_strings : Array(String)
      count = 0
      {{name.id}}.map do |value|
        Arrow::EagerGC.collect if (count += 1) % 50 == 0
        value.inspect
      end
    end
  {% end %}

  @[NoInline]
  def self.equal?(other : Arrow::ColumnArray) : Bool
    case other
    when Arrow::Int64Array      then int64.value_equal?(other)
    when Arrow::Decimal128Array then decimal.value_equal?(other)
    when Arrow::Utf8ViewArray   then texts.value_equal?(other)
    else                             binary.value_equal?(other)
    end
  end

  @[NoInline]
  def self.runs : Arrow::RunEndEncodedArray
    builder = Arrow::RunEndEncodedArrayBuilder.new(Arrow::DataType.int32, 300)
    75.times { builder.append_run(4) }
    builder.finish(int64.slice(0, 75))
  end

  @[NoInline]
  def self.positions : Array(UInt32)
    runs.value_indices.to_a
  end
end

describe "Arrow arrays that are temporaries" do
  {% for name in %w(int64 decimal texts binary rows) %}
    it "enumerates {{name.id}}" do
      expected = Temporary.{{name.id}}_strings
      Arrow::EagerGC.run { Temporary.{{name.id}}_strings }.should eq(expected)
    end
  {% end %}

  it "compares arrays" do
    others = [Temporary.int64, Temporary.decimal, Temporary.texts, Temporary.binary] of Arrow::ColumnArray
    Arrow::EagerGC.run do
      others.each { |other| Temporary.equal?(other).should be_true }
    end
  end

  it "finds the values of runs" do
    expected = Temporary.positions
    Arrow::EagerGC.run { Temporary.positions }.should eq(expected)
  end
end
