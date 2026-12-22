require "./array"

module Arrow
  # Contiguous, 64-byte aligned columnar array for fixed-width primitive types.
  #
  # Element buffers live off-GC in `AlignedBuffer`, allowing LLVM to
  # auto-vectorize tight `Pointer(T)` loops to NEON/AVX2 SIMD instructions.
  class PrimitiveArray(T) < ColumnArray
    getter data_type : DataType
    getter values : AlignedBuffer
    getter validity : ValidityBitmap?
    getter length : Int32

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
      {% else %}
        {% raise "Unsupported PrimitiveArray element type: #{T}" %}
      {% end %}
    end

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

    @[AlwaysInline]
    def values_ptr : Pointer(T)
      @values.as_ptr(T)
    end

    @[AlwaysInline]
    def to_slice : Slice(T)
      @values.as_slice(T, @length)
    end

    @[AlwaysInline]
    def raw_value(index : Int32) : T
      values_ptr[index]
    end

    def [](index : Int32) : T?
      if index < 0 || index >= @length
        raise IndexOutOfBoundsError.new("Index #{index} out of bounds for length #{@length}")
      end
      return nil if null?(index)
      values_ptr[index]
    end

    def to_a : Array(T?)
      ptr = values_ptr
      if v = @validity
        Array(T?).new(@length) { |i| v.valid?(i) ? ptr[i] : nil }
      else
        Array(T?).new(@length) { |i| ptr[i] }
      end
    end

    def slice(offset : Int32, len : Int32) : PrimitiveArray(T)
      if offset < 0 || len < 0 || offset.to_i64 + len.to_i64 > @length.to_i64
        raise IndexOutOfBoundsError.new("Slice [#{offset}, #{offset.to_i64 + len.to_i64}) out of bounds for length #{@length}")
      end
      elem_size = sizeof(T).to_i64
      sliced_vals = @values.slice(offset.to_i64 * elem_size, len.to_i64 * elem_size)
      sliced_valid : ValidityBitmap? = nil
      begin
        sliced_valid = @validity.try(&.slice(offset, len))
        PrimitiveArray(T).new(sliced_vals, len, sliced_valid, @data_type)
      rescue ex
        sliced_valid.try(&.release)
        sliced_vals.release
        raise ex
      end
    end

    def retain : PrimitiveArray(T)
      ret_vals = @values.retain
      ret_valid : ValidityBitmap? = nil
      begin
        ret_valid = @validity.try(&.retain)
        PrimitiveArray(T).new(ret_vals, @length, ret_valid, @data_type)
      rescue ex
        ret_valid.try(&.release)
        ret_vals.release
        raise ex
      end
    end

    def release : Nil
      @values.release
      @validity.try(&.release)
    end
  end

  # Growable zero-boxing builder for `PrimitiveArray(T)`.
  class PrimitiveArrayBuilder(T)
    getter length : Int32 = 0
    getter pool : MemoryPool
    getter data_type : DataType

    @values : TypedBufferBuilder(T)
    @validity : ValidityBitmapBuilder

    def initialize(
      initial_capacity : Int32 = 64,
      @pool : MemoryPool = MemoryPool.default,
      @data_type : DataType = PrimitiveArray(T).default_data_type,
    )
      @values = TypedBufferBuilder(T).new(initial_capacity, pool: @pool)
      @validity = ValidityBitmapBuilder.new(initial_capacity, pool: @pool)
    end

    @[AlwaysInline]
    def append(value : T) : Nil
      @values.append(value)
      @validity.append(true)
      @length += 1
    end

    @[AlwaysInline]
    def append_null : Nil
      @values.append(T.zero)
      @validity.append(false)
      @length += 1
    end

    @[AlwaysInline]
    def append_nullable(value : T?) : Nil
      if value.nil?
        append_null
      else
        append(value)
      end
    end

    def finish : PrimitiveArray(T)
      len = @length
      @length = 0
      vals = @values.finish
      valid : ValidityBitmap? = nil
      begin
        valid = @validity.finish
        PrimitiveArray(T).new(vals, len, valid, @data_type)
      rescue ex
        valid.try(&.release)
        vals.release
        raise ex
      end
    end

    def release : Nil
      @values.release
      @validity.release
      @length = 0
    end
  end

  alias Int8Array = PrimitiveArray(Int8)
  alias Int16Array = PrimitiveArray(Int16)
  alias Int32Array = PrimitiveArray(Int32)
  alias Int64Array = PrimitiveArray(Int64)
  alias UInt8Array = PrimitiveArray(UInt8)
  alias UInt16Array = PrimitiveArray(UInt16)
  alias UInt32Array = PrimitiveArray(UInt32)
  alias UInt64Array = PrimitiveArray(UInt64)
  alias Float32Array = PrimitiveArray(Float32)
  alias Float64Array = PrimitiveArray(Float64)
end
