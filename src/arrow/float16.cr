module Arrow
  # IEEE 754 half-precision number, the element type of `Float16` arrays
  # (`PrimitiveArray(Float16)`). A storage format: convert to `Float32` to calculate.
  #
  # ```
  # half = Arrow::Float16.new(0.1)
  # half.to_f32 # => 0.099975586_f32
  # half.bits   # => 0x2e66
  # ```
  struct Float16
    include Comparable(Float16)
    include Comparable(Number)

    # The raw 16-bit representation.
    getter bits : UInt16

    # Wraps the raw 16-bit representation.
    def self.from_bits(bits : UInt16) : Float16
      new(bits: bits)
    end

    # Creates a `Float16` directly from its raw IEEE 754 binary16 bit pattern.
    protected def initialize(*, @bits : UInt16)
    end

    # Rounds `value` to the nearest half-precision number, ties to even. Magnitudes of
    # 65520 and above become infinite.
    def self.new(value : Number) : Float16
      double = value.to_f64
      sign = double.sign_bit < 0 ? 0x8000_u16 : 0_u16
      magnitude = double.abs
      bits = if magnitude.nan?
               0x7E00_u16 | ((magnitude.unsafe_as(UInt64) >> 42) & 0x3FF).to_u16
             elsif magnitude >= 65520.0
               0x7C00_u16
             elsif magnitude < 6.103515625e-05 # 2^-14, the smallest normal number
               (magnitude * 16777216.0).round(:ties_even).to_u16
             else
               exponent = ((magnitude.unsafe_as(UInt64) >> 52) & 0x7FF).to_i32 - 1023
               # Significand scaled to 1024..2048; rounding up to 2048 carries into the exponent.
               significand = (magnitude * (2.0 ** (10 - exponent))).round(:ties_even).to_i32
               (((exponent + 14) << 10) + significand).to_u16
             end
      new(bits: sign | bits)
    end

    # Returns positive zero (`0.0`).
    def self.zero : Float16
      new(bits: 0_u16)
    end

    # Converts exactly to `Float32`.
    def to_f32 : Float32
      magnitude = @bits & 0x7FFF
      bits = if magnitude >= 0x7C00
               0x7F800000_u32 | ((magnitude & 0x3FF).to_u32 << 13)
             elsif magnitude < 0x400
               (magnitude.to_f32 * 5.9604645e-08_f32).unsafe_as(UInt32) # 2^-24
             else
               (magnitude.to_u32 << 13) + (112_u32 << 23)
             end
      (((@bits & 0x8000).to_u32 << 16) | bits).unsafe_as(Float32)
    end

    # Converts exactly to `Float64`.
    def to_f64 : Float64
      to_f32.to_f64
    end

    # Alias for `#to_f64`.
    def to_f : Float64
      to_f64
    end

    # Returns `true` if this half-precision value is NaN.
    def nan? : Bool
      (@bits & 0x7FFF) > 0x7C00
    end

    # Returns `true` if this half-precision value is positive or negative infinity.
    def infinite? : Bool
      (@bits & 0x7FFF) == 0x7C00
    end

    # Returns `true` if this half-precision value is neither infinite nor NaN.
    def finite? : Bool
      (@bits & 0x7FFF) < 0x7C00
    end

    # Returns the negation of this half-precision value (flips the sign bit).
    def - : Float16
      Float16.new(bits: @bits ^ 0x8000)
    end

    # Numeric equality: `-0.0 == 0.0` and `NaN != NaN`, as for the built-in floats.
    def ==(other : Float16) : Bool
      to_f32 == other.to_f32
    end

    # :ditto:
    def ==(other : Number) : Bool
      to_f32 == other
    end

    # Numeric order; `nil` if either side is NaN.
    def <=>(other : Float16) : Int32?
      to_f32 <=> other.to_f32
    end

    # :ditto:
    def <=>(other : Number) : Int32?
      to_f32 <=> other
    end

    # Appends this value's `Float32` hash to `hasher`.
    def hash(hasher)
      to_f32.hash(hasher)
    end

    # Writes the decimal representation of this value to `io`.
    def to_s(io : IO) : Nil
      to_f32.to_s(io)
    end

    # Writes a developer-facing representation of this value to `io`.
    def inspect(io : IO) : Nil
      to_s(io)
    end
  end

  raise "Float16 must be 2 bytes, got #{sizeof(Float16)}" unless sizeof(Float16) == 2
end

# :nodoc:
struct Number
  # Without this, comparing with a `Float16` on the right would quietly be `false`.
  def ==(other : Arrow::Float16) : Bool
    self == other.to_f32
  end

  # :nodoc:
  def <=>(other : Arrow::Float16) : Int32?
    self <=> other.to_f32
  end
end
