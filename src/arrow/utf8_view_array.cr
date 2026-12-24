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

    # Builds an inline StringView for a byte slice of length in `0..12`
    # without calling external libc `memcpy`.
    @[AlwaysInline]
    def self.make_inline(ptr : Pointer(UInt8), len : Int32) : StringView
      if len < 0 || len > INLINE_MAX_LEN
        raise ArgumentError.new("Inline StringView length must be in 0..#{INLINE_MAX_LEN}, got #{len}")
      end
      make_inline_unchecked(ptr, len)
    end

    @[AlwaysInline]
    def self.make_inline_unchecked(ptr : Pointer(UInt8), len : Int32) : StringView
      view = StringView.new(len, 0_u32, 0, 0)
      dst = pointerof(view).as(Pointer(UInt8)) + 4
      if len >= 8
        Intrinsics.memcpy(dst.as(Void*), ptr.as(Void*), 8_u64, false)
        Intrinsics.memcpy((dst + len - 4).as(Void*), (ptr + len - 4).as(Void*), 4_u64, false)
      elsif len >= 4
        Intrinsics.memcpy(dst.as(Void*), ptr.as(Void*), 4_u64, false)
        Intrinsics.memcpy((dst + len - 4).as(Void*), (ptr + len - 4).as(Void*), 4_u64, false)
      elsif len > 0
        dst[0] = ptr[0]
        dst[1] = ptr[1] if len >= 2
        dst[2] = ptr[2] if len == 3
      end
      view
    end

    # Builds an out-of-line StringView for a byte slice of length >= 4.
    @[AlwaysInline]
    def self.make_outline(ptr : Pointer(UInt8), len : Int32, buffer_index : Int32, offset : Int32) : StringView
      if len < 4
        raise ArgumentError.new("Outline StringView length must be >= 4, got #{len}")
      end
      make_outline_unchecked(ptr, len, buffer_index, offset)
    end

    @[AlwaysInline]
    def self.make_outline_unchecked(ptr : Pointer(UInt8), len : Int32, buffer_index : Int32, offset : Int32) : StringView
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
  #
  # ```
  # pool = Arrow::MemoryPool.new
  # arr = Arrow::Utf8ViewArray.from_nullable(["short", "a longer string exceeding 12 bytes", nil], pool: pool)
  # arr[0]                                 # => "short"
  # arr.equals_bytes?(0, "short".to_slice) # => true
  # arr.release
  # ```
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

    @views_alloc : RawAllocation? = nil
    @views_ptr : Pointer(StringView) = Pointer(StringView).null
    @views_cap : Int32 = 0
    @validity : ValidityBitmapBuilder? = nil
    @completed_blocks : Array(AlignedBuffer)
    @block_alloc : RawAllocation? = nil
    @block_ptr : Pointer(UInt8) = Pointer(UInt8).null
    @block_len : Int32 = 0
    @block_cap : Int32 = 0
    @block_size : Int32

    def initialize(
      initial_capacity : Int32 = 64,
      @pool : MemoryPool = MemoryPool.default,
      @block_size : Int32 = DEFAULT_BLOCK_SIZE,
    )
      raise ArgumentError.new("Negative Utf8ViewArrayBuilder initial_capacity: #{initial_capacity}") if initial_capacity < 0
      if initial_capacity > 0
        elem_size = sizeof(StringView).to_i64
        alloc = @pool.allocate_allocation(initial_capacity.to_i64 * elem_size, zero: false)
        @views_alloc = alloc
        @views_ptr = alloc.pointer.as(Pointer(StringView))
        @views_cap = Math.min(alloc.capacity // elem_size, Int32::MAX.to_i64).to_i32
      end
      @completed_blocks = [] of AlignedBuffer
    end

    @[AlwaysInline]
    def append(value : String) : Nil
      append_bytes(value.to_slice)
    end

    @[AlwaysInline]
    def append_bytes(bytes : Bytes) : Nil
      idx = @length
      grow_views(idx.to_i64 + 1_i64) if idx == @views_cap
      slen = bytes.size
      src = bytes.to_unsafe
      if slen <= StringView::INLINE_MAX_LEN
        @views_ptr[idx] = StringView.make_inline_unchecked(src, slen)
      else
        if @block_len.to_i64 + slen.to_i64 > @block_cap.to_i64
          rotate_block(slen)
        end
        offset = @block_len
        buf_idx = @completed_blocks.size
        Intrinsics.memcpy((@block_ptr + offset).as(Void*), src.as(Void*), slen.to_u64, false)
        @block_len = offset &+ slen
        @views_ptr[idx] = StringView.make_outline_unchecked(src, slen, buf_idx, offset)
      end
      if v = @validity
        v.append(true)
      end
      @length = idx &+ 1
    end

    # Appends a string of exact byte length `len` by yielding a writable destination
    # pointer directly into the inline view or off-GC data block (zero intermediate copies).
    @[AlwaysInline]
    def append_with_bytes(len : Int32, &block : Pointer(UInt8) ->) : Nil
      raise ArgumentError.new("Negative string length: #{len}") if len < 0
      idx = @length
      grow_views(idx.to_i64 + 1_i64) if idx == @views_cap
      if len <= StringView::INLINE_MAX_LEN
        view = StringView.new(len, 0_u32, 0, 0)
        yield (pointerof(view).as(Pointer(UInt8)) + 4) if len > 0
        @views_ptr[idx] = view
      else
        if @block_len.to_i64 + len.to_i64 > @block_cap.to_i64
          rotate_block(len)
        end
        offset = @block_len
        buf_idx = @completed_blocks.size
        dst = @block_ptr + offset
        yield dst
        @block_len = offset &+ len
        @views_ptr[idx] = StringView.make_outline_unchecked(dst, len, buf_idx, offset)
      end
      if v = @validity
        v.append(true)
      end
      @length = idx &+ 1
    end

    @[AlwaysInline]
    def append_null : Nil
      idx = @length
      grow_views(idx.to_i64 + 1_i64) if idx == @views_cap
      @views_ptr[idx] = StringView.new
      v = @validity || init_validity(idx)
      v.append(false)
      @length = idx &+ 1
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
      if cur_alloc = @block_alloc
        blen = @block_len
        @block_alloc = nil
        @block_ptr = Pointer(UInt8).null
        @block_len = 0
        @block_cap = 0
        if blen == 0
          cur_alloc.release
        elsif cur_alloc.capacity - blen >= 4096
          tight = begin
            AlignedBuffer.allocate(blen, pool: @pool, zero: false)
          rescue ex
            cur_alloc.release
            raise ex
          end
          tight.data_ptr.copy_from(cur_alloc.pointer, blen)
          cur_alloc.release
          @completed_blocks << tight
        else
          @completed_blocks << AlignedBuffer.new(unchecked_allocation: cur_alloc, byte_offset: 0_i64, byte_length: blen.to_i64)
        end
      end
      len = @length
      blocks = @completed_blocks
      @completed_blocks = [] of AlignedBuffer
      alloc = @views_alloc
      v = @validity
      @views_alloc = nil
      @views_ptr = Pointer(StringView).null
      @views_cap = 0
      @validity = nil
      @length = 0

      vbytes = len.to_i64 * sizeof(StringView).to_i64
      views_buf = if alloc
                    if vbytes == 0
                      alloc.release
                      AlignedBuffer.allocate(0_i64, pool: @pool)
                    else
                      AlignedBuffer.new(unchecked_allocation: alloc, byte_offset: 0_i64, byte_length: vbytes)
                    end
                  else
                    AlignedBuffer.allocate(0_i64, pool: @pool)
                  end
      valid : ValidityBitmap? = nil
      begin
        valid = v ? v.finish : nil
        Utf8ViewArray.new(views_buf, blocks, len, valid)
      rescue ex
        valid.try(&.release)
        views_buf.release
        blocks.each(&.release)
        raise ex
      end
    end

    def release : Nil
      if alloc = @views_alloc
        @views_alloc = nil
        @views_ptr = Pointer(StringView).null
        @views_cap = 0
        alloc.release
      end
      if v = @validity
        @validity = nil
        v.release
      end
      if balloc = @block_alloc
        @block_alloc = nil
        @block_ptr = Pointer(UInt8).null
        @block_len = 0
        @block_cap = 0
        balloc.release
      end
      @completed_blocks.each(&.release)
      @completed_blocks.clear
      @length = 0
    end

    @[NoInline]
    private def init_validity(prior_valid : Int32) : ValidityBitmapBuilder
      cap = Math.max(@views_cap, prior_valid + 1)
      v = ValidityBitmapBuilder.new(cap, pool: @pool)
      v.append_valid_run(prior_valid) if prior_valid > 0
      @validity = v
      v
    end

    @[NoInline]
    private def grow_views(needed : Int64) : Nil
      if needed > Int32::MAX
        raise OverflowError.new("Utf8ViewArrayBuilder length #{needed} exceeds Int32::MAX")
      end
      elem_size = sizeof(StringView).to_i64
      doubled = @views_cap == 0 ? 64_i64 : @views_cap.to_i64 * 2_i64
      new_cap_elems = Math.max(doubled, needed)
      new_cap_elems = Int32::MAX.to_i64 if new_cap_elems > Int32::MAX.to_i64
      alloc = @pool.allocate_allocation(new_cap_elems * elem_size, zero: false)
      raw = alloc.pointer
      if old = @views_alloc
        if @length > 0
          AlignedLibC.memcpy(raw.as(Void*), old.pointer.as(Void*), (@length.to_i64 * elem_size).to_u64)
        end
        old.release
      end
      @views_alloc = alloc
      @views_ptr = raw.as(Pointer(StringView))
      @views_cap = Math.min(alloc.capacity // elem_size, Int32::MAX.to_i64).to_i32
    end

    @[NoInline]
    private def rotate_block(needed : Int32) : Nil
      if cur = @block_alloc
        if @block_len > 0
          @completed_blocks << AlignedBuffer.new(unchecked_allocation: cur, byte_offset: 0_i64, byte_length: @block_len.to_i64)
        else
          cur.release
        end
        @block_alloc = nil
        @block_ptr = Pointer(UInt8).null
        @block_len = 0
        @block_cap = 0
      end
      cap = Math.max(@block_size, needed)
      alloc = @pool.allocate_allocation(cap.to_i64, zero: false)
      @block_alloc = alloc
      @block_ptr = alloc.pointer
      @block_len = 0
      @block_cap = Math.min(alloc.capacity, Int32::MAX.to_i64).to_i32
    end
  end
end
