require "./utf8_view_array"

module Arrow
  # :nodoc:
  #
  # Checks string and binary views received from elsewhere. Views are compared and hashed as
  # whole words, so beyond lying inside their data buffer they need the right prefix, and
  # zeros behind short values.
  #
  # Works without branches on the lengths, which are unpredictable in most columns.
  struct ViewCheck
    # Rows checked at a time.
    private CHUNK = 512

    @single_size : Int64

    # `data` and `sizes` describe the `count` buffers that long values may be in.
    def initialize(@data : Pointer(Pointer(UInt8)), @sizes : Pointer(Int64), @count : Int32)
      @single_size = @count == 1 ? @sizes[0] : 0_i64
    end

    # Copies `length` views, which may be the same memory, making those of null rows empty:
    # they may hold anything.
    def self.copy_valid(source : Pointer(StringView), target : Pointer(StringView), length : Int32, validity : ValidityBitmap) : Nil
      bits = validity.buffer.data_ptr
      from = source.as(Pointer(UInt64))
      to = target.as(Pointer(UInt64))
      first = validity.bit_offset.to_i64
      i = 0_i64
      while i < length
        bit = first &+ i
        mask = 0_u64 &- ((bits[bit >> 3] >> (bit & 7)) & 1_u8).to_u64!
        to[i &* 2] = from[i &* 2] & mask
        to[i &* 2 &+ 1] = from[i &* 2 &+ 1] & mask
        i &+= 1
      end
    ensure
      Arrow.keep_alive(validity)
    end

    # Returns the first row whose view is not valid.
    def first_invalid(views : Pointer(StringView), length : Int32) : Int32?
      start = 0_i64
      while start < length
        count = Math.min(CHUNK.to_i64, length.to_i64 - start)
        unless valid?(views + start, count)
          row = (0...count).find { |i| problem(views + start + i) } || 0
          return (start + row).to_i32
        end
        start += count
      end
    end

    # Describes what is wrong with one view.
    def problem(view : Pointer(StringView)) : String?
      length, index, offset = view.value.length, view.value.buffer_index, view.value.buffer_offset
      return "has negative length #{length}" if length < 0
      bytes = view.as(Pointer(UInt8)) + 4
      if length <= StringView::INLINE_MAX_LEN
        return (length...StringView::INLINE_MAX_LEN).any? { |i| bytes[i] != 0 } ? "has non-zero padding after a short value" : nil
      end
      return "refers to buffer #{index} out of bounds for #{@count} data buffers" unless 0 <= index < @count
      if offset < 0 || offset.to_i64 + length > @sizes[index]
        return "refers to bytes [#{offset}, #{offset.to_i64 + length}) out of bounds for buffer #{index} of size #{@sizes[index]}"
      end
      bytes.memcmp(@data[index] + offset, 4) == 0 ? nil : "has a prefix that differs from the data"
    end

    # Returns `true` if all `count` views starting at `views` have valid padding, bounds, and prefixes.
    private def valid?(views : Pointer(StringView), count : Int64) : Bool
      words = views.as(Pointer(UInt32))
      shortest, longest = lengths(words, count)
      return zero_padding?(words, count) if longest <= StringView::INLINE_MAX_LEN
      if shortest > StringView::INLINE_MAX_LEN
        count.times { |i| return false unless valid_long?(words + (i &* 4)) }
        return true
      end
      zero_padding?(words, count) && valid_among_short?(words, count)
    end

    # Returns the shortest and longest length. Negative ones count as huge.
    private def lengths(words : Pointer(UInt32), count : Int64) : {UInt32, UInt32}
      shortest = UInt32::MAX
      longest = 0_u32
      i = 0_i64
      while i < count
        length = words[i &* 4]
        shortest = length < shortest ? length : shortest
        longest = length > longest ? length : longest
        i &+= 1
      end
      {shortest, longest}
    end

    # Whether nothing but zeros follows each short value. A loop that vectorizes.
    private def zero_padding?(words : Pointer(UInt32), count : Int64) : Bool
      padding = 0_u32
      i = 0_i64
      while i < count
        # Bytes that the value uses in each word: all of them if it is long.
        length = words[i &* 4]
        in_first = length < 4 ? length : 4_u32
        in_second = (length < 8 ? length : 8_u32) &- in_first
        in_third = (length < 12 ? length : 12_u32) &- in_first &- in_second
        padding |= behind(words[i &* 4 &+ 1], in_first) | behind(words[i &* 4 &+ 2], in_second) | behind(words[i &* 4 &+ 3], in_third)
        i &+= 1
      end
      padding == 0
    end

    # Returns the bits of `word` behind its first `bytes` bytes, 0 to 4. Shifting by 32 is
    # undefined, so does it in two halves.
    @[AlwaysInline]
    private def behind(word : UInt32, bytes : UInt32) : UInt32
      half = bytes &* 4
      word.unsafe_shr(half).unsafe_shr(half)
    end

    # Checks the view of a long value.
    @[AlwaysInline]
    private def valid_long?(words : Pointer(UInt32)) : Bool
      length = words[0]
      index = words[2]
      offset = words[3]
      # A negative length, index, or offset is a huge unsigned number.
      return false if index >= @count || (length | offset) > Int32::MAX || offset.to_i64! &+ length > @sizes[index]
      words[1] == load(@data[index] + offset)
    end

    # Checks the long values among short ones. Collects their rows first, without a branch
    # that would often be mispredicted.
    private def valid_among_short?(words : Pointer(UInt32), count : Int64) : Bool
      rows = uninitialized UInt16[CHUNK]
      found = 0
      i = 0_i64
      while i < count
        rows.to_unsafe[found] = i.to_u16!
        found &+= (words[i &* 4] > StringView::INLINE_MAX_LEN).to_unsafe
        i &+= 1
      end
      found.times { |k| return false unless valid_long?(words + (rows.to_unsafe[k].to_i64! &* 4)) }
      true
    end

    # Performs an unaligned 4-byte load of a `UInt32` prefix from `source`.
    @[AlwaysInline]
    private def load(source : Pointer(UInt8)) : UInt32
      value = uninitialized UInt32
      Intrinsics.memcpy(pointerof(value).as(Void*), source.as(Void*), 4_u64, false)
      value
    end
  end
end
