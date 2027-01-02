require "./boolean_array"

module Arrow
  # Contiguous off-GC vector of active `UInt32` row indices for late
  # materialization (zero-copy filtering and row permutation).
  #
  # When attached to a `RecordBatch` via `RecordBatch#with_selection`,
  # downstream operators share the exact same column buffers while only
  # allocating this compact index vector.
  #
  # Note: `Indexable` methods (`each`, `[]`, etc.) are convenient for inspection;
  # hot paths should use `#indices_ptr`, `#to_slice`, or `#unsafe_fetch`.
  #
  # ```
  # pool = Arrow::MemoryPool.new
  # mask = Arrow::BooleanArray.from_values([true, false, true], pool: pool)
  # sel = Arrow::SelectionVector.from_boolean_array(mask, pool: pool)
  # sel.to_a # => [0_u32, 2_u32]
  # sel.release
  # mask.release
  # ```
  class SelectionVector
    include ArrayElements(UInt32)

    # Off-GC buffer holding `length` contiguous `UInt32` row indices.
    getter indices : AlignedBuffer
    # Number of selected row indices in this vector.
    getter length : Int32

    # Constructs a `SelectionVector` from an enumerable of `UInt32` row indices.
    def self.from_indices(
      items : Enumerable(UInt32),
      pool : MemoryPool = MemoryPool.default,
    ) : SelectionVector
      arr = items.is_a?(Array(UInt32)) ? items : items.to_a
      len = arr.size
      byte_len = len.to_i64 * sizeof(UInt32).to_i64
      buf = AlignedBuffer.allocate(byte_len, pool: pool, zero: false)
      begin
        if len > 0
          AlignedLibC.memcpy(buf.data_ptr.as(Void*), arr.to_unsafe.as(Void*), byte_len.to_u64)
        end
        new(buf, len)
      rescue ex
        buf.release
        raise ex
      end
    end

    # Builds a `SelectionVector` containing every row where `mask[i] == true`
    # (null mask entries are treated as false, matching SQL WHERE semantics).
    # Uses 64-bit word-wise AND + hardware CTZ (`trailing_zeros_count`) for both
    # nullable and non-nullable masks, aligned and sliced.
    def self.from_boolean_array(
      mask : BooleanArray,
      pool : MemoryPool = MemoryPool.default,
    ) : SelectionVector
      len = mask.length
      buf = AlignedBuffer.allocate(len.to_i64 * sizeof(UInt32).to_i64, pool: pool, zero: false)
      out_ptr = buf.as_ptr(UInt32)
      count = 0

      if len > 0
        words = ValidityBitmap.words_for_bits(len)
        full_words = len >> 6
        rem = len & 63
        val_bm = mask.values
        val_buf = val_bm.buffer
        val_ptr = val_buf.data_ptr
        val_len = val_buf.byte_length
        val_off = val_bm.bit_offset.to_i64

        if validity = mask.validity
          valid_buf = validity.buffer
          valid_ptr = valid_buf.data_ptr
          valid_len = valid_buf.byte_length
          valid_off = validity.bit_offset.to_i64

          if val_off == 0_i64 && valid_off == 0_i64 &&
             val_len >= full_words.to_i64 * 8_i64 && valid_len >= full_words.to_i64 * 8_i64 &&
             (val_ptr.address & 7_u64) == 0_u64 && (valid_ptr.address & 7_u64) == 0_u64
            val_words = val_buf.as_ptr(UInt64)
            valid_words = valid_buf.as_ptr(UInt64)
            full_words.times do |w|
              word = val_words[w] & valid_words[w]
              base = w << 6
              while word != 0_u64
                tz = word.trailing_zeros_count
                out_ptr[count] = (base + tz).to_u32
                count += 1
                word &= word - 1_u64
              end
            end
            if rem > 0
              base = full_words << 6
              bit_pos = base.to_i64
              word = ValidityBitmap.read_word_at(val_ptr, val_len, bit_pos) &
                     ValidityBitmap.read_word_at(valid_ptr, valid_len, bit_pos) &
                     ((1_u64 << rem) - 1_u64)
              while word != 0_u64
                tz = word.trailing_zeros_count
                out_ptr[count] = (base + tz).to_u32
                count += 1
                word &= word - 1_u64
              end
            end
          else
            words.times do |w|
              base = w << 6
              bit_off = base.to_i64
              word = ValidityBitmap.read_word_at(val_ptr, val_len, val_off + bit_off) &
                     ValidityBitmap.read_word_at(valid_ptr, valid_len, valid_off + bit_off)
              if len - base < 64
                word &= (1_u64 << (len - base)) - 1_u64
              end
              while word != 0_u64
                tz = word.trailing_zeros_count
                out_ptr[count] = (base + tz).to_u32
                count += 1
                word &= word - 1_u64
              end
            end
          end
        else
          if val_off == 0_i64 && val_len >= full_words.to_i64 * 8_i64 && (val_ptr.address & 7_u64) == 0_u64
            val_words = val_buf.as_ptr(UInt64)
            full_words.times do |w|
              word = val_words[w]
              base = w << 6
              while word != 0_u64
                tz = word.trailing_zeros_count
                out_ptr[count] = (base + tz).to_u32
                count += 1
                word &= word - 1_u64
              end
            end
            if rem > 0
              base = full_words << 6
              word = ValidityBitmap.read_word_at(val_ptr, val_len, base.to_i64) &
                     ((1_u64 << rem) - 1_u64)
              while word != 0_u64
                tz = word.trailing_zeros_count
                out_ptr[count] = (base + tz).to_u32
                count += 1
                word &= word - 1_u64
              end
            end
          else
            words.times do |w|
              base = w << 6
              word = ValidityBitmap.read_word_at(val_ptr, val_len, val_off + base.to_i64)
              if len - base < 64
                word &= (1_u64 << (len - base)) - 1_u64
              end
              while word != 0_u64
                tz = word.trailing_zeros_count
                out_ptr[count] = (base + tz).to_u32
                count += 1
                word &= word - 1_u64
              end
            end
          end
        end
      end

      SelectionVector.new(buf, count)
    ensure
      Arrow.keep_alive(mask)
    end

    # Wraps an off-GC `indices` buffer containing `length` `UInt32` row indices.
    def initialize(@indices : AlignedBuffer, @length : Int32)
      raise ArgumentError.new("Negative SelectionVector length: #{@length}") if @length < 0
      needed_bytes = @length.to_i64 * sizeof(UInt32).to_i64
      if @indices.byte_length < needed_bytes
        raise ArgumentError.new(
          "SelectionVector indices buffer too small: #{@indices.byte_length} bytes, need #{needed_bytes}"
        )
      end
    end

    # Raw pointer to the contiguous `UInt32` index buffer.
    # Does not keep the vector alive, see `Arrow.keep_alive`.
    @[AlwaysInline]
    def indices_ptr : Pointer(UInt32)
      @indices.as_ptr(UInt32)
    end

    # Zero-copy `Slice(UInt32)` view over the active row indices.
    # Does not keep the vector alive, see `Arrow.keep_alive`.
    @[AlwaysInline]
    def to_slice : Slice(UInt32)
      @indices.as_slice(UInt32, @length)
    end

    # Unchecked element fetch used by `Indexable`.
    @[AlwaysInline]
    def unsafe_fetch(index : Int) : UInt32
      @indices.as_ptr(UInt32)[index.to_i32!]
    end

    # Returns `true` if no rows are selected.
    def empty? : Bool
      @length == 0
    end

    # Returns the fraction of `physical_rows` selected (`0.0..1.0`).
    def selectivity(physical_rows : Int32) : Float64
      return 1.0 if physical_rows == 0
      @length.to_f64 / physical_rows.to_f64
    end

    # Returns an index that is not below `row_count`, or `nil` if all of them are.
    def first_outside(row_count : Int32) : UInt32?
      ptr = indices_ptr
      highest = 0_u32
      i = 0
      while i < @length
        index = ptr[i]
        highest = index if index > highest
        i &+= 1
      end
      @length > 0 && highest >= row_count ? highest : nil
    ensure
      Arrow.keep_alive(self)
    end

    # Composes a downstream selection `inner` (indexing into `self`) onto `self`.
    def compose(inner : SelectionVector, pool : MemoryPool = MemoryPool.default) : SelectionVector
      len = inner.length
      buf = AlignedBuffer.allocate(len.to_i64 * sizeof(UInt32).to_i64, pool: pool, zero: false)
      out_ptr = buf.as_ptr(UInt32)
      self_ptr = indices_ptr
      in_ptr = inner.indices_ptr
      self_len = @length.to_u32

      len.times do |i|
        idx = in_ptr[i]
        if idx >= self_len
          buf.release
          raise IndexOutOfBoundsError.new(
            "SelectionVector#compose index #{idx} out of bounds for length #{@length}"
          )
        end
        out_ptr[i] = self_ptr[idx]
      end

      SelectionVector.new(buf, len)
    ensure
      Arrow.keep_alive(inner, self)
    end

    # Returns a zero-copy sub-selection covering `[offset, offset + len)`.
    def slice(offset : Int32, len : Int32) : SelectionVector
      if offset < 0 || len < 0 || offset.to_i64 + len.to_i64 > @length.to_i64
        raise IndexOutOfBoundsError.new(
          "SelectionVector slice [#{offset}, #{offset.to_i64 + len.to_i64}) out of bounds for length #{@length}"
        )
      end
      elem_size = sizeof(UInt32).to_i64
      SelectionVector.new(@indices.slice(offset.to_i64 * elem_size, len.to_i64 * elem_size), len)
    end

    # Materializes all selected `UInt32` row indices into a Crystal `Array(UInt32)`.
    def to_a : Array(UInt32)
      ptr = indices_ptr
      Array(UInt32).new(@length) { |i| ptr[i] }
    ensure
      Arrow.keep_alive(self)
    end

    # Retains a new handle sharing the underlying `#indices` buffer.
    def retain : SelectionVector
      SelectionVector.new(@indices.retain, @length)
    end

    # Releases this handle's reference to the underlying `#indices` buffer.
    def release : Nil
      @indices.release
    end
  end
end
