require "./array"

module Arrow
  # Bit-packed columnar boolean array (`1` = true, `0` = false) with optional
  # validity bitmap for SQL three-valued logic.
  class BooleanArray < ColumnArray
    getter values : ValidityBitmap
    getter validity : ValidityBitmap?
    getter length : Int32

    def data_type : DataType
      DataType.boolean
    end

    def self.from_values(
      items : Enumerable(Bool),
      pool : MemoryPool = MemoryPool.default,
    ) : BooleanArray
      bm = ValidityBitmap.from_bools(items, pool: pool)
      new(bm, nil, bm.length)
    end

    def self.from_nullable(
      items : Enumerable(Bool?),
      pool : MemoryPool = MemoryPool.default,
    ) : BooleanArray
      arr = items.is_a?(Array(Bool?)) ? items : items.to_a
      len = arr.size
      words = ValidityBitmap.words_for_bits(len)
      val_buf = AlignedBuffer.allocate(words.to_i64 * 8, pool: pool, zero: true)
      vb = ValidityBitmapBuilder.new(len, pool: pool)
      begin
        val_ptr = val_buf.data_ptr

        arr.each_with_index do |v, i|
          if v.nil?
            vb.append(false)
          else
            val_ptr[i >> 3] |= (1_u8 << (i & 7)) if v
            vb.append(true)
          end
        end

        new(ValidityBitmap.new(val_buf, 0, len), vb.finish, len)
      rescue ex
        vb.release
        val_buf.release
        raise ex
      end
    end

    def initialize(
      @values : ValidityBitmap,
      @validity : ValidityBitmap? = nil,
      @length : Int32 = @values.length,
    )
    end

    @[AlwaysInline]
    def raw_value(index : Int32) : Bool
      @values.valid?(index)
    end

    def [](index : Int32) : Bool?
      if index < 0 || index >= @length
        raise IndexOutOfBoundsError.new("Index #{index} out of bounds for length #{@length}")
      end
      return nil if null?(index)
      @values.valid?(index)
    end

    # Counts rows that are both valid (non-null) and `true`.
    def true_count : Int32
      if v = @validity
        combined = @values.bitwise_and(v, @values.buffer.pool)
        begin
          combined.valid_count
        ensure
          combined.release
        end
      else
        @values.valid_count
      end
    end

    def to_a : Array(Bool?)
      Array(Bool?).new(@length) { |i| self[i] }
    end

    def slice(offset : Int32, len : Int32) : BooleanArray
      if offset < 0 || len < 0 || offset + len > @length
        raise IndexOutOfBoundsError.new("Slice [#{offset}, #{offset + len}) out of bounds for length #{@length}")
      end
      BooleanArray.new(
        @values.slice(offset, len),
        @validity.try(&.slice(offset, len)),
        len
      )
    end

    def retain : BooleanArray
      BooleanArray.new(@values.retain, @validity.try(&.retain), @length)
    end

    def release : Nil
      @values.release
      @validity.try(&.release)
    end
  end

  # Growable bit-packed builder for `BooleanArray`.
  class BooleanArrayBuilder
    getter length : Int32 = 0
    getter pool : MemoryPool

    @values_buf : AlignedBuffer?
    @capacity_bits : Int32 = 0
    @validity : ValidityBitmapBuilder

    def initialize(initial_capacity : Int32 = 64, @pool : MemoryPool = MemoryPool.default)
      @validity = ValidityBitmapBuilder.new(initial_capacity, pool: @pool)
      if initial_capacity > 0
        words = ValidityBitmap.words_for_bits(initial_capacity)
        @values_buf = AlignedBuffer.allocate(words.to_i64 * 8, pool: @pool, zero: true)
        @capacity_bits = words * 64
      end
    end

    @[AlwaysInline]
    def append(value : Bool) : Nil
      ensure_capacity(@length + 1)
      if value
        buf = @values_buf.not_nil!
        buf.data_ptr[@length >> 3] |= (1_u8 << (@length & 7))
      end
      @validity.append(true)
      @length += 1
    end

    @[AlwaysInline]
    def append_null : Nil
      ensure_capacity(@length + 1)
      @validity.append(false)
      @length += 1
    end

    @[AlwaysInline]
    def append_nullable(value : Bool?) : Nil
      if value.nil?
        append_null
      else
        append(value)
      end
    end

    def finish : BooleanArray
      len = @length
      buf = @values_buf
      @values_buf = nil
      @length = 0
      @capacity_bits = 0

      val_buf = buf || AlignedBuffer.allocate(0_i64, pool: @pool, zero: true)
      BooleanArray.new(ValidityBitmap.new(val_buf, 0, len), @validity.finish, len)
    end

    def release : Nil
      if buf = @values_buf
        @values_buf = nil
        buf.release
      end
      @validity.release
      @length = 0
      @capacity_bits = 0
    end

    private def ensure_capacity(needed_bits : Int32) : Nil
      return if needed_bits <= @capacity_bits

      new_bits = Math.max(Math.max(@capacity_bits * 2, needed_bits), 64)
      new_words = ValidityBitmap.words_for_bits(new_bits)
      new_buf = AlignedBuffer.allocate(new_words.to_i64 * 8, pool: @pool, zero: true)
      if old = @values_buf
        old_bytes = ValidityBitmap.bytes_for_bits(@length)
        if old_bytes > 0
          AlignedLibC.memcpy(new_buf.data_ptr.as(Void*), old.data_ptr.as(Void*), old_bytes.to_u64)
        end
        old.release
      end
      @values_buf = new_buf
      @capacity_bits = new_words * 64
    end
  end
end
