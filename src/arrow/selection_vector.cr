require "./boolean_array"

module Arrow
  # Contiguous off-GC vector of active `UInt32` row indices for late
  # materialization (zero-copy filtering and row permutation).
  #
  # When attached to a `RecordBatch`, `FilterExec` produces a new batch sharing
  # the exact same column buffers while only allocating this tiny index vector.
  class SelectionVector
    getter indices : AlignedBuffer
    getter length : Int32

    def self.from_indices(
      items : Enumerable(UInt32),
      pool : MemoryPool = MemoryPool.default,
    ) : SelectionVector
      arr = items.is_a?(Array(UInt32)) ? items : items.to_a
      len = arr.size
      buf = AlignedBuffer.allocate(len * sizeof(UInt32), pool: pool, zero: false)
      if len > 0
        AlignedLibC.memcpy(buf.data_ptr.as(Void*), arr.to_unsafe.as(Void*), (len * sizeof(UInt32)).to_u64)
      end
      new(buf, len)
    end

    # Builds a `SelectionVector` containing every row where `mask[i] == true`
    # (null mask entries are treated as false, matching SQL WHERE semantics).
    def self.from_boolean_array(
      mask : BooleanArray,
      pool : MemoryPool = MemoryPool.default,
    ) : SelectionVector
      len = mask.length
      buf = AlignedBuffer.allocate(len * sizeof(UInt32), pool: pool, zero: false)
      out_ptr = buf.as_ptr(UInt32)
      count = 0

      if validity = mask.validity
        len.times do |i|
          if validity.valid?(i) && mask.values.valid?(i)
            out_ptr[count] = i.to_u32
            count += 1
          end
        end
      elsif mask.values.bit_offset == 0
        # Word-wise scan using trailing_zeros_count (CTZ): skips 64 false bits in 1 cycle!
        words = ValidityBitmap.words_for_bits(len)
        word_ptr = mask.values.buffer.as_ptr(UInt64)
        words.times do |w|
          word = word_ptr[w]
          base = w << 6
          # Mask trailing bits in final partial word
          if base + 64 > len
            rem = len - base
            word &= (1_u64 << rem) - 1_u64
          end
          while word != 0_u64
            tz = word.trailing_zeros_count
            out_ptr[count] = (base + tz).to_u32
            count += 1
            word &= word - 1_u64 # clear lowest set bit
          end
        end
      else
        len.times do |i|
          if mask.values.valid?(i)
            out_ptr[count] = i.to_u32
            count += 1
          end
        end
      end

      SelectionVector.new(buf, count)
    end

    def initialize(@indices : AlignedBuffer, @length : Int32)
    end

    @[AlwaysInline]
    def indices_ptr : Pointer(UInt32)
      @indices.as_ptr(UInt32)
    end

    @[AlwaysInline]
    def [](index : Int32) : UInt32
      indices_ptr[index]
    end

    def empty? : Bool
      @length == 0
    end

    def selectivity(physical_rows : Int32) : Float64
      return 1.0 if physical_rows == 0
      @length.to_f64 / physical_rows.to_f64
    end

    # Composes a downstream selection `inner` (indexing into `self`) onto `self`.
    def compose(inner : SelectionVector, pool : MemoryPool = MemoryPool.default) : SelectionVector
      len = inner.length
      buf = AlignedBuffer.allocate(len * sizeof(UInt32), pool: pool, zero: false)
      out_ptr = buf.as_ptr(UInt32)
      self_ptr = indices_ptr
      in_ptr = inner.indices_ptr

      len.times do |i|
        out_ptr[i] = self_ptr[in_ptr[i]]
      end

      SelectionVector.new(buf, len)
    end

    def slice(offset : Int32, len : Int32) : SelectionVector
      if offset < 0 || len < 0 || offset + len > @length
        raise IndexOutOfBoundsError.new("SelectionVector slice [#{offset}, #{offset + len}) out of bounds for length #{@length}")
      end
      SelectionVector.new(@indices.slice(offset * sizeof(UInt32), len * sizeof(UInt32)), len)
    end

    def to_a : Array(UInt32)
      ptr = indices_ptr
      Array(UInt32).new(@length) { |i| ptr[i] }
    end

    def retain : SelectionVector
      SelectionVector.new(@indices.retain, @length)
    end

    def release : Nil
      @indices.release
    end
  end
end
