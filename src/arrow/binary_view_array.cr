require "./array"
require "./utf8_view_array"

module Arrow
  # Columnar binary array using Arrow `BinaryView` 16-byte inline/prefix views.
  #
  # Shares the exact same 16-byte `StringView` layout as `Utf8ViewArray`:
  # - Payloads <= 12 bytes are stored inline inside the view slot.
  # - Payloads > 12 bytes store a 4-byte prefix + `{buffer_index, buffer_offset}`
  #   pointing into off-GC `data_buffers`.
  #
  # Note: `Indexable` operations (`each`, `[]`, `unsafe_fetch`) copy bytes into
  # an owned `Bytes` slice per non-null element (never returning a dangling
  # `#raw_bytes` view). Use `#raw_bytes` or `#equals_bytes?` in hot paths.
  #
  # ```
  # pool = Arrow::MemoryPool.new
  # arr = Arrow::BinaryViewArray.from_values([Bytes[1, 2, 3], Bytes[4, 5]], pool: pool)
  # arr.equals_bytes?(0, Bytes[1, 2, 3]) # => true
  # arr.release
  # ```
  class BinaryViewArray < ColumnArray
    include ArrayElements(Bytes?)

    # Off-GC buffer holding `length` contiguous 16-byte `StringView` slots.
    getter views : AlignedBuffer
    # Out-of-line off-GC data blocks referenced by views longer than 12 bytes.
    getter data_buffers : Array(AlignedBuffer)
    getter validity : ValidityBitmap?
    getter length : Int32

    def data_type : DataType
      DataType.binary_view
    end

    # Builds a non-null `BinaryViewArray` from an enumerable of `Bytes`.
    def self.from_values(
      items : Enumerable(Bytes),
      pool : MemoryPool = MemoryPool.default,
    ) : BinaryViewArray
      arr = items.is_a?(Array(Bytes)) ? items : items.to_a
      builder = BinaryViewArrayBuilder.new(arr.size, pool: pool)
      begin
        arr.each { |b| builder.append(b) }
        builder.finish
      rescue ex
        builder.release
        raise ex
      end
    end

    # Builds a nullable `BinaryViewArray` from an enumerable of `Bytes?`.
    def self.from_nullable(
      items : Enumerable(Bytes?),
      pool : MemoryPool = MemoryPool.default,
    ) : BinaryViewArray
      arr = items.is_a?(Array(Bytes?)) ? items : items.to_a
      builder = BinaryViewArrayBuilder.new(arr.size, pool: pool)
      begin
        arr.each { |b| builder.append_nullable(b) }
        builder.finish
      rescue ex
        builder.release
        raise ex
      end
    end

    # Wraps `views`, `data_buffers`, and an optional `validity` bitmap as a `BinaryViewArray`.
    def initialize(
      @views : AlignedBuffer,
      @data_buffers : Array(AlignedBuffer),
      @length : Int32,
      @validity : ValidityBitmap? = nil,
    )
      raise ArgumentError.new("Negative BinaryViewArray length: #{@length}") if @length < 0
      needed_bytes = @length.to_i64 * sizeof(StringView).to_i64
      if @views.byte_length < needed_bytes
        raise ArgumentError.new(
          "BinaryViewArray views buffer too small: #{@views.byte_length} bytes, need #{needed_bytes}"
        )
      end
      if (v = @validity) && v.length != @length
        raise ArgumentError.new("BinaryViewArray validity length #{v.length} != length #{@length}")
      end
    end

    # Returns a raw typed pointer to the 16-byte `StringView` slot buffer.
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

    # Materializes an owned `Bytes` copy at `index` (or `nil` if null).
    # Note: copies bytes to avoid dangling views; prefer `#raw_bytes` in hot paths.
    @[AlwaysInline]
    def unsafe_fetch(index : Int) : Bytes?
      i = index.to_i32!
      null?(i) ? nil : raw_bytes(i).dup
    end

    def to_a : Array(Bytes?)
      base_ptr = views_ptr
      bufs_ptr = @data_buffers.to_unsafe
      bufs_size = @data_buffers.size
      if v = @validity
        Array(Bytes?).new(@length) do |i|
          if v.valid?(i)
            vp = base_ptr + i
            len = vp.value.length
            if len <= StringView::INLINE_MAX_LEN
              Bytes.new(vp.as(Pointer(UInt8)) + 4, len).dup
            else
              buf_idx = vp.value.buffer_index
              if buf_idx < 0 || buf_idx >= bufs_size
                raise IndexOutOfBoundsError.new("StringView buffer_index #{buf_idx} out of bounds for #{bufs_size} data buffers")
              end
              Bytes.new(bufs_ptr[buf_idx].data_ptr + vp.value.buffer_offset, len).dup
            end
          else
            nil
          end
        end
      else
        Array(Bytes?).new(@length) do |i|
          vp = base_ptr + i
          len = vp.value.length
          if len <= StringView::INLINE_MAX_LEN
            Bytes.new(vp.as(Pointer(UInt8)) + 4, len).dup
          else
            buf_idx = vp.value.buffer_index
            if buf_idx < 0 || buf_idx >= bufs_size
              raise IndexOutOfBoundsError.new("StringView buffer_index #{buf_idx} out of bounds for #{bufs_size} data buffers")
            end
            Bytes.new(bufs_ptr[buf_idx].data_ptr + vp.value.buffer_offset, len).dup
          end
        end
      end
    end

    def slice(offset : Int32, len : Int32) : BinaryViewArray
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
        BinaryViewArray.new(sliced_views, retained_data, len, sliced_valid)
      rescue ex
        sliced_valid.try(&.release)
        retained_data.each(&.release)
        sliced_views.release
        raise ex
      end
    end

    def retain : BinaryViewArray
      ret_views = @views.retain
      retained_data = Array(AlignedBuffer).new(@data_buffers.size)
      ret_valid : ValidityBitmap? = nil
      begin
        @data_buffers.each { |b| retained_data << b.retain }
        ret_valid = @validity.try(&.retain)
        BinaryViewArray.new(ret_views, retained_data, @length, ret_valid)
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

  # Streaming builder for `BinaryViewArray`.
  # Packs out-of-line binary payloads (> 12 bytes) into 64 KiB off-GC data blocks.
  class BinaryViewArrayBuilder
    # Default byte capacity (64 KiB) for each out-of-line payload block.
    DEFAULT_BLOCK_SIZE = 64 * 1024

    # Number of binary elements currently appended.
    getter length : Int32 = 0
    # Backing `MemoryPool` used for allocations.
    getter pool : MemoryPool

    @views : TypedBufferBuilder(StringView)
    @validity : ValidityBitmapBuilder
    @completed_blocks : Array(AlignedBuffer)
    @current_block : BufferBuilder?
    @block_size : Int32

    # Creates a new `BinaryViewArrayBuilder` pre-allocating `initial_capacity` view slots.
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

    # Appends a non-null `Bytes` payload.
    @[AlwaysInline]
    def append(value : Bytes) : Nil
      append_bytes(value)
    end

    # Appends raw `bytes`, storing payloads <= 12 bytes inline and larger ones in data blocks.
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

    # Appends a null entry.
    @[AlwaysInline]
    def append_null : Nil
      @views.append(StringView.new)
      @validity.append(false)
      @length += 1
    end

    # Appends `value` if non-nil, or a null entry otherwise.
    @[AlwaysInline]
    def append_nullable(value : Bytes?) : Nil
      if value.nil?
        append_null
      else
        append(value)
      end
    end

    # Finalizes the builder, transferring buffer ownership to a new `BinaryViewArray`.
    def finish : BinaryViewArray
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
        BinaryViewArray.new(views_buf, blocks, len, valid)
      rescue ex
        valid.try(&.release)
        views_buf.release
        blocks.each(&.release)
        raise ex
      end
    end

    # Releases all internal buffers and resets this builder to empty.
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
