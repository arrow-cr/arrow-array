require "./decimal128_array"
require "./primitive_array"
require "./handles"

module Arrow
  # Conversions between the storage widths of decimal columns.
  module Decimal
    # The decimal type that holds every value of `type`: itself for a decimal,
    # scale 0 for an integer type, nil for anything else.
    def self.type_of(type : DataType) : DataType?
      return type if type.decimal?
      case type.kind
      when .int8?, .uint8?   then DataType.decimal128(3)
      when .int16?, .uint16? then DataType.decimal128(5)
      when .int32?, .uint32? then DataType.decimal128(10)
      when .int64?           then DataType.decimal128(19)
      when .uint64?          then DataType.decimal128(20)
      end
    end

    # Largest precision of a decimal type's storage: 9, 18, 38 or 76.
    def self.max_precision(type : DataType) : Int32
      case type.kind
      when .decimal32?  then 9
      when .decimal64?  then 18
      when .decimal128? then 38
      when .decimal256? then 76
      else                   raise TypeError.new("#{type} is not a decimal type")
      end
    end

    # `precision` and `scale` in the storage width of `like`, which must have room.
    def self.type_like(like : DataType, precision : Int, scale : Int) : DataType
      case like.kind
      when .decimal32?  then DataType.decimal32(precision, scale)
      when .decimal64?  then DataType.decimal64(precision, scale)
      when .decimal128? then DataType.decimal128(precision, scale)
      when .decimal256? then DataType.decimal256(precision, scale)
      else                   raise TypeError.new("#{like} is not a decimal type")
      end
    end

    # The values of a `Decimal32`, `Decimal64`, `Decimal128` or integer column as
    # `Decimal128` of the same precision and scale. The caller releases the result.
    def self.to_decimal128(column : ColumnArray, pool : MemoryPool = MemoryPool.default) : Decimal128Array
      return column.retain if column.is_a?(Decimal128Array)
      type = type_of(column.data_type)
      unless type && !type.decimal256?
        raise TypeError.new("Cannot widen #{column.data_type} to Decimal128")
      end
      result = DataType.decimal128(type.decimal_precision, type.decimal_scale)
      widen(column, Int128, pool) { |values, validity| Decimal128Array.new(values, column.length, validity, result) }
    end

    # The values of any decimal or integer column as `Decimal256` of the same precision
    # and scale. The caller releases the result.
    def self.to_decimal256(column : ColumnArray, pool : MemoryPool = MemoryPool.default) : Int256Array
      return column.retain if column.is_a?(Int256Array)
      type = type_of(column.data_type) || raise TypeError.new("Cannot widen #{column.data_type} to Decimal256")
      result = DataType.decimal256(type.decimal_precision, type.decimal_scale)
      widen(column, Int256, pool) { |values, validity| Int256Array.new(values, column.length, validity, result) }
    end

    # The unscaled values of `column`, a `Decimal128` or `Decimal256`, stored as the decimal type `result`, whose scale
    # must be that of the column. Yields the row and the value of the first valid entry
    # with too many digits, for the block to raise. The caller releases the result.
    def self.to_storage(
      column : ColumnArray,
      result : DataType,
      pool : MemoryPool = MemoryPool.default,
      & : Int32, Int128 | Int256 -> NoReturn
    ) : ColumnArray
      raise ArgumentError.new("#{column.data_type} and #{result} differ in scale") if column.data_type.decimal_scale != result.decimal_scale
      failed = -1
      array = case result.kind
              when .decimal32?
                narrow(column, Int32, result, pool) { |row| failed = row }
              when .decimal64?
                narrow(column, Int64, result, pool) { |row| failed = row }
              when .decimal128?
                narrow(column, Int128, result, pool) { |row| failed = row }
              else
                narrow(column, Int256, result, pool) { |row| failed = row }
              end
      return array if array
      yield failed, column.is_a?(Decimal128Array) ? column.raw_value(failed) : column.as(PrimitiveArray(Int256)).raw_value(failed)
    end

    # The nearest binary floating point number to `value` / 10^`scale`, infinite if that is
    # out of range.
    def self.to_float(value : Int128 | Int256, scale : Int32, type : T.class) : T forall T
      exact_integer = 1_i64 << (sizeof(T) == 4 ? 24 : 53)
      exact_power = sizeof(T) == 4 ? 10 : 22
      # Both operands are exact, so one rounding gives the nearest result.
      low = value.is_a?(Int256) ? value.to_i128! : value
      if -exact_integer <= low <= exact_integer && scale.abs <= exact_power && (value.is_a?(Int128) || value == low)
        power = T.new(10_u64.to_f64 ** scale.abs)
        number = T.new(low.to_i64!)
        return scale >= 0 ? number / power : number * power
      end
      digits = value.to_s
      text = "#{digits}e#{-scale}"
      # Text without a result is beyond the range on either side.
      parsed = {% if T == Float32 %} text.to_f32? {% else %} text.to_f64? {% end %}
      return parsed if parsed
      magnitude = digits.bytesize > scale ? T::INFINITY : T.zero
      digits.starts_with?('-') ? -magnitude : magnitude
    end

    # The values of any decimal, integer or floating point column as `Float64`, each
    # rounded to the nearest. The caller releases the result.
    def self.to_float64(column : ColumnArray, pool : MemoryPool = MemoryPool.default) : Float64Array
      # Without the wider type, nothing would be left to compile for a `Float64Array`.
      column = column.as(ColumnArray)
      return column.retain if column.is_a?(Float64Array)
      Handles.collect do |handles|
        buffer = handles.add(AlignedBuffer.allocate(column.length.to_i64 * 8, pool: pool))
        write_float64(column, buffer.as_ptr(Float64))
        Float64Array.new(buffer, column.length, handles.add(column.validity.try(&.retain)))
      end
    end

    # Converts each element of numeric `column` to `Float64` and writes it to `target`.
    private def self.write_float64(column : ColumnArray, target : Pointer(Float64)) : Nil
      raise TypeError.new("Cannot convert #{column.data_type} to Float64") if column.data_type.temporal?
      scale = column.data_type.scale.try(&.to_i32) || 0
      decimal = column.data_type.decimal?
      validity = column.validity
      {% begin %}
      case column
      {% for name in %w(Int8 Int16 UInt8 UInt16 UInt32 UInt64 Float16 Float32) %}
      when {{name.id}}Array then column.to_slice.each_with_index { |value, i| target[i] = value.to_f64 }
      {% end %}
      {% for name in %w(Int32 Int64) %}
      when {{name.id}}Array
        column.to_slice.each_with_index { |value, i| target[i] = decimal ? to_float(value.to_i128, scale, Float64) : value.to_f64 }
      {% end %}
      {% for name in %w(Int256 Decimal128) %}
      when {{name.id}}Array
        # Slots under nulls may hold anything, and large values take a slow path.
        column.to_slice.each_with_index do |value, i|
          target[i] = validity && validity.null?(i) ? 0.0 : to_float(value, scale, Float64)
        end
      {% end %}
      else raise TypeError.new("Cannot convert #{column.data_type} to Float64")
      end
      {% end %}
    ensure
      Arrow.keep_alive(column)
    end

    # Allocates a widened buffer of type `W`, copies all elements from `column`,
    # and yields the new buffer and retained validity bitmap to build the target array.
    private def self.widen(column : ColumnArray, type : W.class, pool : MemoryPool, & : AlignedBuffer, ValidityBitmap? -> C) : C forall W, C
      Handles.collect do |handles|
        buffer = handles.add(AlignedBuffer.allocate(column.length.to_i64 * sizeof(W), pool: pool))
        target = buffer.as_ptr(W)
        {% begin %}
        case column
        {% for name in %w(Int8 Int16 Int32 Int64 UInt8 UInt16 UInt32 UInt64) %}
        when {{name.id}}Array then widen_values(column.to_slice, target)
        {% end %}
        when Decimal128Array then widen_values(column.to_slice, target)
        else                      raise TypeError.new("Cannot widen #{column.data_type}")
        end
        {% end %}
        yield buffer, handles.add(column.validity.try(&.retain))
      end
    ensure
      Arrow.keep_alive(column)
    end

    # Widens each element in `values` into `target` of wider integer type `W`.
    private def self.widen_values(values : Slice(T), target : Pointer(W)) : Nil forall T, W
      source = values.to_unsafe
      i = 0
      while i < values.size
        target[i] = W.new(source[i])
        i &+= 1
      end
    end

    # Dispatches narrowing from `Decimal128Array` or `Int256Array` into target storage type `N`.
    private def self.narrow(
      column : ColumnArray, type : N.class, result : DataType, pool : MemoryPool, & : Int32 ->
    ) : ColumnArray? forall N
      if column.is_a?(Decimal128Array)
        narrow_values(column, column.to_slice, POW10_U128_LIMITS.unsafe_fetch(Math.min(result.decimal_precision, 38_u8)), type, result, pool) { |row| yield row }
      else
        column = column.as(PrimitiveArray(Int256))
        narrow_values(column, column.to_slice, Int256.pow10(result.decimal_precision), type, result, pool) { |row| yield row }
      end
    ensure
      Arrow.keep_alive(column)
    end

    # Precomputed signed `Int128` precision bounds `10^0..10^38` for narrowing checks.
    private POW10_U128_LIMITS = StaticArray(Int128, 39).new { |i| Decimal128Array::POW10_U128[i].to_i128! }

    # Copies `values` into storage type `N`, yielding the first out-of-range valid row
    # (and returning `nil`) if any non-null element exceeds `limit`.
    private def self.narrow_values(
      column : ColumnArray, values : Slice(T), limit : T, type : N.class, result : DataType, pool : MemoryPool, & : Int32 ->
    ) : ColumnArray? forall T, N
      length = values.size
      source = values.to_unsafe
      least = T.zero &- limit
      buffer = AlignedBuffer.allocate(length.to_i64 * sizeof(N), pool: pool)
      kept = false
      validity : ValidityBitmap? = nil
      begin
        target = buffer.as_ptr(N)
        outside = false
        i = 0
        while i < length
          value = source[i]
          outside |= value >= limit || value <= least
          target[i] = low_bits(value, N)
          i &+= 1
        end
        if outside
          length.times do |row|
            value = source[row]
            next unless value >= limit || value <= least
            if column.null?(row)
              target[row] = N.zero
            else
              yield row
              return nil
            end
          end
        end
        validity = column.validity.try(&.retain)
        array = {% if N == Int128 %} Decimal128Array.new(buffer, length, validity, result) {% else %} PrimitiveArray(N).new(buffer, length, validity, result) {% end %}
        kept = true
        array
      ensure
        unless kept
          validity.try(&.release)
          buffer.release
        end
      end
    end

    # Truncates or sign-extends `value` to target unscaled integer type `N`.
    @[AlwaysInline]
    private def self.low_bits(value : T, type : N.class) : N forall T, N
      {% if N == Int256 && T == Int256 %}
        value
      {% elsif N == Int256 %}
        Int256.new(value)
      {% elsif N == Int128 %}
        value.to_i128!
      {% elsif N == Int64 %}
        value.to_i128!.to_i64!
      {% else %}
        value.to_i128!.to_i32!
      {% end %}
    end
  end
end
