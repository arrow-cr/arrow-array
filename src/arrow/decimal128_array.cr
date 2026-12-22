require "./array"

module Arrow
  # Arrow-compatible fixed-width 16-byte `Decimal128(precision, scale)` array
  # backed by off-GC `Int128` elements in an `AlignedBuffer`.
  class Decimal128Array < ColumnArray
    BYTE_WIDTH = 16

    # Precomputed powers of 10 from 10^0 .. 10^38 as `UInt128`.
    POW10_U128 = StaticArray(UInt128, 39).new do |i|
      v = 1_u128
      i.times { v = v &* 10_u128 }
      v
    end

    getter data_type : DataType
    getter values : AlignedBuffer
    getter validity : ValidityBitmap?
    getter length : Int32

    def precision : UInt8
      @data_type.decimal_precision
    end

    def scale : Int8
      @data_type.decimal_scale
    end

    # Formats a raw `Int128` unscaled value with the given decimal `scale`.
    def self.format_i128(val : Int128, scale : Int) : String
      neg = val < 0
      abs_u = neg ? (0_u128 &- val.to_u128!) : val.to_u128!
      digits = abs_u.to_s

      if scale == 0
        neg ? "-#{digits}" : digits
      elsif scale > 0
        sc = scale.to_i32
        String.build do |io|
          io << '-' if neg
          if digits.bytesize <= sc
            io << "0."
            (sc - digits.bytesize).times { io << '0' }
            io << digits
          else
            split = digits.bytesize - sc
            io << digits.byte_slice(0, split)
            io << '.'
            io << digits.byte_slice(split)
          end
        end
      else
        # Negative scale: multiply by 10^(-scale)
        return "0" if abs_u == 0_u128
        String.build do |io|
          io << '-' if neg
          io << digits
          (-scale.to_i32).times { io << '0' }
        end
      end
    end

    # Parses a decimal string (e.g. `"-123.45"`, `"0.005"`, `"100"`) into an
    # unscaled `Int128` validated against `precision` (1..38) and `scale`.
    def self.parse(str : String, precision : Int, scale : Int) : Int128
      unless precision >= 1 && precision <= 38
        raise ArgumentError.new("Decimal128 precision must be in 1..38, got #{precision}")
      end
      unless scale >= -38 && scale <= 38 && scale <= precision
        raise ArgumentError.new("Decimal128 scale must be in -38..#{precision}, got #{scale}")
      end

      s = str.strip
      raise ArgumentError.new("Invalid decimal string: #{str.inspect}") if s.empty?

      neg = false
      idx = 0
      if s.byte_at(0) == '-'.ord
        neg = true
        idx = 1
      elsif s.byte_at(0) == '+'.ord
        idx = 1
      end
      raise ArgumentError.new("Invalid decimal string: #{str.inspect}") if idx >= s.bytesize

      int_digits = String::Builder.new
      frac_digits = String::Builder.new
      seen_dot = false
      seen_digit = false

      while idx < s.bytesize
        b = s.byte_at(idx)
        if b == '.'.ord
          raise ArgumentError.new("Invalid decimal string (multiple decimal points): #{str.inspect}") if seen_dot
          seen_dot = true
        elsif b >= '0'.ord && b <= '9'.ord
          seen_digit = true
          if seen_dot
            frac_digits << b.chr
          else
            int_digits << b.chr
          end
        else
          raise ArgumentError.new("Invalid decimal string: #{str.inspect}")
        end
        idx += 1
      end
      raise ArgumentError.new("Invalid decimal string: #{str.inspect}") unless seen_digit

      int_str = int_digits.to_s
      frac_str = frac_digits.to_s

      # Accumulate combined unscaled magnitude in UInt128
      sc = scale.to_i32
      max_mag = POW10_U128[precision.to_i32]

      mag = 0_u128
      if sc >= 0
        if frac_str.bytesize > sc
          # Reject non-zero excess fractional digits
          (sc...frac_str.bytesize).each do |fi|
            if frac_str.byte_at(fi) != '0'.ord
              raise CastError.new("Decimal #{str.inspect} exceeds scale #{sc}")
            end
          end
          frac_str = frac_str.byte_slice(0, sc)
        end

        int_str.each_byte do |b|
          d = (b - '0'.ord).to_u128
          raise CastError.new("Decimal #{str.inspect} overflows Decimal128(#{precision}, #{scale})") if mag > (max_mag - 1_u128) // 10_u128
          mag = mag * 10_u128 + d
        end
        frac_str.each_byte do |b|
          d = (b - '0'.ord).to_u128
          raise CastError.new("Decimal #{str.inspect} overflows Decimal128(#{precision}, #{scale})") if mag > (max_mag - 1_u128) // 10_u128
          mag = mag * 10_u128 + d
        end
        pad = sc - frac_str.bytesize
        pad.times do
          raise CastError.new("Decimal #{str.inspect} overflows Decimal128(#{precision}, #{scale})") if mag > (max_mag - 1_u128) // 10_u128
          mag = mag * 10_u128
        end
      else
        # Negative scale: fractional part must be all zeros, and integer must be divisible by 10^(-sc)
        frac_str.each_byte do |b|
          raise CastError.new("Decimal #{str.inspect} has non-zero fractional digits for negative scale #{sc}") if b != '0'.ord
        end
        neg_sc = -sc
        # Strip leading zeros from int_str
        trimmed = int_str.lstrip('0')
        if trimmed.empty?
          mag = 0_u128
        else
          if trimmed.bytesize <= neg_sc
            raise CastError.new("Decimal #{str.inspect} is not divisible by 10^#{neg_sc}")
          end
          (trimmed.bytesize - neg_sc...trimmed.bytesize).each do |ii|
            if trimmed.byte_at(ii) != '0'.ord
              raise CastError.new("Decimal #{str.inspect} is not divisible by 10^#{neg_sc}")
            end
          end
          kept = trimmed.byte_slice(0, trimmed.bytesize - neg_sc)
          kept.each_byte do |b|
            d = (b - '0'.ord).to_u128
            raise CastError.new("Decimal #{str.inspect} overflows Decimal128(#{precision}, #{scale})") if mag > (max_mag - 1_u128) // 10_u128
            mag = mag * 10_u128 + d
          end
        end
      end

      if mag >= max_mag
        raise CastError.new("Decimal #{str.inspect} overflows Decimal128(#{precision}, #{scale})")
      end

      if neg
        (0_u128 &- mag).to_i128!
      else
        mag.to_i128!
      end
    end

    def self.from_values(
      items : Enumerable(Int128),
      precision : Int = 38,
      scale : Int = 0,
      pool : MemoryPool = MemoryPool.default,
      data_type : DataType? = nil,
    ) : Decimal128Array
      dt = data_type || DataType.decimal128(precision, scale)
      arr = items.is_a?(Array(Int128)) ? items : items.to_a
      len = arr.size
      buf = AlignedBuffer.allocate(len.to_i64 * BYTE_WIDTH, pool: pool, zero: false)
      if len > 0
        AlignedLibC.memcpy(buf.data_ptr.as(Void*), arr.to_unsafe.as(Void*), (len.to_i64 * BYTE_WIDTH).to_u64)
      end
      new(buf, len, nil, dt)
    end

    def self.from_nullable(
      items : Enumerable(Int128?),
      precision : Int = 38,
      scale : Int = 0,
      pool : MemoryPool = MemoryPool.default,
      data_type : DataType? = nil,
    ) : Decimal128Array
      dt = data_type || DataType.decimal128(precision, scale)
      arr = items.is_a?(Array(Int128?)) ? items : items.to_a
      len = arr.size
      buf = AlignedBuffer.allocate(len.to_i64 * BYTE_WIDTH, pool: pool, zero: true)
      vb = ValidityBitmapBuilder.new(len, pool: pool)
      begin
        ptr = buf.as_ptr(Int128)
        arr.each_with_index do |v, i|
          if v.nil?
            vb.append(false)
          else
            ptr[i] = v
            vb.append(true)
          end
        end
        new(buf, len, vb.finish, dt)
      rescue ex
        vb.release
        buf.release
        raise ex
      end
    end

    def initialize(
      @values : AlignedBuffer,
      @length : Int32,
      @validity : ValidityBitmap? = nil,
      @data_type : DataType = DataType.decimal128,
    )
      unless @data_type.decimal128?
        raise TypeError.new("Decimal128Array requires DataType::Decimal128, got #{@data_type}")
      end
    end

    @[AlwaysInline]
    def values_ptr : Pointer(Int128)
      @values.as_ptr(Int128)
    end

    @[AlwaysInline]
    def raw_value(index : Int32) : Int128
      values_ptr[index]
    end

    def [](index : Int32) : Int128?
      if index < 0 || index >= @length
        raise IndexOutOfBoundsError.new("Index #{index} out of bounds for length #{@length}")
      end
      return nil if null?(index)
      values_ptr[index]
    end

    def format_value(index : Int32) : String
      if index < 0 || index >= @length
        raise IndexOutOfBoundsError.new("Index #{index} out of bounds for length #{@length}")
      end
      raise ArgumentError.new("Row #{index} is null in Decimal128Array") if null?(index)
      Decimal128Array.format_i128(values_ptr[index], scale)
    end

    def format_value?(index : Int32) : String?
      if index < 0 || index >= @length
        raise IndexOutOfBoundsError.new("Index #{index} out of bounds for length #{@length}")
      end
      return nil if null?(index)
      Decimal128Array.format_i128(values_ptr[index], scale)
    end

    def to_a : Array(Int128?)
      Array(Int128?).new(@length) { |i| self[i] }
    end

    def slice(offset : Int32, len : Int32) : Decimal128Array
      if offset < 0 || len < 0 || offset + len > @length
        raise IndexOutOfBoundsError.new("Slice [#{offset}, #{offset + len}) out of bounds for length #{@length}")
      end
      Decimal128Array.new(
        @values.slice(offset.to_i64 * BYTE_WIDTH, len.to_i64 * BYTE_WIDTH),
        len,
        @validity.try(&.slice(offset, len)),
        @data_type
      )
    end

    def retain : Decimal128Array
      Decimal128Array.new(@values.retain, @length, @validity.try(&.retain), @data_type)
    end

    def release : Nil
      @values.release
      @validity.try(&.release)
    end
  end

  # Growable zero-boxing builder for `Decimal128Array`.
  class Decimal128ArrayBuilder
    getter length : Int32 = 0
    getter pool : MemoryPool
    getter data_type : DataType

    @values : BufferBuilder
    @validity : ValidityBitmapBuilder

    def initialize(
      @data_type : DataType = DataType.decimal128,
      initial_capacity : Int32 = 64,
      @pool : MemoryPool = MemoryPool.default,
    )
      unless @data_type.decimal128?
        raise TypeError.new("Decimal128ArrayBuilder requires DataType::Decimal128, got #{@data_type}")
      end
      @values = BufferBuilder.new(initial_capacity.to_i64 * Decimal128Array::BYTE_WIDTH, pool: @pool)
      @validity = ValidityBitmapBuilder.new(initial_capacity, pool: @pool)
    end

    def initialize(
      precision : Int,
      scale : Int,
      initial_capacity : Int32 = 64,
      @pool : MemoryPool = MemoryPool.default,
    )
      @data_type = DataType.decimal128(precision, scale)
      @values = BufferBuilder.new(initial_capacity.to_i64 * Decimal128Array::BYTE_WIDTH, pool: @pool)
      @validity = ValidityBitmapBuilder.new(initial_capacity, pool: @pool)
    end

    @[AlwaysInline]
    def append(value : Int128) : Nil
      @values.append_value(value)
      @validity.append(true)
      @length += 1
    end

    def append_parsed(str : String) : Nil
      append(Decimal128Array.parse(str, @data_type.decimal_precision, @data_type.decimal_scale))
    end

    @[AlwaysInline]
    def append_null : Nil
      @values.append_value(0_i128)
      @validity.append(false)
      @length += 1
    end

    @[AlwaysInline]
    def append_nullable(value : Int128?) : Nil
      if value.nil?
        append_null
      else
        append(value)
      end
    end

    def finish : Decimal128Array
      len = @length
      @length = 0
      Decimal128Array.new(@values.finish, len, @validity.finish, @data_type)
    end

    def release : Nil
      @values.release
      @validity.release
      @length = 0
    end
  end
end
