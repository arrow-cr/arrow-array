require "./array"
require "./decimal"
require "./float16"

module Arrow
  # Contiguous, 64-byte aligned columnar array for fixed-width primitive types.
  #
  # `T` is the physical type and `#data_type` says what the values mean:
  #
  # | `T` | default type | other types stored the same way |
  # |---|---|---|
  # | `Int32` | `Int32` | `Date32`, `Time32`, `Decimal32` |
  # | `Int64` | `Int64` | `Date64`, `Time64`, `Timestamp`, `Duration`, `Decimal64` |
  # | `Int256` | `Decimal256(76, 0)` | |
  # | other integers, `Float16`, `Float32`, `Float64` | themselves | |
  #
  # Element buffers live off-GC in `AlignedBuffer`, allowing LLVM to
  # auto-vectorize tight `Pointer(T)` loops to NEON/AVX2 SIMD instructions.
  #
  # ```
  # pool = Arrow::MemoryPool.new
  # arr = Arrow::Int64Array.from_values([10_i64, 20_i64, 30_i64], pool: pool)
  # arr.to_slice.sum # => 60_i64
  # arr.release
  # ```
  class PrimitiveArray(T) < ColumnArray
    include ArrayElements(T?)

    # Logical `Arrow::DataType` for this primitive array (e.g. `Int32`, `Date32`, `Timestamp`).
    getter data_type : DataType
    # Backing 64-byte aligned buffer holding `length` contiguous elements of type `T`.
    getter values : AlignedBuffer
    # Optional null-validity bitmap (`nil` when all elements are valid).
    getter validity : ValidityBitmap?
    # Number of logical elements in this array.
    getter length : Int32

    # Returns the canonical `DataType` corresponding to element type `T`.
    def self.default_data_type : DataType
      {% if T == Int8 %}
        DataType.int8
      {% elsif T == Int16 %}
        DataType.int16
      {% elsif T == Int32 %}
        DataType.int32
      {% elsif T == Int64 %}
        DataType.int64
      {% elsif T == UInt8 %}
        DataType.uint8
      {% elsif T == UInt16 %}
        DataType.uint16
      {% elsif T == UInt32 %}
        DataType.uint32
      {% elsif T == UInt64 %}
        DataType.uint64
      {% elsif T == Float32 %}
        DataType.float32
      {% elsif T == Float64 %}
        DataType.float64
      {% elsif T == Float16 %}
        DataType.float16
      {% elsif T == Int256 %}
        DataType.decimal256
      {% else %}
        {% raise "Unsupported PrimitiveArray element type: #{T}" %}
      {% end %}
    end

    # Builds a non-null `PrimitiveArray(T)` by copying `items` into an off-GC `AlignedBuffer`.
    def self.from_values(
      items : Enumerable(T),
      pool : MemoryPool = MemoryPool.default,
      data_type : DataType = default_data_type,
    ) : PrimitiveArray(T)
      arr = items.is_a?(Array(T)) ? items : items.to_a
      len = arr.size
      byte_len = len.to_i64 * sizeof(T).to_i64
      buf = AlignedBuffer.allocate(byte_len, pool: pool, zero: false)
      begin
        if len > 0
          AlignedLibC.memcpy(buf.data_ptr.as(Void*), arr.to_unsafe.as(Void*), byte_len.to_u64)
        end
        new(buf, len, nil, data_type)
      rescue ex
        buf.release
        raise ex
      end
    end

    # Builds a nullable `PrimitiveArray(T)` from an enumerable of `T?`,
    # allocating a `ValidityBitmap` only if at least one element is `nil`.
    def self.from_nullable(
      items : Enumerable(T?),
      pool : MemoryPool = MemoryPool.default,
      data_type : DataType = default_data_type,
    ) : PrimitiveArray(T)
      arr = items.is_a?(Array(T?)) ? items : items.to_a
      len = arr.size
      buf = AlignedBuffer.allocate(len.to_i64 * sizeof(T).to_i64, pool: pool, zero: true)
      vb = ValidityBitmapBuilder.new(len, pool: pool)
      valid : ValidityBitmap? = nil
      begin
        ptr = buf.as_ptr(T)

        arr.each_with_index do |v, i|
          if v.nil?
            vb.append(false)
          else
            ptr[i] = v
            vb.append(true)
          end
        end

        valid = vb.finish
        new(buf, len, valid, data_type)
      rescue ex
        valid.try(&.release)
        vb.release
        buf.release
        raise ex
      end
    end

    # Wraps an off-GC `values` buffer of `length` elements with optional `validity` and `data_type`.
    def initialize(
      @values : AlignedBuffer,
      @length : Int32,
      @validity : ValidityBitmap? = nil,
      @data_type : DataType = PrimitiveArray(T).default_data_type,
    )
      raise ArgumentError.new("Negative PrimitiveArray length: #{@length}") if @length < 0
      needed_bytes = @length.to_i64 * sizeof(T).to_i64
      if @values.byte_length < needed_bytes
        raise ArgumentError.new(
          "PrimitiveArray values buffer too small: #{@values.byte_length} bytes, need #{needed_bytes}"
        )
      end
      if (v = @validity) && v.length != @length
        raise ArgumentError.new("PrimitiveArray validity length #{v.length} != length #{@length}")
      end
    end

    # Internal fast constructor skipping buffer/validity length validation for
    # already-checked `slice`, `retain`, and builder `finish` paths.
    protected def initialize(
      *,
      unchecked_values @values : AlignedBuffer,
      @length : Int32,
      @validity : ValidityBitmap?,
      @data_type : DataType,
    )
    end

    # Returns a raw typed pointer to the start of the element buffer.
    # Does not keep the array alive, see `Arrow.keep_alive`.
    @[AlwaysInline]
    def values_ptr : Pointer(T)
      @values.as_ptr(T)
    end

    # Returns a zero-copy `Slice(T)` view over all `length` elements (ignoring nulls).
    # Does not keep the array alive, see `Arrow.keep_alive`.
    @[AlwaysInline]
    def to_slice : Slice(T)
      @values.as_slice(T, @length)
    end

    # Returns the raw value at `index` without checking nullability.
    @[AlwaysInline]
    def raw_value(index : Int32) : T
      values_ptr[index]
    end

    # Returns the nullable element at `index` without bounds checking.
    @[AlwaysInline]
    def unsafe_fetch(index : Int) : T?
      i = index.to_i32!
      null?(i) ? nil : values_ptr[i]
    end

    # Formats the decimal at `index` (`Decimal32`, `Decimal64`, or `Decimal256` arrays) as text,
    # raising if `index` is out of bounds or null.
    def format_value(index : Int32) : String
      format_value?(index) || raise ArgumentError.new("Row #{index} is null in PrimitiveArray")
    end

    # Formats the decimal at `index` (`Decimal32`, `Decimal64`, or `Decimal256` arrays) as text,
    # or returns `nil` if it is null.
    def format_value?(index : Int32) : String?
      if index < 0 || index >= @length
        raise IndexOutOfBoundsError.new("Index #{index} out of bounds for length #{@length}")
      end
      scale = @data_type.decimal_scale
      {% if T == Int32 || T == Int64 || T == Int256 %}
        null?(index) ? nil : Decimal.format(values_ptr[index], scale)
      {% else %}
        raise TypeError.new("PrimitiveArray({{T}}) does not store #{@data_type} values")
      {% end %}
    end

    # Iterates over every logical element in this array, yielding `T` or `nil` for null slots.
    def each(& : T? ->) : Nil
      ptr = values_ptr
      len = @length
      if v = @validity
        # The bitmap's pointer is taken once: reading it checks that it is not released.
        bits = v.buffer.data_ptr
        bit = v.bit_offset.to_i64
        i = 0
        while i < len
          valid = ((bits[bit >> 3] >> (bit & 7)) & 1_u8) != 0_u8
          yield valid ? ptr[i] : nil
          bit &+= 1
          i &+= 1
        end
      else
        i = 0
        while i < len
          yield ptr[i]
          i &+= 1
        end
      end
    ensure
      Arrow.keep_alive(self)
    end

    # Materializes all elements into an `Array(T?)`.
    def to_a : Array(T?)
      result = Array(T?).new(@length)
      each { |value| result << value }
      result
    end

    # Returns a zero-copy slice of `len` elements starting at `offset`.
    # Caller is responsible for calling `#release` on the returned array.
    def slice(offset : Int32, len : Int32) : PrimitiveArray(T)
      if offset < 0 || len < 0 || offset.to_i64 + len.to_i64 > @length.to_i64
        raise IndexOutOfBoundsError.new("Slice [#{offset}, #{offset.to_i64 + len.to_i64}) out of bounds for length #{@length}")
      end
      elem_size = sizeof(T).to_i64
      sliced_vals = @values.slice(offset.to_i64 * elem_size, len.to_i64 * elem_size)
      if v = @validity
        sliced_valid : ValidityBitmap? = nil
        begin
          sliced_valid = v.slice(offset, len)
          PrimitiveArray(T).new(unchecked_values: sliced_vals, length: len, validity: sliced_valid, data_type: @data_type)
        rescue ex
          sliced_valid.try(&.release)
          sliced_vals.release
          raise ex
        end
      else
        PrimitiveArray(T).new(unchecked_values: sliced_vals, length: len, validity: nil, data_type: @data_type)
      end
    end

    # Returns a new handle sharing the underlying value buffer and validity bitmap (increments refcounts).
    def retain : PrimitiveArray(T)
      ret_vals = @values.retain
      if v = @validity
        ret_valid : ValidityBitmap? = nil
        begin
          ret_valid = v.retain
          PrimitiveArray(T).new(unchecked_values: ret_vals, length: @length, validity: ret_valid, data_type: @data_type)
        rescue ex
          ret_valid.try(&.release)
          ret_vals.release
          raise ex
        end
      else
        PrimitiveArray(T).new(unchecked_values: ret_vals, length: @length, validity: nil, data_type: @data_type)
      end
    end

    # Deterministically releases the underlying value buffer and optional validity bitmap.
    def release : Nil
      @values.release
      @validity.try(&.release)
    end
  end

  # Growable zero-boxing builder for `PrimitiveArray(T)`.
  # Flattens value pointer/capacity and lazily allocates `ValidityBitmapBuilder`
  # only upon the first null, eliminating pointer chasing on hot append loops.
  #
  # ```
  # pool = Arrow::MemoryPool.new
  # builder = Arrow::PrimitiveArrayBuilder(Int64).new(4, pool: pool)
  # builder.append(10_i64)
  # builder.append_null
  # arr = builder.finish
  # arr.to_a # => [10_i64, nil]
  # arr.release
  # ```
  class PrimitiveArrayBuilder(T)
    # Number of elements currently appended to this builder.
    getter length : Int32 = 0
    # Backing `MemoryPool` used for allocations.
    getter pool : MemoryPool
    # Logical `DataType` attached to the finished array (e.g. `DataType.date32` for `Int32`).
    getter data_type : DataType

    @allocation : RawAllocation? = nil
    @ptr : Pointer(T) = Pointer(T).null
    @capacity : Int32 = 0
    @validity : ValidityBitmapBuilder? = nil

    # Creates a new `PrimitiveArrayBuilder(T)` pre-allocating space for `initial_capacity` elements.
    def initialize(
      initial_capacity : Int32 = 64,
      @pool : MemoryPool = MemoryPool.default,
      @data_type : DataType = PrimitiveArray(T).default_data_type,
    )
      raise ArgumentError.new("Negative PrimitiveArrayBuilder initial_capacity: #{initial_capacity}") if initial_capacity < 0
      if initial_capacity > 0
        elem_size = sizeof(T).to_i64
        byte_req = initial_capacity.to_i64 * elem_size
        alloc = @pool.allocate_allocation(byte_req, zero: false)
        @allocation = alloc
        @ptr = alloc.pointer.as(Pointer(T))
        @capacity = Math.min(alloc.capacity // elem_size, Int32::MAX.to_i64).to_i32
      end
    end

    # Appends a non-null `value` of type `T`.
    @[AlwaysInline]
    def append(value : T) : Nil
      len = @length
      grow(len.to_i64 + 1_i64) if len == @capacity
      @ptr[len] = value
      if v = @validity
        v.append(true)
      end
      @length = len &+ 1
    end

    # Appends a null entry, lazily materializing the validity bitmap on first null.
    @[AlwaysInline]
    def append_null : Nil
      len = @length
      grow(len.to_i64 + 1_i64) if len == @capacity
      @ptr[len] = T.zero
      v = @validity || init_validity(len)
      v.append(false)
      @length = len &+ 1
    end

    # Parses decimal text with the precision and scale of `#data_type` (`Decimal32`,
    # `Decimal64`, or `Decimal256`) and appends it.
    def append_parsed(str : String) : Nil
      precision = @data_type.decimal_precision
      {% if T == Int32 || T == Int64 || T == Int256 %}
        append(Decimal.parse(T, str, precision, @data_type.decimal_scale))
      {% else %}
        raise TypeError.new("PrimitiveArrayBuilder({{T}}) does not store #{@data_type} values")
      {% end %}
    end

    # Appends `value` if non-nil, or a null entry otherwise.
    @[AlwaysInline]
    def append_nullable(value : T?) : Nil
      if value.nil?
        append_null
      else
        append(value)
      end
    end

    # Finalizes the builder, transferring buffer ownership to a new `PrimitiveArray(T)`.
    def finish : PrimitiveArray(T)
      len = @length
      alloc = @allocation
      v = @validity
      @allocation = nil
      @ptr = Pointer(T).null
      @length = 0
      @capacity = 0
      @validity = nil

      blen = len.to_i64 * sizeof(T).to_i64
      vals = if alloc
               if blen == 0
                 alloc.release
                 AlignedBuffer.allocate(0_i64, pool: @pool)
               else
                 AlignedBuffer.new(unchecked_allocation: alloc, byte_offset: 0_i64, byte_length: blen)
               end
             else
               AlignedBuffer.allocate(0_i64, pool: @pool)
             end
      valid : ValidityBitmap? = nil
      begin
        valid = v ? v.finish : nil
        PrimitiveArray(T).new(unchecked_values: vals, length: len, validity: valid, data_type: @data_type)
      rescue ex
        valid.try(&.release)
        vals.release
        raise ex
      end
    end

    # Releases all internal buffers and resets this builder to empty.
    def release : Nil
      if alloc = @allocation
        @allocation = nil
        @ptr = Pointer(T).null
        @capacity = 0
        alloc.release
      end
      if v = @validity
        @validity = nil
        v.release
      end
      @length = 0
    end

    # Lazily allocates the validity bitmap builder and backfills `prior_valid` valid bits.
    @[NoInline]
    private def init_validity(prior_valid : Int32) : ValidityBitmapBuilder
      cap = Math.max(@capacity, prior_valid + 1)
      v = ValidityBitmapBuilder.new(cap, pool: @pool)
      v.append_valid_run(prior_valid) if prior_valid > 0
      @validity = v
      v
    end

    # Grows the underlying `RawAllocation` to hold at least `needed` elements of type `T`.
    @[NoInline]
    private def grow(needed : Int64) : Nil
      if needed > Int32::MAX
        raise OverflowError.new("PrimitiveArrayBuilder length #{needed} exceeds Int32::MAX")
      end
      elem_size = sizeof(T).to_i64
      min_elems = Math.max(64_i64 // elem_size, 1_i64)
      doubled = @capacity == 0 ? min_elems : @capacity.to_i64 * 2_i64
      new_cap_elems = Math.max(doubled, needed)
      new_cap_elems = Int32::MAX.to_i64 if new_cap_elems > Int32::MAX.to_i64

      if new_cap_elems > Int64::MAX // elem_size
        raise OverflowError.new("PrimitiveArrayBuilder byte capacity overflow for #{new_cap_elems} elements of size #{elem_size}")
      end
      byte_req = new_cap_elems * elem_size
      alloc = @pool.allocate_allocation(byte_req, zero: false)
      raw = alloc.pointer
      if old = @allocation
        if @length > 0
          AlignedLibC.memcpy(raw.as(Void*), old.pointer.as(Void*), (@length.to_i64 * elem_size).to_u64)
        end
        old.release
      end
      @allocation = alloc
      @ptr = raw.as(Pointer(T))
      @capacity = Math.min(alloc.capacity // elem_size, Int32::MAX.to_i64).to_i32
    end
  end

  # Signed 8-bit integer columnar array (`PrimitiveArray(Int8)`).
  alias Int8Array = PrimitiveArray(Int8)
  # Signed 16-bit integer columnar array (`PrimitiveArray(Int16)`).
  alias Int16Array = PrimitiveArray(Int16)
  # Signed 32-bit integer columnar array (`PrimitiveArray(Int32)`).
  alias Int32Array = PrimitiveArray(Int32)
  # Signed 64-bit integer columnar array (`PrimitiveArray(Int64)`).
  alias Int64Array = PrimitiveArray(Int64)
  # Unsigned 8-bit integer columnar array (`PrimitiveArray(UInt8)`).
  alias UInt8Array = PrimitiveArray(UInt8)
  # Unsigned 16-bit integer columnar array (`PrimitiveArray(UInt16)`).
  alias UInt16Array = PrimitiveArray(UInt16)
  # Unsigned 32-bit integer columnar array (`PrimitiveArray(UInt32)`).
  alias UInt32Array = PrimitiveArray(UInt32)
  # Unsigned 64-bit integer columnar array (`PrimitiveArray(UInt64)`).
  alias UInt64Array = PrimitiveArray(UInt64)
  # 32-bit IEEE-754 floating-point columnar array (`PrimitiveArray(Float32)`).
  alias Float32Array = PrimitiveArray(Float32)
  # 64-bit IEEE-754 floating-point columnar array (`PrimitiveArray(Float64)`).
  alias Float64Array = PrimitiveArray(Float64)
  # 16-bit IEEE-754 floating-point columnar array (`PrimitiveArray(Float16)`).
  alias Float16Array = PrimitiveArray(Float16)
  # Columnar array of 256-bit unscaled decimals, `Decimal256` (`PrimitiveArray(Int256)`).
  alias Int256Array = PrimitiveArray(Int256)
end
