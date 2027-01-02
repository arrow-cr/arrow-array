require "./array"
require "./decimal"

module Arrow
  # Arrow-compatible fixed-width 16-byte `Decimal128(precision, scale)` array
  # backed by off-GC `Int128` elements in an `AlignedBuffer`.
  #
  # Elements exposed via `Indexable` (`[]`, `each`, `to_a`) are unscaled
  # `Int128?` values; use `#format_value` / `#format_value?` for scaled decimal
  # strings.
  #
  # ```
  # pool = Arrow::MemoryPool.new
  # arr = Arrow::Decimal128Array.from_values([12345_i128, -50_i128], precision: 10, scale: 2, pool: pool)
  # arr.format_value(0) # => "123.45"
  # arr.format_value(1) # => "-0.50"
  # arr.release
  # ```
  class Decimal128Array < ColumnArray
    include ArrayElements(Int128?)

    # Fixed byte width of each `Decimal128` element (16 bytes / 128 bits).
    BYTE_WIDTH = 16

    # Precomputed powers of 10 from 10^0 .. 10^38 as `UInt128`.
    POW10_U128 = StaticArray(UInt128, 39).new do |i|
      v = 1_u128
      i.times { v = v &* 10_u128 }
      v
    end

    # Logical `DataType::Decimal128(precision, scale)` descriptor for this array.
    getter data_type : DataType
    # Backing 64-byte aligned buffer holding `length` contiguous `Int128` unscaled values.
    getter values : AlignedBuffer
    # Optional null-validity bitmap (`nil` when all elements are valid).
    getter validity : ValidityBitmap?
    # Number of logical elements in this array.
    getter length : Int32

    # Returns the total decimal precision (`1..38`) of this array.
    def precision : UInt8
      @data_type.decimal_precision
    end

    # Returns the decimal scale of this array (negative or above the precision is possible).
    def scale : Int8
      @data_type.decimal_scale
    end

    # Formats a raw `Int128` unscaled value with the given decimal `scale`.
    # Uses a stack-allocated digit buffer for a single String heap allocation.
    # Same as `Decimal.format`.
    def self.format_i128(val : Int128, scale : Int) : String
      Decimal.format(val, scale)
    end

    # Parses a decimal string (e.g. `"-123.45"`, `"0.005"`, `"100"`) into an
    # unscaled `Int128` validated against `precision` (1..38) and `scale`.
    # Performs zero heap allocations on valid inputs. Same as `Decimal.parse`.
    def self.parse(str : String, precision : Int, scale : Int) : Int128
      Decimal.parse(Int128, str, precision, scale)
    end

    # Builds a non-null `Decimal128Array` from an enumerable of unscaled `Int128` values.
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
      byte_len = len.to_i64 * BYTE_WIDTH
      buf = AlignedBuffer.allocate(byte_len, pool: pool, zero: false)
      begin
        if len > 0
          AlignedLibC.memcpy(buf.data_ptr.as(Void*), arr.to_unsafe.as(Void*), byte_len.to_u64)
        end
        new(buf, len, nil, dt)
      rescue ex
        buf.release
        raise ex
      end
    end

    # Builds a nullable `Decimal128Array` from an enumerable of unscaled `Int128?` values.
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
      valid : ValidityBitmap? = nil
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
        valid = vb.finish
        new(buf, len, valid, dt)
      rescue ex
        valid.try(&.release)
        vb.release
        buf.release
        raise ex
      end
    end

    # Wraps an off-GC `values` buffer of `length` `Int128` elements with optional `validity` and `data_type`.
    def initialize(
      @values : AlignedBuffer,
      @length : Int32,
      @validity : ValidityBitmap? = nil,
      @data_type : DataType = DataType.decimal128,
    )
      unless @data_type.decimal128?
        raise TypeError.new("Decimal128Array requires DataType::Decimal128, got #{@data_type}")
      end
      raise ArgumentError.new("Negative Decimal128Array length: #{@length}") if @length < 0
      needed_bytes = @length.to_i64 * BYTE_WIDTH
      if @values.byte_length < needed_bytes
        raise ArgumentError.new(
          "Decimal128Array values buffer too small: #{@values.byte_length} bytes, need #{needed_bytes}"
        )
      end
      if (v = @validity) && v.length != @length
        raise ArgumentError.new("Decimal128Array validity length #{v.length} != length #{@length}")
      end
    end

    # Returns a raw typed pointer to the underlying `Int128` element buffer.
    # Does not keep the array alive, see `Arrow.keep_alive`.
    @[AlwaysInline]
    def values_ptr : Pointer(Int128)
      @values.as_ptr(Int128)
    end

    # Returns a zero-copy `Slice(Int128)` view over all `length` unscaled values.
    # Does not keep the array alive, see `Arrow.keep_alive`.
    @[AlwaysInline]
    def to_slice : Slice(Int128)
      @values.as_slice(Int128, @length)
    end

    # Returns the raw unscaled `Int128` value at `index` without checking nullability.
    @[AlwaysInline]
    def raw_value(index : Int32) : Int128
      values_ptr[index]
    end

    # Returns the unscaled `Int128` element at `index`, or `nil` if null.
    @[AlwaysInline]
    def unsafe_fetch(index : Int) : Int128?
      i = index.to_i32!
      null?(i) ? nil : values_ptr[i]
    end

    # Formats the non-null decimal value at `index` as a scaled decimal string,
    # raising if `index` is out of bounds or null.
    def format_value(index : Int32) : String
      if index < 0 || index >= @length
        raise IndexOutOfBoundsError.new("Index #{index} out of bounds for length #{@length}")
      end
      raise ArgumentError.new("Row #{index} is null in Decimal128Array") if null?(index)
      Decimal128Array.format_i128(values_ptr[index], scale)
    end

    # Formats the decimal value at `index` as a scaled decimal string, or returns `nil` if null.
    def format_value?(index : Int32) : String?
      if index < 0 || index >= @length
        raise IndexOutOfBoundsError.new("Index #{index} out of bounds for length #{@length}")
      end
      return nil if null?(index)
      Decimal128Array.format_i128(values_ptr[index], scale)
    end

    # Materializes all unscaled elements into an `Array(Int128?)`.
    def to_a : Array(Int128?)
      ptr = values_ptr
      if v = @validity
        Array(Int128?).new(@length) { |i| v.valid?(i) ? ptr[i] : nil }
      else
        Array(Int128?).new(@length) { |i| ptr[i] }
      end
    ensure
      Arrow.keep_alive(self)
    end

    # Returns a zero-copy slice of `len` elements starting at `offset`.
    # Caller is responsible for calling `#release` on the returned array.
    def slice(offset : Int32, len : Int32) : Decimal128Array
      if offset < 0 || len < 0 || offset.to_i64 + len.to_i64 > @length.to_i64
        raise IndexOutOfBoundsError.new("Slice [#{offset}, #{offset.to_i64 + len.to_i64}) out of bounds for length #{@length}")
      end
      sliced_vals = @values.slice(offset.to_i64 * BYTE_WIDTH, len.to_i64 * BYTE_WIDTH)
      sliced_valid : ValidityBitmap? = nil
      begin
        sliced_valid = @validity.try(&.slice(offset, len))
        Decimal128Array.new(sliced_vals, len, sliced_valid, @data_type)
      rescue ex
        sliced_valid.try(&.release)
        sliced_vals.release
        raise ex
      end
    end

    # Returns a new handle sharing the underlying value buffer and validity bitmap (increments refcounts).
    def retain : Decimal128Array
      ret_vals = @values.retain
      ret_valid : ValidityBitmap? = nil
      begin
        ret_valid = @validity.try(&.retain)
        Decimal128Array.new(ret_vals, @length, ret_valid, @data_type)
      rescue ex
        ret_valid.try(&.release)
        ret_vals.release
        raise ex
      end
    end

    # Deterministically releases the underlying value buffer and optional validity bitmap.
    def release : Nil
      @values.release
      @validity.try(&.release)
    end
  end

  # Growable zero-boxing builder for `Decimal128Array`.
  class Decimal128ArrayBuilder
    # Number of decimal elements currently appended.
    getter length : Int32 = 0
    # Backing `MemoryPool` used for allocations.
    getter pool : MemoryPool
    # `DataType::Decimal128(precision, scale)` descriptor for the finished array.
    getter data_type : DataType

    @values : TypedBufferBuilder(Int128)
    @validity : ValidityBitmapBuilder

    # Creates a new builder for `data_type` (`DataType::Decimal128`).
    def initialize(
      @data_type : DataType = DataType.decimal128,
      initial_capacity : Int32 = 64,
      @pool : MemoryPool = MemoryPool.default,
    )
      unless @data_type.decimal128?
        raise TypeError.new("Decimal128ArrayBuilder requires DataType::Decimal128, got #{@data_type}")
      end
      @values = TypedBufferBuilder(Int128).new(initial_capacity, pool: @pool)
      @validity = ValidityBitmapBuilder.new(initial_capacity, pool: @pool)
    end

    # Creates a new builder configured with decimal `precision` and `scale`.
    def initialize(
      precision : Int,
      scale : Int,
      initial_capacity : Int32 = 64,
      @pool : MemoryPool = MemoryPool.default,
    )
      @data_type = DataType.decimal128(precision, scale)
      @values = TypedBufferBuilder(Int128).new(initial_capacity, pool: @pool)
      @validity = ValidityBitmapBuilder.new(initial_capacity, pool: @pool)
    end

    # Appends a non-null unscaled `Int128` value.
    @[AlwaysInline]
    def append(value : Int128) : Nil
      # Growing may raise: do that before changing anything, so a failed append can be retried.
      @values.ensure_capacity(1)
      @validity.append(true)
      @values.append(value)
      @length += 1
    end

    # Parses decimal string `str` using `#data_type`'s precision/scale and appends it.
    def append_parsed(str : String) : Nil
      append(Decimal128Array.parse(str, @data_type.decimal_precision, @data_type.decimal_scale))
    end

    # Appends a null entry.
    @[AlwaysInline]
    def append_null : Nil
      @values.ensure_capacity(1)
      @validity.append(false)
      @values.append(0_i128)
      @length += 1
    end

    # Appends `value` if non-nil, or a null entry otherwise.
    @[AlwaysInline]
    def append_nullable(value : Int128?) : Nil
      if value.nil?
        append_null
      else
        append(value)
      end
    end

    # Finalizes the builder, transferring buffer ownership to a new `Decimal128Array`.
    def finish : Decimal128Array
      len = @length
      @length = 0
      vals = @values.finish
      valid : ValidityBitmap? = nil
      begin
        valid = @validity.finish
        Decimal128Array.new(vals, len, valid, @data_type)
      rescue ex
        valid.try(&.release)
        vals.release
        raise ex
      end
    end

    # Releases all internal buffers and resets this builder to empty.
    def release : Nil
      @values.release
      @validity.release
      @length = 0
    end
  end
end
