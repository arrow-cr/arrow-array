require "./array"

module Arrow
  # :nodoc:
  # Collects freshly acquired buffer, bitmap, and array handles while an array is being put
  # together and releases them all if that raises.
  class Handles
    @held = [] of AlignedBuffer | ValidityBitmap | ColumnArray

    # Yields a fresh `Handles` guard, releasing every handle registered via `#add` if the block raises.
    def self.collect(& : Handles -> T) : T forall T
      handles = new
      begin
        yield handles
      rescue ex
        handles.release
        raise ex
      end
    end

    # Registers `handle` (if non-nil) for rollback release on error and returns it.
    def add(handle : T) : T forall T
      @held << handle unless handle.nil?
      handle
    end

    # Releases all registered handles and clears the internal list.
    def release : Nil
      @held.each(&.release)
      @held.clear
    end
  end

  # :nodoc:
  # Checks and conversions shared by the arrays with offset buffers.
  module Offsets
    extend self

    # Raises unless `buffer` holds `count` elements of `T`.
    def check_size(buffer : AlignedBuffer, type : T.class, count : Int64, what : String) : Nil forall T
      needed = count * sizeof(T)
      return if buffer.byte_length >= needed
      raise ArgumentError.new("#{what} buffer too small: #{buffer.byte_length} bytes, need #{needed}")
    end

    # O(1) sanity check of list offsets: the first and last one must enclose a range of the child.
    def check_ends(offsets : Pointer(Int32), length : Int32, child_length : Int32, what : String) : Nil
      first = offsets[0]
      last = offsets[length]
      return if 0 <= first <= last <= child_length
      raise ValidationError.new("#{what} offsets #{first}..#{last} do not fit #{child_length} child elements")
    end

    # Returns the child range of a row, making sure that it is one.
    @[AlwaysInline]
    def range(offsets : Pointer(Int32), row : Int32, child_length : Int32) : {Int32, Int32}
      from = offsets[row]
      to = offsets[row.to_i64 + 1]
      return {from, to} if 0 <= from <= to <= child_length
      raise ValidationError.new("List offsets #{from}..#{to} at row #{row} do not fit #{child_length} child elements")
    end

    # Full check: offsets must never decrease.
    def check_order(offsets : Pointer(Int32), length : Int32, what : String) : Nil
      i = 0
      while i < length
        if offsets[i + 1] < offsets[i]
          raise ValidationError.new("#{what} offsets decrease at row #{i}: #{offsets[i]} then #{offsets[i + 1]}")
        end
        i &+= 1
      end
    end

    # Copies `count` `Int64` values starting at element `start` of `buffer` into an `Int32`
    # buffer, raising `ValidationError` for one outside `0..limit`.
    def narrow(buffer : AlignedBuffer, start : Int64, count : Int64, limit : Int32, pool : MemoryPool, what : String) : AlignedBuffer
      check_size(buffer, Int64, start + count, what)
      result = AlignedBuffer.allocate(count * sizeof(Int32), pool: pool)
      source = buffer.as_ptr(Int64) + start
      target = result.as_ptr(Int32)
      count.times do |i|
        # Imported buffers are not necessarily aligned for Int64.
        value = 0_i64
        Intrinsics.memcpy(pointerof(value).as(Void*), (source + i).as(Void*), 8_u64, false)
        unless 0 <= value <= limit
          result.release
          raise ValidationError.new("#{what} #{value} at row #{i} is outside 0..#{limit}")
        end
        target[i] = value.to_i32!
      end
      result
    ensure
      Arrow.keep_alive(buffer)
    end
  end
end
