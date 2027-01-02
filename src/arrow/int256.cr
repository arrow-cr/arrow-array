module Arrow
  # Signed 256-bit integer with Arrow's `Decimal256` memory layout: 32 bytes, two's
  # complement, little-endian. Element type of `Decimal256` arrays (`PrimitiveArray(Int256)`),
  # where it holds unscaled values; format and parse those with `Arrow::Decimal`.
  #
  # ```
  # a = Arrow::Int256.pow10(50)
  # b = a * Arrow::Int256.new(-3)
  # b.to_s                                  # => "-300000000000000000000000000000000000000000000000000"
  # b.tdiv(Arrow::Int256.pow10(49)).to_i128 # => -30
  # ```
  struct Int256
    include Comparable(Int256)

    # Low 128 bits.
    getter lo : UInt128
    # High 128 bits, carrying the sign.
    getter hi : Int128

    # Creates a value from its two halves (`hi * 2^128 + lo`).
    def initialize(@hi : Int128, @lo : UInt128)
    end

    # Converts any primitive integer.
    def self.new(value : Int::Primitive) : Int256
      new(value < 0 ? -1_i128 : 0_i128, value.to_u128!)
    end

    # The zero value (`0`).
    ZERO = new(0_i128, 0_u128)
    # Minimum signed 256-bit value (`-2^255`).
    MIN = new(Int128::MIN, 0_u128)
    # Maximum signed 256-bit value (`2^255 - 1`).
    MAX = new(Int128::MAX, UInt128::MAX)

    # Returns zero (`0`).
    def self.zero : Int256
      new(0_i128, 0_u128)
    end

    # Precomputed table of `10^0..10^76` as `Int256`.
    private POW10 = begin
      powers = Array(Int256).new(77)
      power = new(0_i128, 1_u128)
      77.times do
        powers << power
        power = power.times_ten_plus(0_u8)
      end
      powers
    end

    # Returns `10 ** exponent` for an `exponent` in `0..76`.
    def self.pow10(exponent : Int) : Int256
      raise ArgumentError.new("Int256 power of ten must be in 0..76, got #{exponent}") unless 0 <= exponent <= 76
      POW10.unsafe_fetch(exponent)
    end

    # Reads a big-endian two's complement integer of up to 32 bytes, as stored by Parquet,
    # Avro, and Iceberg. Raises `ArgumentError` for longer input that does not fit.
    def self.from_big_endian(bytes : Bytes) : Int256
      fill = !bytes.empty? && bytes[0] >= 0x80 ? 0xFF_u8 : 0_u8
      if bytes.size > 32
        extra = bytes.size - 32
        fits = bytes[0, extra].all?(fill) && (bytes[extra] >= 0x80) == (fill != 0)
        raise ArgumentError.new("#{bytes.size}-byte integer does not fit Int256") unless fits
        bytes = bytes[extra, 32]
      end
      hi = lo = fill == 0 ? 0_u128 : UInt128::MAX
      bytes.each do |byte|
        hi = (hi << 8) | (lo >> 120)
        lo = (lo << 8) | byte
      end
      new(hi.to_i128!, lo)
    end

    # Returns the 32-byte big-endian two's complement representation.
    def to_big_endian : StaticArray(UInt8, 32)
      hi = @hi.to_u128!
      lo = @lo
      StaticArray(UInt8, 32).new do |i|
        i < 16 ? (hi >> (120 - i * 8)).to_u8! : (lo >> (248 - i * 8)).to_u8!
      end
    end

    # Returns `true` if this value is strictly less than zero.
    @[AlwaysInline]
    def negative? : Bool
      @hi < 0
    end

    # Returns `true` if this value is equal to zero.
    @[AlwaysInline]
    def zero? : Bool
      @hi == 0 && @lo == 0
    end

    # Returns `true` if `self` and `other` have identical high and low 128-bit halves.
    @[AlwaysInline]
    def ==(other : Int256) : Bool
      @hi == other.hi && @lo == other.lo
    end

    # Returns `true` if `self` equals the primitive integer `other`.
    def ==(other : Int::Primitive) : Bool
      self == Int256.new(other)
    end

    # Compares `self` with `other`, returning `-1`, `0`, or `1`.
    @[AlwaysInline]
    def <=>(other : Int256) : Int32
      cmp = @hi <=> other.hi
      cmp == 0 ? @lo <=> other.lo : cmp
    end

    # Two's complement negation, wrapping for `MIN`.
    def wrapping_negate : Int256
      lo = 0_u128 &- @lo
      Int256.new(~@hi &+ (lo == 0 ? 1_i128 : 0_i128), lo)
    end

    # Negation, raising `OverflowError` for `MIN`.
    def - : Int256
      raise OverflowError.new if self == MIN
      wrapping_negate
    end

    # Absolute value, raising `OverflowError` for `MIN`.
    def abs : Int256
      negative? ? -self : self
    end

    # Wrapping addition.
    @[AlwaysInline]
    def &+(other : Int256) : Int256
      lo = @lo &+ other.lo
      carry = lo < @lo ? 1_i128 : 0_i128
      Int256.new(@hi &+ other.hi &+ carry, lo)
    end

    # Wrapping subtraction.
    @[AlwaysInline]
    def &-(other : Int256) : Int256
      borrow = @lo < other.lo ? 1_i128 : 0_i128
      Int256.new(@hi &- other.hi &- borrow, @lo &- other.lo)
    end

    # Addition, raising `OverflowError` when the result does not fit.
    def +(other : Int256) : Int256
      sum = self &+ other
      raise OverflowError.new if negative? == other.negative? && sum.negative? != negative?
      sum
    end

    # Subtraction, raising `OverflowError` when the result does not fit.
    def -(other : Int256) : Int256
      difference = self &- other
      raise OverflowError.new if negative? != other.negative? && difference.negative? != negative?
      difference
    end

    # Wrapping multiplication.
    def &*(other : Int256) : Int256
      product, _ = Int256.multiply(limbs, other.limbs)
      Int256.from_limbs(product)
    end

    # Multiplication, raising `OverflowError` when the result does not fit.
    def *(other : Int256) : Int256
      product, overflow = Int256.multiply(magnitude, other.magnitude)
      raise OverflowError.new if overflow
      Int256.from_magnitude(product, negative? != other.negative?)
    end

    # Division truncating towards zero.
    def tdiv(other : Int256) : Int256
      tdivmod(other)[0]
    end

    # Remainder of `#tdiv`; has the sign of `self`.
    def remainder(other : Int256) : Int256
      raise DivisionByZeroError.new if other.zero?
      Int256.from_magnitude(Int256.divide(magnitude, other.magnitude)[1], negative?)
    end

    # Returns `{tdiv, remainder}`. Raises `DivisionByZeroError`, or `OverflowError` for `MIN / -1`.
    def tdivmod(other : Int256) : {Int256, Int256}
      raise DivisionByZeroError.new if other.zero?
      quotient, rest = Int256.divide(magnitude, other.magnitude)
      {Int256.from_magnitude(quotient, negative? != other.negative?), Int256.from_magnitude(rest, negative?)}
    end

    {% for name, type in {i32: Int32, i64: Int64, i128: Int128} %}
      # Converts to `{{type}}`, raising `OverflowError` when the value does not fit.
      def to_{{name}} : {{type}}
        raise OverflowError.new unless @hi == (@lo.to_i128! < 0 ? -1_i128 : 0_i128)
        @lo.to_i128!.to_{{name}}
      end
    {% end %}

    # Returns the low 128 bits as a signed integer.
    @[AlwaysInline]
    def to_i128! : Int128
      @lo.to_i128!
    end

    # Converts to the nearest `Float64`, ties to even.
    def to_f64 : Float64
      words = magnitude
      top = 3
      while top > 0 && words[top] == 0
        top -= 1
      end
      shift = words[top].leading_zeros_count
      # The 64 leading bits, with the lowest one set if anything non-zero follows them, round
      # just like the whole value.
      window = words[top] << shift
      if top > 0
        window |= words[top - 1] >> (64 - shift) if shift > 0
        rest = words[top - 1] << shift
        (top - 1).times { |i| rest |= words[i] }
        window |= 1_u64 if rest != 0
      end
      value = Math.ldexp(window.to_f64, top * 64 - shift)
      negative? ? -value : value
    end

    # Writes the base-10 string representation of this integer to `io`.
    def to_s(io : IO) : Nil
      io << Decimal.format(self, 0)
    end

    # Writes a developer-facing base-10 representation of this integer to `io`.
    def inspect(io : IO) : Nil
      to_s(io)
    end

    # Unchecked `self * 10 + digit` for non-negative values, the inner step of parsing.
    @[AlwaysInline]
    protected def times_ten_plus(digit : UInt8) : Int256
      low = @lo.to_u64!.to_u128 * 10_u128 &+ digit
      mid = (@lo >> 64) &* 10_u128 &+ (low >> 64)
      Int256.new(@hi &* 10_i128 &+ (mid >> 64).to_i128!, (mid << 64) | low.to_u64!)
    end

    # Splits the value as unsigned 64-bit limbs, least significant first.
    protected def limbs : StaticArray(UInt64, 4)
      StaticArray[@lo.to_u64!, (@lo >> 64).to_u64!, @hi.to_u64!, (@hi >> 64).to_u64!]
    end

    # Limbs of the absolute value; that of `MIN` fits because limbs are unsigned.
    protected def magnitude : StaticArray(UInt64, 4)
      (negative? ? wrapping_negate : self).limbs
    end

    # Reconstructs an `Int256` from four little-endian unsigned 64-bit limbs.
    protected def self.from_limbs(limbs : StaticArray(UInt64, 4)) : Int256
      new(
        ((limbs[3].to_u128 << 64) | limbs[2]).to_i128!,
        (limbs[1].to_u128 << 64) | limbs[0]
      )
    end

    # Reconstructs a signed `Int256` from unsigned magnitude `limbs` and `negative` sign,
    # raising `OverflowError` if the result does not fit in signed 256-bit two's complement.
    protected def self.from_magnitude(limbs : StaticArray(UInt64, 4), negative : Bool) : Int256
      value = from_limbs(limbs)
      value = value.wrapping_negate if negative
      raise OverflowError.new if !value.zero? && value.negative? != negative
      value
    end

    # Low 256 bits of the unsigned product, and whether higher ones were lost.
    protected def self.multiply(a : StaticArray(UInt64, 4), b : StaticArray(UInt64, 4)) : {StaticArray(UInt64, 4), Bool}
      product = StaticArray(UInt64, 4).new(0_u64)
      overflow = false
      4.times do |i|
        next if a[i] == 0
        carry = 0_u64
        4.times do |j|
          if i + j < 4
            sum = a[i].to_u128 &* b[j] &+ product[i + j] &+ carry
            product[i + j] = sum.to_u64!
            carry = (sum >> 64).to_u64!
          elsif b[j] != 0
            overflow = true
          end
        end
        overflow = true if carry != 0
      end
      {product, overflow}
    end

    # Unsigned `{quotient, remainder}`; `b` must not be zero.
    protected def self.divide(a : StaticArray(UInt64, 4), b : StaticArray(UInt64, 4)) : {StaticArray(UInt64, 4), StaticArray(UInt64, 4)}
      quotient = StaticArray(UInt64, 4).new(0_u64)
      rest = divide_limbs(a.to_unsafe, 4, b, quotient.to_unsafe)
      {quotient, rest}
    end

    # `self * other * 10^shift`, or nil if that needs more than 255 bits.
    #
    # The product is computed in full before digits are dropped for a negative
    # *shift*: toward zero, or to nearest with ties away from zero if *half_up*.
    def mul_pow10(other : Int256, shift : Int32, half_up : Bool = false) : Int256?
      return ZERO if zero? || other.zero?
      product = StaticArray(UInt64, 8).new(0_u64)
      Int256.multiply_wide(magnitude, other.magnitude, product.to_unsafe)
      half = false
      while shift < 0
        # The product of two Int256 has at most 154 digits.
        return ZERO if shift < -154
        digits = Math.min(-shift, 76)
        unit = Int256.pow10(digits)
        quotient = StaticArray(UInt64, 8).new(0_u64)
        rest = Int256.divide_limbs(product.to_unsafe, 8, unit.limbs, quotient.to_unsafe)
        product = quotient
        # Units are even, so only the last remainder can reach half of its divisor.
        half = Int256.half?(rest, unit)
        shift += digits
      end
      (4...8).each { |i| return nil if product[i] != 0 }
      low = StaticArray(UInt64, 4).new { |i| product[i] }
      Int256.finish_scaled(low, shift, half_up && half, negative? != other.negative?)
    end

    # `self * 10^shift / other`, or nil if that needs more than 255 bits. Rounded like
    # `#mul_pow10`. Raises `DivisionByZeroError` if *other* is zero.
    def div_pow10(other : Int256, shift : Int32, half_up : Bool = false) : Int256?
      raise DivisionByZeroError.new if other.zero?
      return ZERO if zero?
      negative = negative? != other.negative?
      divisor = other.magnitude
      if shift < 0
        # Dividing by `other * 10^-shift`: beyond 256 bits it exceeds every dividend twice.
        # 10^77 still has 256 bits, but not a multiple of it.
        return divisor == Int256.new(1).limbs ? mul_pow10(other, shift, half_up) : ZERO if shift < -76
        scaled = StaticArray(UInt64, 8).new(0_u64)
        Int256.multiply_wide(divisor, Int256.pow10(-shift).limbs, scaled.to_unsafe)
        return ZERO if (4...8).any? { |i| scaled[i] != 0 }
        divisor = StaticArray(UInt64, 4).new { |i| scaled[i] }
        shift = 0
      end

      quotient, rest = Int256.divide(magnitude, divisor)
      while shift > 0
        digits = Math.min(shift, 76)
        unit = Int256.pow10(digits).limbs
        dividend = StaticArray(UInt64, 8).new(0_u64)
        Int256.multiply_wide(rest, unit, dividend.to_unsafe)
        more = StaticArray(UInt64, 8).new(0_u64)
        rest = Int256.divide_limbs(dividend.to_unsafe, 8, divisor, more.to_unsafe)
        quotient, overflow = Int256.multiply(quotient, unit)
        return nil if overflow
        carry = 0_u64
        4.times do |i|
          sum = quotient[i].to_u128 &+ more[i] &+ carry
          quotient[i] = sum.to_u64!
          carry = (sum >> 64).to_u64!
        end
        return nil if carry != 0
        shift -= digits
        return ZERO if quotient.all?(&.zero?) && rest.all?(&.zero?)
      end
      # rest >= divisor - rest, where the divisor may use all 256 bits.
      half = Int256.compare_limbs(rest, Int256.subtract_limbs(divisor, rest)) >= 0
      Int256.finish_scaled(quotient, 0, half_up && half, negative)
    end

    # `self * 10^shift`: moves a decimal's digits to a scale that is *shift* larger.
    # Nil if that needs more than 255 bits.
    @[AlwaysInline]
    def rescale(shift : Int32, half_up : Bool = false) : Int256?
      shift == 0 ? self : mul_pow10(Int256.new(1), shift, half_up)
    end

    # Returns `true` if `rest >= unit / 2` (for half-up decimal rounding).
    protected def self.half?(rest : StaticArray(UInt64, 4), unit : Int256) : Bool
      value = from_limbs(rest)
      value >= unit &- value
    end

    # `magnitude * 10^shift + (1 if round_up)` with a sign, or nil beyond 255 bits.
    protected def self.finish_scaled(magnitude : StaticArray(UInt64, 4), shift : Int32, round_up : Bool, negative : Bool) : Int256?
      if shift > 0
        return ZERO if magnitude.all?(&.zero?)
        return nil if shift > 76
        magnitude, overflow = multiply(magnitude, pow10(shift).limbs)
        return nil if overflow
      end
      return nil if magnitude[3] >> 63 != 0
      value = from_limbs(magnitude)
      if round_up
        return nil if value == MAX
        value = value &+ new(1)
      end
      negative ? value.wrapping_negate : value
    end

    # Writes the full product of two magnitudes to the 8 zeroed limbs at *product*.
    protected def self.multiply_wide(a : StaticArray(UInt64, 4), b : StaticArray(UInt64, 4), product : Pointer(UInt64)) : Nil
      4.times do |i|
        next if a[i] == 0
        carry = 0_u64
        4.times do |j|
          sum = a[i].to_u128 &* b[j] &+ product[i + j] &+ carry
          product[i + j] = sum.to_u64!
          carry = (sum >> 64).to_u64!
        end
        product[i + 4] = carry
      end
    end

    # Compares two unsigned 256-bit values represented as 4 little-endian `UInt64` limbs.
    protected def self.compare_limbs(a : StaticArray(UInt64, 4), b : StaticArray(UInt64, 4)) : Int32
      3.downto(0) { |i| return a[i] < b[i] ? -1 : 1 if a[i] != b[i] }
      0
    end

    # Computes wrapping unsigned subtraction `a - b` on 4 little-endian `UInt64` limbs.
    protected def self.subtract_limbs(a : StaticArray(UInt64, 4), b : StaticArray(UInt64, 4)) : StaticArray(UInt64, 4)
      borrow = 0_u64
      StaticArray(UInt64, 4).new do |i|
        difference = a[i].to_u128 &- b[i] &- borrow
        borrow = (difference >> 64) != 0 ? 1_u64 : 0_u64
        difference.to_u64!
      end
    end

    # Knuth's algorithm D: divides the *size* limbs at *a* by *b*, which must not be
    # zero, writes as many limbs to *quotient* and returns the remainder.
    protected def self.divide_limbs(a : Pointer(UInt64), size : Int32, b : StaticArray(UInt64, 4), quotient : Pointer(UInt64)) : StaticArray(UInt64, 4)
      rest = StaticArray(UInt64, 4).new(0_u64)
      n = 4
      while b[n - 1] == 0
        n -= 1
      end

      if n == 1
        divisor = b[0].to_u128
        carry = 0_u128
        (size - 1).downto(0) do |i|
          part = (carry << 64) | a[i]
          quotient[i] = part.unsafe_div(divisor).to_u64!
          carry = part.unsafe_mod(divisor)
        end
        rest[0] = carry.to_u64!
        return rest
      end

      # Normalize, so that the top bit of the divisor is set.
      shift = b[n - 1].leading_zeros_count.to_i32
      divisor = StaticArray(UInt64, 4).new(0_u64)
      dividend = StaticArray(UInt64, 9).new(0_u64)
      n.times { |i| divisor[i] = shift_limb(b[i], i > 0 ? b[i - 1] : 0_u64, shift) }
      size.times { |i| dividend[i] = shift_limb(a[i], i > 0 ? a[i - 1] : 0_u64, shift) }
      dividend[size] = shift_limb(0_u64, a[size - 1], shift)

      top = divisor[n - 1].to_u128
      next_top = divisor[n - 2]
      (size - n).downto(0) do |j|
        numerator = (dividend[j + n].to_u128 << 64) | dividend[j + n - 1]
        digit = numerator.unsafe_div(top)
        remainder = numerator.unsafe_mod(top)
        while digit >> 64 != 0 || digit &* next_top > ((remainder << 64) | dividend[j + n - 2])
          digit &-= 1
          remainder &+= top
          break if remainder >> 64 != 0
        end

        borrow = 0_u64
        carry = 0_u64
        n.times do |i|
          product = digit.to_u64!.to_u128 &* divisor[i] &+ carry
          carry = (product >> 64).to_u64!
          difference = dividend[j + i].to_u128 &- product.to_u64! &- borrow
          dividend[j + i] = difference.to_u64!
          borrow = (difference >> 64) != 0 ? 1_u64 : 0_u64
        end
        difference = dividend[j + n].to_u128 &- carry &- borrow
        dividend[j + n] = difference.to_u64!
        if difference >> 64 != 0
          # The estimate was one too large: add the divisor back.
          digit &-= 1
          carry = 0_u64
          n.times do |i|
            sum = dividend[j + i].to_u128 &+ divisor[i] &+ carry
            dividend[j + i] = sum.to_u64!
            carry = (sum >> 64).to_u64!
          end
          dividend[j + n] &+= carry
        end
        quotient[j] = digit.to_u64!
      end
      n.times { |i| rest[i] = shift == 0 ? dividend[i] : (dividend[i] >> shift) | (dividend[i + 1] << (64 - shift)) }
      rest
    end

    # Shifts `limb` left by `shift` bits, pulling the top `shift` bits of `below` into the low bits.
    @[AlwaysInline]
    private def self.shift_limb(limb : UInt64, below : UInt64, shift : Int32) : UInt64
      shift == 0 ? limb : (limb << shift) | (below >> (64 - shift))
    end
  end

  # Layout invariants verified at load time (constant-folded by LLVM).
  raise "Int256 must be 32 bytes, got #{sizeof(Int256)}" unless sizeof(Int256) == 32
  raise "Int256 @lo must come first" unless offsetof(Int256, @lo) == 0
end
