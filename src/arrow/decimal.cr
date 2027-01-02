require "./int256"

module Arrow
  # Text conversion for the unscaled integers behind decimal arrays of every width:
  # `Int32` (`Decimal32`), `Int64` (`Decimal64`), `Int128` (`Decimal128`), and `Int256`
  # (`Decimal256`).
  #
  # ```
  # Arrow::Decimal.format(12345_i64, 2)                 # => "123.45"
  # Arrow::Decimal.format(12_i32, 5)                    # => "0.00012"
  # Arrow::Decimal.parse(Arrow::Int256, "-1.5", 76, 40) # => -15000000000000000000000000000000000000000
  # ```
  module Decimal
    # Largest power of ten that fits in `UInt64`, used to split digits into 64-bit groups.
    private POW10_19 = 10_000_000_000_000_000_000_u64

    # Returns the highest precision an unscaled integer type supports.
    def self.max_precision(type : T.class) : Int32 forall T
      {% if T == Int32 %}
        9
      {% elsif T == Int64 %}
        18
      {% elsif T == Int128 %}
        38
      {% elsif T == Int256 %}
        76
      {% else %} {% raise "Not a decimal storage type: #{T}" %}
      {% end %}
    end

    # Formats an unscaled `value` with the given decimal `scale`, which may be negative or
    # exceed the number of digits. Allocates nothing but the result.
    def self.format(value : Int32 | Int64 | Int128, scale : Int) : String
      # Max UInt128 decimal length is 39 digits.
      buf = uninitialized UInt8[40]
      neg = value < 0
      high = neg ? 0_u128 &- value.to_u128! : value.to_u128!
      pos = 40
      # Peel off 19-digit groups so nearly all divisions are 64-bit.
      while high > UInt64::MAX
        quotient = high // POW10_19
        pos = write_group(buf.to_unsafe, pos, (high &- quotient &* POW10_19).to_u64!)
        high = quotient
      end
      pos = write_leading(buf.to_unsafe, pos, high.to_u64!)
      layout(neg, buf.to_unsafe + pos, 40 - pos, scale)
    end

    # :ditto:
    def self.format(value : Int256, scale : Int) : String
      # Max UInt256 decimal length is 78 digits.
      buf = uninitialized UInt8[80]
      divisor = StaticArray[POW10_19, 0_u64, 0_u64, 0_u64]
      rest = value.magnitude
      pos = 80
      while rest[1] != 0 || rest[2] != 0 || rest[3] != 0
        rest, group = Int256.divide(rest, divisor)
        pos = write_group(buf.to_unsafe, pos, group[0])
      end
      pos = write_leading(buf.to_unsafe, pos, rest[0])
      layout(value.negative?, buf.to_unsafe + pos, 80 - pos, scale)
    end

    # Parses a decimal string (e.g. `"-123.45"`, `"0.005"`, `"100"`) into an unscaled
    # integer of `type`. Raises `ArgumentError` for malformed text and `CastError` for a
    # number that `precision` and `scale` cannot represent exactly. Never rounds.
    def self.parse(type : T.class, str : String, precision : Int, scale : Int) : T forall T
      unless precision >= 1 && precision <= max_precision(T)
        raise ArgumentError.new("#{decimal_name(T)} precision must be in 1..#{max_precision(T)}, got #{precision}")
      end
      unless scale >= Int8::MIN && scale <= Int8::MAX
        raise ArgumentError.new("#{decimal_name(T)} scale must be in -128..127, got #{scale}")
      end
      if (fast = parse_short(str.to_slice, precision.to_i32, scale.to_i32))
        neg, magnitude = fast
        {% if T == Int256 %}
          value = Int256.new(0_i128, magnitude)
          return neg ? value.wrapping_negate : value
        {% else %}
          return (neg ? 0_u128 &- magnitude : magnitude).to_i128!.to_{{ (T == Int32 ? "i32" : (T == Int64 ? "i64" : "i128")).id }}!
        {% end %}
      end
      {% if T == Int256 %}
        neg, mag = parse_magnitude(Int256.zero, Int256.new(1), str, precision, scale, decimal_name(T))
        neg ? -mag : mag
      {% else %}
        neg, mag = parse_magnitude(0_u128, 1_u128, str, precision, scale, decimal_name(T))
        (neg ? 0_u128 &- mag : mag).to_i128!.to_{{ (T == Int32 ? "i32" : (T == Int64 ? "i64" : "i128")).id }}!
      {% end %}
    end

    # Sign and magnitude of plain text such as `-123.45` whose digits, padded to
    # `scale`, number at most 38. Returns nil for everything else, including every
    # invalid text: `parse_magnitude` handles that and words the errors.
    private def self.parse_short(bytes : Bytes, precision : Int32, scale : Int32) : {Bool, UInt128}?
      size = bytes.size
      return nil if size == 0 || size > 40 || scale < 0
      text = bytes.to_unsafe
      neg = text.value == 0x2D_u8
      i = neg || text.value == 0x2B_u8 ? 1 : 0

      high = 0_u64
      group = 0_u64
      digits = 0
      dot = -1
      while i < size
        digit = text[i] &- 0x30_u8
        if digit < 10_u8
          if digits == 19
            high = group
            group = 0_u64
          end
          group = group &* 10_u64 &+ digit
          digits &+= 1
        elsif text[i] == 0x2E_u8 && dot < 0
          dot = i
        else
          return nil
        end
        i &+= 1
      end
      padding = dot < 0 ? scale : scale - (size - dot - 1)
      return nil if digits == 0 || padding < 0 || digits + padding > 38

      magnitude = group.to_u128
      magnitude &+= high.to_u128 &* pow10(0_u128, digits &- 19) if digits > 19
      magnitude &*= pow10(0_u128, padding) if padding > 0
      magnitude < pow10(0_u128, Math.min(precision, 38)) ? {neg, magnitude} : nil
    end

    # Returns the human-readable decimal type name for unscaled storage type `T`.
    private def self.decimal_name(type : T.class) : String forall T
      {% if T == Int32 %}
        "Decimal32"
      {% elsif T == Int64 %}
        "Decimal64"
      {% elsif T == Int128 %}
        "Decimal128"
      {% else %}
        "Decimal256"
      {% end %}
    end

    # Writes exactly 19 digits ending before `pos`.
    @[AlwaysInline]
    private def self.write_group(digits : Pointer(UInt8), pos : Int32, group : UInt64) : Int32
      19.times do
        pos &-= 1
        digits[pos] = 0x30_u8 &+ (group % 10_u64).to_u8!
        group //= 10_u64
      end
      pos
    end

    # Writes `value` without leading zeros, or a single `0`.
    @[AlwaysInline]
    private def self.write_leading(digits : Pointer(UInt8), pos : Int32, value : UInt64) : Int32
      loop do
        pos &-= 1
        digits[pos] = 0x30_u8 &+ (value % 10_u64).to_u8!
        value //= 10_u64
        break if value == 0
      end
      pos
    end

    # Formats the ASCII digit slice at `digits_ptr` with sign `neg` and decimal `scale`.
    private def self.layout(neg : Bool, digits_ptr : Pointer(UInt8), num_digits : Int32, scale : Int) : String
      sc = scale.to_i32
      if sc == 0
        out_len = num_digits + (neg ? 1 : 0)
        String.new(out_len) do |dst|
          p = dst
          if neg
            p.value = '-'.ord.to_u8
            p += 1
          end
          p.copy_from(digits_ptr, num_digits)
          {out_len, out_len}
        end
      elsif sc > 0
        if num_digits <= sc
          leading_zeros = sc - num_digits
          out_len = (neg ? 1 : 0) + 2 + sc
          String.new(out_len) do |dst|
            p = dst
            if neg
              p.value = '-'.ord.to_u8
              p += 1
            end
            p[0] = '0'.ord.to_u8
            p[1] = '.'.ord.to_u8
            p += 2
            leading_zeros.times do |i|
              p[i] = '0'.ord.to_u8
            end
            p += leading_zeros
            p.copy_from(digits_ptr, num_digits)
            {out_len, out_len}
          end
        else
          split = num_digits - sc
          out_len = (neg ? 1 : 0) + num_digits + 1
          String.new(out_len) do |dst|
            p = dst
            if neg
              p.value = '-'.ord.to_u8
              p += 1
            end
            p.copy_from(digits_ptr, split)
            p += split
            p.value = '.'.ord.to_u8
            p += 1
            p.copy_from(digits_ptr + split, sc)
            {out_len, out_len}
          end
        end
      else
        return "0" if num_digits == 1 && digits_ptr.value == '0'.ord
        trailing_zeros = -sc
        out_len = (neg ? 1 : 0) + num_digits + trailing_zeros
        String.new(out_len) do |dst|
          p = dst
          if neg
            p.value = '-'.ord.to_u8
            p += 1
          end
          p.copy_from(digits_ptr, num_digits)
          p += num_digits
          trailing_zeros.times do |i|
            p[i] = '0'.ord.to_u8
          end
          {out_len, out_len}
        end
      end
    end

    # Returns `10 ** exponent` as `UInt128` via lookup table.
    @[AlwaysInline]
    private def self.pow10(zero : UInt128, exponent : Int32) : UInt128
      Decimal128Array::POW10_U128.unsafe_fetch(exponent)
    end

    # Returns `10 ** exponent` as `Int256`.
    @[AlwaysInline]
    private def self.pow10(zero : Int256, exponent : Int32) : Int256
      Int256.pow10(exponent)
    end

    # Multiplies `mag` by 10 and adds decimal `digit` (unchecked `UInt128` arithmetic).
    @[AlwaysInline]
    private def self.shift_in(mag : UInt128, digit : UInt8) : UInt128
      mag &* 10_u128 &+ digit
    end

    # Multiplies `mag` by 10 and adds decimal `digit` for `Int256`.
    @[AlwaysInline]
    private def self.shift_in(mag : Int256, digit : UInt8) : Int256
      mag.times_ten_plus(digit)
    end

    # Returns the sign and the unscaled magnitude, accumulated in the type of `zero`.
    private def self.parse_magnitude(zero : M, one : M, str : String, precision : Int, scale : Int, type_name : String) : {Bool, M} forall M
      bytes = str.to_slice
      start_i = 0
      end_i = bytes.size
      while start_i < end_i && ascii_whitespace?(bytes[start_i])
        start_i += 1
      end
      while end_i > start_i && ascii_whitespace?(bytes[end_i - 1])
        end_i -= 1
      end
      raise ArgumentError.new("Invalid decimal string: #{str.inspect}") if start_i >= end_i

      neg = false
      idx = start_i
      first = bytes[idx]
      if first == '-'.ord.to_u8
        neg = true
        idx += 1
      elsif first == '+'.ord.to_u8
        idx += 1
      end
      raise ArgumentError.new("Invalid decimal string: #{str.inspect}") if idx >= end_i

      int_start = idx
      int_end = idx
      frac_start = end_i
      frac_end = end_i
      seen_dot = false
      seen_digit = false

      while idx < end_i
        b = bytes[idx]
        if b == '.'.ord.to_u8
          raise ArgumentError.new("Invalid decimal string (multiple decimal points): #{str.inspect}") if seen_dot
          seen_dot = true
          int_end = idx
          frac_start = idx + 1
        elsif b >= '0'.ord.to_u8 && b <= '9'.ord.to_u8
          seen_digit = true
        else
          raise ArgumentError.new("Invalid decimal string: #{str.inspect}")
        end
        idx += 1
      end
      int_end = end_i unless seen_dot
      raise ArgumentError.new("Invalid decimal string: #{str.inspect}") unless seen_digit

      sc = scale.to_i32
      max_mag = pow10(zero, precision.to_i32)
      # `mag <= max_div10` guarantees `mag * 10 + 9 < 10^precision`, so the unchecked math below is exact.
      max_div10 = pow10(zero, precision.to_i32 - 1) &- one
      frac_len = frac_end - frac_start

      mag = zero
      if sc >= 0
        used_frac_end = frac_end
        used_frac_len = frac_len
        if frac_len > sc
          fi = frac_start + sc
          while fi < frac_end
            if bytes[fi] != '0'.ord.to_u8
              raise CastError.new("Decimal #{str.inspect} exceeds scale #{sc}")
            end
            fi += 1
          end
          used_frac_end = frac_start + sc
          used_frac_len = sc
        end

        i = int_start
        while i < int_end
          d = (bytes[i] - '0'.ord.to_u8)
          raise CastError.new("Decimal #{str.inspect} overflows #{type_name}(#{precision}, #{scale})") if mag > max_div10
          mag = shift_in(mag, d)
          i += 1
        end
        i = frac_start
        while i < used_frac_end
          d = (bytes[i] - '0'.ord.to_u8)
          raise CastError.new("Decimal #{str.inspect} overflows #{type_name}(#{precision}, #{scale})") if mag > max_div10
          mag = shift_in(mag, d)
          i += 1
        end
        pad = sc - used_frac_len
        pad.times do
          raise CastError.new("Decimal #{str.inspect} overflows #{type_name}(#{precision}, #{scale})") if mag > max_div10
          mag = shift_in(mag, 0_u8)
        end
      else
        # Negative scale: fractional part must be all zeros, and integer must be divisible by 10^(-sc)
        fi = frac_start
        while fi < frac_end
          if bytes[fi] != '0'.ord.to_u8
            raise CastError.new("Decimal #{str.inspect} has non-zero fractional digits for negative scale #{sc}")
          end
          fi += 1
        end

        neg_sc = -sc
        nz = int_start
        while nz < int_end && bytes[nz] == '0'.ord.to_u8
          nz += 1
        end
        trimmed_len = int_end - nz
        if trimmed_len == 0
          mag = zero
        else
          if trimmed_len <= neg_sc
            raise CastError.new("Decimal #{str.inspect} is not divisible by 10^#{neg_sc}")
          end
          tz = int_end - neg_sc
          while tz < int_end
            if bytes[tz] != '0'.ord.to_u8
              raise CastError.new("Decimal #{str.inspect} is not divisible by 10^#{neg_sc}")
            end
            tz += 1
          end
          keep_end = int_end - neg_sc
          i = nz
          while i < keep_end
            d = (bytes[i] - '0'.ord.to_u8)
            raise CastError.new("Decimal #{str.inspect} overflows #{type_name}(#{precision}, #{scale})") if mag > max_div10
            mag = shift_in(mag, d)
            i += 1
          end
        end
      end

      if mag >= max_mag
        raise CastError.new("Decimal #{str.inspect} overflows #{type_name}(#{precision}, #{scale})")
      end

      {neg, mag}
    end

    # Returns `true` if `b` is an ASCII whitespace byte (`' '`, `\t`..`\r`).
    @[AlwaysInline]
    private def self.ascii_whitespace?(b : UInt8) : Bool
      b == 0x20_u8 || (b >= 0x09_u8 && b <= 0x0D_u8)
    end
  end
end
