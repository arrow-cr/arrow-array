require "./array"
require "./utf8_view_array"

module Arrow
  # Columnar binary array using Arrow `BinaryView` 16-byte inline/prefix views.
  #
  # Shares the exact same 16-byte `StringView` layout as `Utf8ViewArray`:
  # - Payloads <= 12 bytes are stored inline inside the view slot.
  # - Payloads > 12 bytes store a 4-byte prefix + `{buffer_index, buffer_offset}`
  #   pointing into off-GC `data_buffers`.
  class BinaryViewArray < ColumnArray
    getter views : AlignedBuffer
    getter data_buffers : Array(AlignedBuffer)
    getter validity : ValidityBitmap?
    getter length : Int32

    def data_type : DataType
      DataType.binary_view
    end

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
        buf = @data_buffers[v_ptr.value.buffer_index]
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
        target_prefix = 0_u32
        AlignedLibC.memcpy(pointerof(target_prefix).as(Void*), target.to_unsafe.as(Void*), 4_u64)
        return false unless v_ptr.value.prefix == target_prefix

        buf = @data_buffers[v_ptr.value.buffer_index]
        src = buf.data_ptr + v_ptr.value.buffer_offset
        AlignedLibC.memcmp(src.as(Void*), target.to_unsafe.as(Void*), len.to_u64) == 0
      end
    end

    # Materializes an owned `Bytes` slice at `index` (or `nil` if null).
    def [](index : Int32) : Bytes?
      if index < 0 || index >= @length
        raise IndexOutOfBoundsError.new("Index #{index} out of bounds for length #{@length}")
      end
      return nil if null?(index)
      raw_bytes(index).dup
    end

    def to_a : Array(Bytes?)
      Array(Bytes?).new(@length) { |i| self[i] }
    end

    def slice(offset : Int32, len : Int32) : BinaryViewArray
      if offset < 0 || len < 0 || offset + len > @length
        raise IndexOutOfBoundsError.new("Slice [#{offset}, #{offset + len}) out of bounds for length #{@length}")
      end
      sliced_views = @views.slice(offset * sizeof(StringView), len * sizeof(StringView))
      retained_data = @data_buffers.map(&.retain)
      BinaryViewArray.new(sliced_views, retained_data, len, @validity.try(&.slice(offset, len)))
    end

    def retain : BinaryViewArray
      BinaryViewArray.new(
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

  # Streaming builder for `BinaryViewArray`.
  # Packs out-of-line binary payloads (> 12 bytes) into 64 KiB off-GC data blocks.
  class BinaryViewArrayBuilder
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
    def append(value : Bytes) : Nil
      append_bytes(value)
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

    @[AlwaysInline]
    def append_null : Nil
      @views.append_value(StringView.new)
      @validity.append(false)
      @length += 1
    end

    @[AlwaysInline]
    def append_nullable(value : Bytes?) : Nil
      if value.nil?
        append_null
      else
        append(value)
      end
    end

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
      BinaryViewArray.new(@views.finish, blocks, len, @validity.finish)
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
