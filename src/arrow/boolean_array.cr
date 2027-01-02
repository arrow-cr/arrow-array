require "./array"

module Arrow
  # Bit-packed columnar boolean array (`1` = true, `0` = false) with optional
  # validity bitmap for SQL three-valued logic.
  #
  # ```
  # pool = Arrow::MemoryPool.new
  # flags = Arrow::BooleanArray.from_nullable([true, nil, false, true], pool: pool)
  # flags.true_count # => 2
  # flags.release
  # ```
  class BooleanArray < ColumnArray
    include ArrayElements(Bool?)

    # Bit-packed `ValidityBitmap` storing the boolean values (`1` = `true`, `0` = `false`).
    getter values : ValidityBitmap
    # Optional null-validity bitmap (`nil` when all elements are valid).
    getter validity : ValidityBitmap?
    # Number of logical boolean elements in this array.
    getter length : Int32

    # Returns `Arrow::DataType.boolean`.
    def data_type : DataType
      DataType.boolean
    end

    # Builds a non-null `BooleanArray` from an enumerable of booleans.
    def self.from_values(
      items : Enumerable(Bool),
      pool : MemoryPool = MemoryPool.default,
    ) : BooleanArray
      bm = ValidityBitmap.from_bools(items, pool: pool)
      new(bm, nil, bm.length)
    end

    # Builds a nullable `BooleanArray` from an enumerable of `Bool?`, allocating
    # a validity bitmap only if at least one element is `nil`.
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

    # Wraps a bit-packed `values` bitmap and optional `validity` bitmap as a `BooleanArray`
    # of `length` rows (defaults to `values.length`).
    def initialize(
      @values : ValidityBitmap,
      @validity : ValidityBitmap? = nil,
      length : Int32? = nil,
    )
      @length = length || @values.length
      raise ArgumentError.new("Negative BooleanArray length: #{@length}") if @length < 0
      if @values.length < @length
        raise ArgumentError.new("BooleanArray values bitmap length #{@values.length} < length #{@length}")
      end
      if (v = @validity) && v.length != @length
        raise ArgumentError.new("BooleanArray validity length #{v.length} != length #{@length}")
      end
    end

    # Returns the raw boolean bit at `index` without checking nullability.
    @[AlwaysInline]
    def raw_value(index : Int32) : Bool
      @values.valid?(index)
    end

    # Returns the nullable boolean value at `index` without bounds checking.
    @[AlwaysInline]
    def unsafe_fetch(index : Int) : Bool?
      i = index.to_i32!
      null?(i) ? nil : @values.valid?(i)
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
      elsif @values.length == @length
        @values.valid_count
      else
        # The values bitmap may be longer than the array: count only our rows.
        ValidityBitmap.new(@values.buffer, @values.bit_offset, @length).valid_count
      end
    ensure
      Arrow.keep_alive(self)
    end

    # Materializes all elements into an `Array(Bool?)`.
    def to_a : Array(Bool?)
      vals = @values
      if v = @validity
        Array(Bool?).new(@length) { |i| v.valid?(i) ? vals.valid?(i) : nil }
      else
        Array(Bool?).new(@length) { |i| vals.valid?(i) }
      end
    end

    # Returns a zero-copy slice of `len` elements starting at `offset`.
    # Caller is responsible for calling `#release` on the returned array.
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

    # Returns a new handle sharing the underlying bitmaps (increments refcounts).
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

    # Deterministically releases the values bitmap and optional validity bitmap.
    def release : Nil
      @values.release
      @validity.try(&.release)
    end
  end

  # Growable bit-packed builder for `BooleanArray`.
  #
  # ```
  # pool = Arrow::MemoryPool.new
  # b = Arrow::BooleanArrayBuilder.new(4, pool: pool)
  # b.append(true)
  # b.append_null
  # arr = b.finish
  # arr.to_a # => [true, nil]
  # arr.release
  # ```
  class BooleanArrayBuilder
    # Number of elements currently appended to this builder.
    getter length : Int32 = 0
    # Backing `MemoryPool` used for allocations.
    getter pool : MemoryPool

    @values_buf : AlignedBuffer? = nil
    @values_ptr : Pointer(UInt8) = Pointer(UInt8).null
    @capacity_bits : Int64 = 0_i64
    @validity : ValidityBitmapBuilder? = nil

    # Creates a new `BooleanArrayBuilder` pre-allocating space for `initial_capacity` bits.
    def initialize(initial_capacity : Int32 = 64, @pool : MemoryPool = MemoryPool.default)
      raise ArgumentError.new("Negative BooleanArrayBuilder initial_capacity: #{initial_capacity}") if initial_capacity < 0
      if initial_capacity > 0
        words = (initial_capacity.to_i64 + 63_i64) >> 6
        buf = AlignedBuffer.allocate(words * 8_i64, pool: @pool, zero: true)
        @values_buf = buf
        @values_ptr = buf.data_ptr
        @capacity_bits = Math.min(words * 64_i64, Int32::MAX.to_i64)
      end
    end

    # Appends a non-null boolean `value`.
    @[AlwaysInline]
    def append(value : Bool) : Nil
      len = @length
      grow_values(len.to_i64 + 1_i64) if len.to_i64 >= @capacity_bits
      # The bitmap first: if growing it fails, the value bit must stay clear for a retry.
      if v = @validity
        v.append(true)
      end
      @values_ptr[len >> 3] |= ((value ? 1_u8 : 0_u8) << (len & 7))
      @length = len &+ 1
    end

    # Appends a null entry, lazily materializing the validity bitmap on first null.
    @[AlwaysInline]
    def append_null : Nil
      len = @length
      grow_values(len.to_i64 + 1_i64) if len.to_i64 >= @capacity_bits
      v = @validity || init_validity(len)
      v.append(false)
      @length = len &+ 1
    end

    # Appends `value` if non-nil, or a null entry otherwise.
    @[AlwaysInline]
    def append_nullable(value : Bool?) : Nil
      if value.nil?
        append_null
      else
        append(value)
      end
    end

    # Finalizes the builder, transferring buffer ownership to a new `BooleanArray`.
    def finish : BooleanArray
      len = @length
      buf = @values_buf
      v = @validity
      @values_buf = nil
      @values_ptr = Pointer(UInt8).null
      @validity = nil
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
        valid = v ? v.finish : nil
        BooleanArray.new(ValidityBitmap.new(val_buf, 0, len), valid, len)
      rescue ex
        valid.try(&.release)
        val_buf.release
        raise ex
      end
    end

    # Releases all internal buffers and resets this builder to empty.
    def release : Nil
      if buf = @values_buf
        @values_buf = nil
        buf.release
      end
      @values_ptr = Pointer(UInt8).null
      if v = @validity
        @validity = nil
        v.release
      end
      @length = 0
      @capacity_bits = 0_i64
    end

    # Lazily allocates the validity bitmap builder and backfills `prior_valid` valid bits.
    @[NoInline]
    private def init_validity(prior_valid : Int32) : ValidityBitmapBuilder
      cap = Math.max(@capacity_bits.to_i32, prior_valid + 1)
      v = ValidityBitmapBuilder.new(cap, pool: @pool)
      v.append_valid_run(prior_valid) if prior_valid > 0
      @validity = v
      v
    end

    # Grows the bit-packed values buffer to hold at least `needed_bits` bits.
    @[NoInline]
    private def grow_values(needed_bits : Int64) : Nil
      if needed_bits > Int32::MAX
        raise OverflowError.new("BooleanArrayBuilder length #{needed_bits} exceeds Int32::MAX")
      end
      new_bits = Math.max(Math.max(@capacity_bits * 2_i64, needed_bits), 64_i64)
      new_words = (new_bits + 63_i64) >> 6
      new_buf = AlignedBuffer.allocate(new_words * 8_i64, pool: @pool, zero: true)
      new_ptr = new_buf.data_ptr
      if old = @values_buf
        old_bytes = (@length.to_i64 + 7_i64) >> 3
        if old_bytes > 0
          AlignedLibC.memcpy(new_ptr.as(Void*), old.data_ptr.as(Void*), old_bytes.to_u64)
        end
        old.release
      end
      @values_buf = new_buf
      @values_ptr = new_ptr
      @capacity_bits = Math.min(new_words * 64_i64, Int32::MAX.to_i64)
    end
  end
end
