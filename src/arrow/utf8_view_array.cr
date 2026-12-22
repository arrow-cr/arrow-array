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
  #
  # WARNING: Default struct `==` compares raw slot fields (`length`, `prefix`,
  # `buffer_index`, `buffer_offset`), NOT string contents across arrays or
  # buffers. Use `Utf8ViewArray#equals_bytes?` or comparison kernels to compare
  # string values.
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

    # Builds an inline StringView for a byte slice of length in `0..12`.
    @[AlwaysInline]
    def self.make_inline(ptr : Pointer(UInt8), len : Int32) : StringView
      if len < 0 || len > INLINE_MAX_LEN
        raise ArgumentError.new("Inline StringView length must be in 0..#{INLINE_MAX_LEN}, got #{len}")
      end
      view = StringView.new(len, 0_u32, 0, 0)
      if len > 0
        dst = pointerof(view).as(Pointer(UInt8)) + 4
        Intrinsics.memcpy(dst.as(Void*), ptr.as(Void*), len.to_u64, false)
      end
      view
    end

    # Builds an out-of-line StringView for a byte slice of length >= 4.
    @[AlwaysInline]
    def self.make_outline(ptr : Pointer(UInt8), len : Int32, buffer_index : Int32, offset : Int32) : StringView
      if len < 4
        raise ArgumentError.new("Outline StringView length must be >= 4, got #{len}")
      end
      prefix = 0_u32
      Intrinsics.memcpy(pointerof(prefix).as(Void*), ptr.as(Void*), 4_u64, false)
      StringView.new(len, prefix, buffer_index, offset)
    end
  end

  # Layout invariant verified at load time (constant-folded by LLVM).
  raise "StringView must be 16 bytes, got #{sizeof(StringView)}" unless sizeof(StringView) == 16
  raise "StringView @prefix offset must be 4, got #{offsetof(StringView, @prefix)}" unless offsetof(StringView, @prefix) == 4

  # Columnar UTF-8 string array using Arrow `Utf8View` 16-byte inline/prefix views.
  #
  # Note: `Indexable` operations (`each`, `[]`, `unsafe_fetch`) allocate a
  # Crystal `String` per non-null element. Use `#raw_bytes` or `#equals_bytes?`
  # in hot paths to avoid per-row heap allocations.
  class Utf8ViewArray < ColumnArray
    include ArrayElements(String?)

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
      raise ArgumentError.new("Negative Utf8ViewArray length: #{@length}") if @length < 0
      needed_bytes = @length.to_i64 * sizeof(StringView).to_i64
      if @views.byte_length < needed_bytes
        raise ArgumentError.new(
          "Utf8ViewArray views buffer too small: #{@views.byte_length} bytes, need #{needed_bytes}"
        )
      end
      if (v = @validity) && v.length != @length
        raise ArgumentError.new("Utf8ViewArray validity length #{v.length} != length #{@length}")
      end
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
        buf_idx = v_ptr.value.buffer_index
        if buf_idx < 0 || buf_idx >= @data_buffers.size
          raise IndexOutOfBoundsError.new(
            "StringView buffer_index #{buf_idx} out of bounds for #{@data_buffers.size} data buffers"
          )
        end
        buf = @data_buffers.to_unsafe[buf_idx]
        Bytes.new(buf.data_ptr + v_ptr.value.buffer_offset, len)
      end
    end

    # Fast zero-allocation equality check between index `i` and a target byte slice.
    # Caller guarantees `index` is valid (non-null). Use `#equals_bytes?` when nullness
    # has not been pre-checked.
    @[AlwaysInline]
    def raw_equals_bytes?(index : Int32, target : Bytes) : Bool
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
        Intrinsics.memcpy(pointerof(target_prefix).as(Void*), target.to_unsafe.as(Void*), 4_u64, false)
        return false unless v_ptr.value.prefix == target_prefix

        buf_idx = v_ptr.value.buffer_index
        if buf_idx < 0 || buf_idx >= @data_buffers.size
          raise IndexOutOfBoundsError.new(
            "StringView buffer_index #{buf_idx} out of bounds for #{@data_buffers.size} data buffers"
          )
        end
        buf = @data_buffers.to_unsafe[buf_idx]
        src = buf.data_ptr + v_ptr.value.buffer_offset + 4
        AlignedLibC.memcmp(src.as(Void*), (target.to_unsafe + 4).as(Void*), (len - 4).to_u64) == 0
      end
    end

    # Null-safe zero-allocation equality check between index `i` and a target byte slice.
    # Returns `false` if row `index` is null.
    @[AlwaysInline]
    def equals_bytes?(index : Int32, target : Bytes) : Bool
      return false if null?(index)
      raw_equals_bytes?(index, target)
    end

    # Materializes a Crystal `String` at `index` (or `nil` if null).
    # Note: allocates a `String`; prefer `#raw_bytes` in hot paths.
    @[AlwaysInline]
    def unsafe_fetch(index : Int) : String?
      i = index.to_i32!
      null?(i) ? nil : String.new(raw_bytes(i))
    end

    def to_a : Array(String?)
      base_ptr = views_ptr
      bufs_ptr = @data_buffers.to_unsafe
      bufs_size = @data_buffers.size
      if v = @validity
        Array(String?).new(@length) do |i|
          if v.valid?(i)
            vp = base_ptr + i
            len = vp.value.length
            if len <= StringView::INLINE_MAX_LEN
              String.new(Bytes.new(vp.as(Pointer(UInt8)) + 4, len))
            else
              buf_idx = vp.value.buffer_index
              if buf_idx < 0 || buf_idx >= bufs_size
                raise IndexOutOfBoundsError.new("StringView buffer_index #{buf_idx} out of bounds for #{bufs_size} data buffers")
              end
              String.new(Bytes.new(bufs_ptr[buf_idx].data_ptr + vp.value.buffer_offset, len))
            end
          else
            nil
          end
        end
      else
        Array(String?).new(@length) do |i|
          vp = base_ptr + i
          len = vp.value.length
          if len <= StringView::INLINE_MAX_LEN
            String.new(Bytes.new(vp.as(Pointer(UInt8)) + 4, len))
          else
            buf_idx = vp.value.buffer_index
            if buf_idx < 0 || buf_idx >= bufs_size
              raise IndexOutOfBoundsError.new("StringView buffer_index #{buf_idx} out of bounds for #{bufs_size} data buffers")
            end
            String.new(Bytes.new(bufs_ptr[buf_idx].data_ptr + vp.value.buffer_offset, len))
          end
        end
      end
    end

    def slice(offset : Int32, len : Int32) : Utf8ViewArray
      if offset < 0 || len < 0 || offset.to_i64 + len.to_i64 > @length.to_i64
        raise IndexOutOfBoundsError.new("Slice [#{offset}, #{offset.to_i64 + len.to_i64}) out of bounds for length #{@length}")
      end
      elem_size = sizeof(StringView).to_i64
      sliced_views = @views.slice(offset.to_i64 * elem_size, len.to_i64 * elem_size)
      retained_data = Array(AlignedBuffer).new(@data_buffers.size)
      sliced_valid : ValidityBitmap? = nil
      begin
        @data_buffers.each { |b| retained_data << b.retain }
        sliced_valid = @validity.try(&.slice(offset, len))
        Utf8ViewArray.new(sliced_views, retained_data, len, sliced_valid)
      rescue ex
        sliced_valid.try(&.release)
        retained_data.each(&.release)
        sliced_views.release
        raise ex
      end
    end

    def retain : Utf8ViewArray
      ret_views = @views.retain
      retained_data = Array(AlignedBuffer).new(@data_buffers.size)
      ret_valid : ValidityBitmap? = nil
      begin
        @data_buffers.each { |b| retained_data << b.retain }
        ret_valid = @validity.try(&.retain)
        Utf8ViewArray.new(ret_views, retained_data, @length, ret_valid)
      rescue ex
        ret_valid.try(&.release)
        retained_data.each(&.release)
        ret_views.release
        raise ex
      end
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

    @views : TypedBufferBuilder(StringView)
    @validity : ValidityBitmapBuilder
    @completed_blocks : Array(AlignedBuffer)
    @current_block : BufferBuilder?
    @block_size : Int32

    def initialize(
      initial_capacity : Int32 = 64,
      @pool : MemoryPool = MemoryPool.default,
      @block_size : Int32 = DEFAULT_BLOCK_SIZE,
    )
      @views = TypedBufferBuilder(StringView).new(initial_capacity, pool: @pool)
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
        @views.append(view)
      else
        block = ensure_block(len)
        offset = block.byte_length.to_i32
        buf_idx = @completed_blocks.size
        block.append(bytes)
        view = StringView.make_outline(bytes.to_unsafe, len, buf_idx, offset)
        @views.append(view)
      end
      @validity.append(true)
      @length += 1
    end

    # Appends a string of exact byte length `len` by yielding a writable destination
    # pointer directly into the inline view or off-GC data block (zero intermediate copies).
    @[AlwaysInline]
    def append_with_bytes(len : Int32, &block : Pointer(UInt8) ->) : Nil
      raise ArgumentError.new("Negative string length: #{len}") if len < 0
      if len <= StringView::INLINE_MAX_LEN
        view = StringView.new(len, 0_u32, 0, 0)
        yield (pointerof(view).as(Pointer(UInt8)) + 4) if len > 0
        @views.append(view)
      else
        block_buf = ensure_block(len)
        offset = block_buf.byte_length.to_i32
        buf_idx = @completed_blocks.size
        block_buf.ensure_capacity(len)
        dst = block_buf.data_ptr + offset
        yield dst
        block_buf.advance(len)
        view = StringView.make_outline(dst, len, buf_idx, offset)
        @views.append(view)
      end
      @validity.append(true)
      @length += 1
    end

    @[AlwaysInline]
    def append_null : Nil
      @views.append(StringView.new)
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
      views_buf = @views.finish
      valid : ValidityBitmap? = nil
      begin
        valid = @validity.finish
        Utf8ViewArray.new(views_buf, blocks, len, valid)
      rescue ex
        valid.try(&.release)
        views_buf.release
        blocks.each(&.release)
        raise ex
      end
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
