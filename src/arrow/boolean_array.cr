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
      val_buf = AlignedBuffer.allocate(words.to_i64 * 8_i64, pool: pool, zero: true)
      vb = ValidityBitmapBuilder.new(len, pool: pool)
      valid : ValidityBitmap? = nil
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

        valid = vb.finish
        new(ValidityBitmap.new(val_buf, 0, len), valid, len)
      rescue ex
        valid.try(&.release)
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
      raise ArgumentError.new("Negative BooleanArray length: #{@length}") if @length < 0
      if @values.length < @length
        raise ArgumentError.new("BooleanArray values bitmap length #{@values.length} < length #{@length}")
      end
      if (v = @validity) && v.length != @length
        raise ArgumentError.new("BooleanArray validity length #{v.length} != length #{@length}")
      end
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

    # Counts rows that are both valid (non-null) and `true` in a single
    # zero-allocation word-wise pass.
    def true_count : Int32
      return 0 if @length == 0
      if v = @validity
        val_buf = @values.buffer
        valid_buf = v.buffer
        val_ptr = val_buf.data_ptr
        valid_ptr = valid_buf.data_ptr
        val_len = val_buf.byte_length
        valid_len = valid_buf.byte_length
        val_off = @values.bit_offset.to_i64
        valid_off = v.bit_offset.to_i64
        full_words = @length >> 6
        rem = @length & 63
        total = 0

        if val_off == 0_i64 && valid_off == 0_i64 &&
           val_len >= full_words.to_i64 * 8_i64 && valid_len >= full_words.to_i64 * 8_i64 &&
           (val_ptr.address & 7_u64) == 0_u64 && (valid_ptr.address & 7_u64) == 0_u64
          val_words = val_buf.as_ptr(UInt64)
          valid_words = valid_buf.as_ptr(UInt64)
          full_words.times do |w|
            total += (val_words[w] & valid_words[w]).popcount.to_i32
          end
          if rem > 0
            mask = (1_u64 << rem) - 1_u64
            bit_pos = full_words.to_i64 << 6
            w1 = ValidityBitmap.read_word_at(val_ptr, val_len, bit_pos)
            w2 = ValidityBitmap.read_word_at(valid_ptr, valid_len, bit_pos)
            total += (w1 & w2 & mask).popcount.to_i32
          end
        else
          full_words.times do |w|
            bit_off = w.to_i64 << 6
            w1 = ValidityBitmap.read_word_at(val_ptr, val_len, val_off + bit_off)
            w2 = ValidityBitmap.read_word_at(valid_ptr, valid_len, valid_off + bit_off)
            total += (w1 & w2).popcount.to_i32
          end
          if rem > 0
            mask = (1_u64 << rem) - 1_u64
            bit_off = full_words.to_i64 << 6
            w1 = ValidityBitmap.read_word_at(val_ptr, val_len, val_off + bit_off)
            w2 = ValidityBitmap.read_word_at(valid_ptr, valid_len, valid_off + bit_off)
            total += (w1 & w2 & mask).popcount.to_i32
          end
        end
        total
      else
        @values.valid_count
      end
    end

    def to_a : Array(Bool?)
      vals = @values
      if v = @validity
        Array(Bool?).new(@length) { |i| v.valid?(i) ? vals.valid?(i) : nil }
      else
        Array(Bool?).new(@length) { |i| vals.valid?(i) }
      end
    end

    def slice(offset : Int32, len : Int32) : BooleanArray
      if offset < 0 || len < 0 || offset.to_i64 + len.to_i64 > @length.to_i64
        raise IndexOutOfBoundsError.new("Slice [#{offset}, #{offset.to_i64 + len.to_i64}) out of bounds for length #{@length}")
      end
      sliced_vals = @values.slice(offset, len)
      sliced_valid : ValidityBitmap? = nil
      begin
        sliced_valid = @validity.try(&.slice(offset, len))
        BooleanArray.new(sliced_vals, sliced_valid, len)
      rescue ex
        sliced_valid.try(&.release)
        sliced_vals.release
        raise ex
      end
    end

    def retain : BooleanArray
      ret_vals = @values.retain
      ret_valid : ValidityBitmap? = nil
      begin
        ret_valid = @validity.try(&.retain)
        BooleanArray.new(ret_vals, ret_valid, @length)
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

  # Growable bit-packed builder for `BooleanArray`.
  class BooleanArrayBuilder
    getter length : Int32 = 0
    getter pool : MemoryPool

    @values_buf : AlignedBuffer?
    @capacity_bits : Int64 = 0_i64
    @validity : ValidityBitmapBuilder

    def initialize(initial_capacity : Int32 = 64, @pool : MemoryPool = MemoryPool.default)
      raise ArgumentError.new("Negative BooleanArrayBuilder initial_capacity: #{initial_capacity}") if initial_capacity < 0
      @validity = ValidityBitmapBuilder.new(initial_capacity, pool: @pool)
      if initial_capacity > 0
        words = (initial_capacity.to_i64 + 63_i64) >> 6
        @values_buf = AlignedBuffer.allocate(words * 8_i64, pool: @pool, zero: true)
        @capacity_bits = words * 64_i64
      end
    end

    @[AlwaysInline]
    def append(value : Bool) : Nil
      ensure_capacity(@length.to_i64 + 1_i64)
      if value
        buf = @values_buf.not_nil!
        buf.data_ptr[@length >> 3] |= (1_u8 << (@length & 7))
      end
      @validity.append(true)
      @length += 1
    end

    @[AlwaysInline]
    def append_null : Nil
      ensure_capacity(@length.to_i64 + 1_i64)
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
      @capacity_bits = 0_i64

      val_buf = if buf && len == 0
                  buf.release
                  AlignedBuffer.allocate(0_i64, pool: @pool, zero: true)
                else
                  buf || AlignedBuffer.allocate(0_i64, pool: @pool, zero: true)
                end
      valid : ValidityBitmap? = nil
      begin
        valid = @validity.finish
        BooleanArray.new(ValidityBitmap.new(val_buf, 0, len), valid, len)
      rescue ex
        valid.try(&.release)
        val_buf.release
        raise ex
      end
    end

    def release : Nil
      if buf = @values_buf
        @values_buf = nil
        buf.release
      end
      @validity.release
      @length = 0
      @capacity_bits = 0_i64
    end

    private def ensure_capacity(needed_bits : Int64) : Nil
      return if needed_bits <= @capacity_bits

      new_bits = Math.max(Math.max(@capacity_bits * 2_i64, needed_bits), 64_i64)
      new_words = (new_bits + 63_i64) >> 6
      new_buf = AlignedBuffer.allocate(new_words * 8_i64, pool: @pool, zero: true)
      if old = @values_buf
        old_bytes = (@length.to_i64 + 7_i64) >> 3
        if old_bytes > 0
          AlignedLibC.memcpy(new_buf.data_ptr.as(Void*), old.data_ptr.as(Void*), old_bytes.to_u64)
        end
        old.release
      end
      @values_buf = new_buf
      @capacity_bits = new_words * 64_i64
    end
  end
end
