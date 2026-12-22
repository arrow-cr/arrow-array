require "./array"

module Arrow
  # Arrow `Utf8View` / German-style 16-byte string view slot.
  #
  # Layout (exact 16 bytes):
  # - `length` (Int32, 4 bytes)
  # - `prefix` (4 bytes: first 4 bytes of string, zero-padded if length < 4)
  # - `payload` (8 bytes):
  #   - If `length <= 12`: bytes 4..11 of the string stored inline!
  #   - If `length > 12`: `{buffer_index : Int32, offset : Int32}` pointing into
  #     `Utf8ViewArray#data_buffers`.
  #
  # Benefits:
  # - Strings <= 12 bytes have zero pointer chasing (100% cache-local).
  # - Equality & ordering reject non-matching strings in a single 64-bit compare
  #   on `(length, prefix)`.
  # - Zero-copy slicing & filtering only copy/retain 16-byte views.
  struct StringView
    INLINE_MAX_LEN = 12

    property length : Int32
    property prefix : UInt32
    property word_a : Int32 # inline bytes 4..7 OR buffer_index
    property word_b : Int32 # inline bytes 8..11 OR byte offset

    def initialize(
      @length : Int32 = 0,
      @prefix : UInt32 = 0_u32,
      @word_a : Int32 = 0,
      @word_b : Int32 = 0,
    )
    end

    @[AlwaysInline]
    def inline? : Bool
      @length <= INLINE_MAX_LEN
    end

    @[AlwaysInline]
    def buffer_index : Int32
      @word_a
    end

    @[AlwaysInline]
    def buffer_offset : Int32
      @word_b
    end

    # Builds an inline StringView for a byte slice of length <= 12.
    @[AlwaysInline]
    def self.make_inline(ptr : Pointer(UInt8), len : Int32) : StringView
      view = StringView.new(len, 0_u32, 0, 0)
      if len > 0
        dst = pointerof(view).as(Pointer(UInt8)) + 4
        Intrinsics.memcpy(dst.as(Void*), ptr.as(Void*), len.to_u64, false)
      end
      view
    end

    # Builds an out-of-line StringView for a byte slice of length > 12.
    @[AlwaysInline]
    def self.make_outline(ptr : Pointer(UInt8), len : Int32, buffer_index : Int32, offset : Int32) : StringView
      prefix = 0_u32
      Intrinsics.memcpy(pointerof(prefix).as(Void*), ptr.as(Void*), 4_u64, false)
      StringView.new(len, prefix, buffer_index, offset)
    end
  end

  # Columnar UTF-8 string array using Arrow `Utf8View` 16-byte inline/prefix views.
  class Utf8ViewArray < ColumnArray
    getter views : AlignedBuffer
    getter data_buffers : Array(AlignedBuffer)
    getter validity : ValidityBitmap?
    getter length : Int32

    def data_type : DataType
      DataType.utf8_view
    end

    def self.from_values(
      items : Enumerable(String),
      pool : MemoryPool = MemoryPool.default,
    ) : Utf8ViewArray
      arr = items.is_a?(Array(String)) ? items : items.to_a
      builder = Utf8ViewArrayBuilder.new(arr.size, pool: pool)
      begin
        arr.each { |s| builder.append(s) }
        builder.finish
      rescue ex
        builder.release
        raise ex
      end
    end

    def self.from_nullable(
      items : Enumerable(String?),
      pool : MemoryPool = MemoryPool.default,
    ) : Utf8ViewArray
      arr = items.is_a?(Array(String?)) ? items : items.to_a
      builder = Utf8ViewArrayBuilder.new(arr.size, pool: pool)
      begin
        arr.each { |s| builder.append_nullable(s) }
        builder.finish
      rescue ex
        builder.release
        raise ex
      end
    end

    def initialize(
      @views : AlignedBuffer,
      @data_buffers : Array(AlignedBuffer),
      @length : Int32,
      @validity : ValidityBitmap? = nil,
    )
    end

    @[AlwaysInline]
    def views_ptr : Pointer(StringView)
      @views.as_ptr(StringView)
    end

    # Zero-copy `Bytes` view into the underlying inline or out-of-line bytes.
    # Caller must ensure `index` is valid and `self` stays live.
    @[AlwaysInline]
    def raw_bytes(index : Int32) : Bytes
      v_ptr = views_ptr + index
      len = v_ptr.value.length
      if len <= StringView::INLINE_MAX_LEN
        Bytes.new(v_ptr.as(Pointer(UInt8)) + 4, len)
      else
        buf = @data_buffers.to_unsafe[v_ptr.value.buffer_index]
        Bytes.new(buf.data_ptr + v_ptr.value.buffer_offset, len)
      end
    end

    # Fast zero-allocation equality check between index `i` and a target byte slice.
    @[AlwaysInline]
    def equals_bytes?(index : Int32, target : Bytes) : Bool
      v_ptr = views_ptr + index
      len = v_ptr.value.length
      return false unless len == target.size
      return true if len == 0

      if len <= StringView::INLINE_MAX_LEN
        src = v_ptr.as(Pointer(UInt8)) + 4
        AlignedLibC.memcmp(src.as(Void*), target.to_unsafe.as(Void*), len.to_u64) == 0
      else
        # Fast 4-byte prefix check before touching the out-of-line buffer
        target_prefix = 0_u32
        AlignedLibC.memcpy(pointerof(target_prefix).as(Void*), target.to_unsafe.as(Void*), 4_u64)
        return false unless v_ptr.value.prefix == target_prefix

        buf = @data_buffers[v_ptr.value.buffer_index]
        src = buf.data_ptr + v_ptr.value.buffer_offset
        AlignedLibC.memcmp(src.as(Void*), target.to_unsafe.as(Void*), len.to_u64) == 0
      end
    end

    # Materializes a Crystal `String` at `index` (or `nil` if null).
    def [](index : Int32) : String?
      if index < 0 || index >= @length
        raise IndexOutOfBoundsError.new("Index #{index} out of bounds for length #{@length}")
      end
      return nil if null?(index)
      String.new(raw_bytes(index))
    end

    def to_a : Array(String?)
      Array(String?).new(@length) { |i| self[i] }
    end

    def slice(offset : Int32, len : Int32) : Utf8ViewArray
      if offset < 0 || len < 0 || offset + len > @length
        raise IndexOutOfBoundsError.new("Slice [#{offset}, #{offset + len}) out of bounds for length #{@length}")
      end
      sliced_views = @views.slice(offset * sizeof(StringView), len * sizeof(StringView))
      retained_data = @data_buffers.map(&.retain)
      Utf8ViewArray.new(sliced_views, retained_data, len, @validity.try(&.slice(offset, len)))
    end

    def retain : Utf8ViewArray
      Utf8ViewArray.new(
        @views.retain,
        @data_buffers.map(&.retain),
        @length,
        @validity.try(&.retain)
      )
    end

    def release : Nil
      @views.release
      @data_buffers.each(&.release)
      @validity.try(&.release)
    end
  end

  # Streaming builder for `Utf8ViewArray`.
  # Packs out-of-line string payloads (> 12 bytes) into 64 KiB off-GC data blocks.
  class Utf8ViewArrayBuilder
    DEFAULT_BLOCK_SIZE = 64 * 1024

    getter length : Int32 = 0
    getter pool : MemoryPool

    @views : BufferBuilder
    @validity : ValidityBitmapBuilder
    @completed_blocks : Array(AlignedBuffer)
    @current_block : BufferBuilder?
    @block_size : Int32

    def initialize(
      initial_capacity : Int32 = 64,
      @pool : MemoryPool = MemoryPool.default,
      @block_size : Int32 = DEFAULT_BLOCK_SIZE,
    )
      @views = BufferBuilder.new(initial_capacity * sizeof(StringView), pool: @pool)
      @validity = ValidityBitmapBuilder.new(initial_capacity, pool: @pool)
      @completed_blocks = [] of AlignedBuffer
      @current_block = nil
    end

    @[AlwaysInline]
    def append(value : String) : Nil
      append_bytes(value.to_slice)
    end

    def append_bytes(bytes : Bytes) : Nil
      len = bytes.size
      if len <= StringView::INLINE_MAX_LEN
        view = StringView.make_inline(bytes.to_unsafe, len)
        @views.append_value(view)
      else
        block = ensure_block(len)
        offset = block.byte_length.to_i32
        buf_idx = @completed_blocks.size
        block.append(bytes)
        view = StringView.make_outline(bytes.to_unsafe, len, buf_idx, offset)
        @views.append_value(view)
      end
      @validity.append(true)
      @length += 1
    end

    # Appends a string of exact byte length `len` by yielding a writable destination
    # pointer directly into the inline view or off-GC data block (zero intermediate copies).
    @[AlwaysInline]
    def append_with_bytes(len : Int32, &block : Pointer(UInt8) ->) : Nil
      if len <= StringView::INLINE_MAX_LEN
        view = StringView.new(len, 0_u32, 0, 0)
        yield (pointerof(view).as(Pointer(UInt8)) + 4) if len > 0
        @views.append_value(view)
      else
        block_buf = ensure_block(len)
        offset = block_buf.byte_length.to_i32
        buf_idx = @completed_blocks.size
        block_buf.ensure_capacity(len)
        dst = block_buf.data_ptr + offset
        yield dst
        block_buf.advance(len)
        view = StringView.make_outline(dst, len, buf_idx, offset)
        @views.append_value(view)
      end
      @validity.append(true)
      @length += 1
    end

    @[AlwaysInline]
    def append_null : Nil
      @views.append_value(StringView.new)
      @validity.append(false)
      @length += 1
    end

    @[AlwaysInline]
    def append_nullable(value : String?) : Nil
      if value.nil?
        append_null
      else
        append(value)
      end
    end

    def finish : Utf8ViewArray
      if cur = @current_block
        blen = cur.byte_length.to_i32
        buf = cur.finish
        @current_block = nil
        if blen == 0
          buf.release
        elsif buf.allocation.capacity - blen >= 4096
          tight = begin
            AlignedBuffer.allocate(blen, pool: @pool, zero: false)
          rescue ex
            buf.release
            raise ex
          end
          tight.data_ptr.copy_from(buf.data_ptr, blen)
          buf.release
          @completed_blocks << tight
        else
          @completed_blocks << buf
        end
      end
      len = @length
      blocks = @completed_blocks
      @completed_blocks = [] of AlignedBuffer
      @length = 0
      Utf8ViewArray.new(@views.finish, blocks, len, @validity.finish)
    end

    def release : Nil
      @views.release
      @validity.release
      @current_block.try(&.release)
      @current_block = nil
      @completed_blocks.each(&.release)
      @completed_blocks.clear
      @length = 0
    end

    private def ensure_block(needed : Int32) : BufferBuilder
      if cur = @current_block
        if cur.byte_length + needed <= @block_size || cur.byte_length == 0
          return cur
        end
        @completed_blocks << cur.finish
        @current_block = nil
      end
      cap = Math.max(@block_size, needed)
      new_block = BufferBuilder.new(cap, pool: @pool)
      @current_block = new_block
      new_block
    end
  end
end
