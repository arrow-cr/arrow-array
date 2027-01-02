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
    # Optional null-validity bitmap (`nil` when all elements are valid).
    getter validity : ValidityBitmap?
    # Number of logical elements in this array.
    getter length : Int32

    # Returns `Arrow::DataType.binary_view`.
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
    # Does not keep the array alive, see `Arrow.keep_alive`.
    @[AlwaysInline]
    def views_ptr : Pointer(StringView)
      @views.as_ptr(StringView)
    end

    # Zero-copy `Bytes` view into the underlying inline or out-of-line bytes.
    # Caller must ensure `index` is valid and `self` stays live. Raises
    # `IndexOutOfBoundsError` for a view that points outside its data buffer.
    # Does not keep the array alive, see `Arrow.keep_alive`.
    @[AlwaysInline]
    def raw_bytes(index : Int32) : Bytes
      StringView.bytes_at(views_ptr + index, @data_buffers)
    end

    # Fast zero-allocation equality check between index `i` and a target byte slice.
    # Caller guarantees `index` is valid (non-null). Use `#equals_bytes?` when nullness
    # has not been pre-checked.
    @[AlwaysInline]
    def raw_equals_bytes?(index : Int32, target : Bytes) : Bool
      StringView.equals_bytes?(views_ptr + index, @data_buffers, target)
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
    ensure
      Arrow.keep_alive(self)
    end

    # Materializes all elements into an `Array(Bytes?)` of owned byte copies.
    def to_a : Array(Bytes?)
      if v = @validity
        Array(Bytes?).new(@length) { |i| v.valid?(i) ? raw_bytes(i).dup : nil }
      else
        Array(Bytes?).new(@length) { |i| raw_bytes(i).dup }
      end
    ensure
      Arrow.keep_alive(self)
    end

    # Returns a zero-copy slice of `len` elements starting at `offset`.
    # Caller is responsible for calling `#release` on the returned array.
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

    # Returns a new handle sharing the underlying view and data buffers (increments refcounts).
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

    # Deterministically releases the view buffer, all data buffers, and the optional validity bitmap.
    def release : Nil
      @views.release
      @data_buffers.each(&.release)
      @validity.try(&.release)
    end
  end

  # Streaming builder for `BinaryViewArray`.
  # Packs out-of-line binary payloads (> 12 bytes) into growing off-GC data blocks,
  # exactly like `Utf8ViewArrayBuilder`: the two layouts differ only in their type.
  class BinaryViewArrayBuilder
    # Byte capacity (64 KiB) of the first out-of-line payload block.
    DEFAULT_BLOCK_SIZE = Utf8ViewArrayBuilder::DEFAULT_BLOCK_SIZE
    # Byte capacity (16 MiB) at which blocks stop growing.
    MAX_BLOCK_SIZE = Utf8ViewArrayBuilder::MAX_BLOCK_SIZE

    @views : Utf8ViewArrayBuilder

    # Creates a new `BinaryViewArrayBuilder` pre-allocating `initial_capacity` view slots.
    # An explicit `block_size` applies to every block.
    def initialize(
      initial_capacity : Int32 = 64,
      pool : MemoryPool = MemoryPool.default,
      block_size : Int32? = nil,
    )
      @views = Utf8ViewArrayBuilder.new(initial_capacity, pool, block_size)
    end

    # Number of binary elements currently appended.
    def length : Int32
      @views.length
    end

    # Backing `MemoryPool` used for allocations.
    def pool : MemoryPool
      @views.pool
    end

    # Appends a non-null `Bytes` payload.
    @[AlwaysInline]
    def append(value : Bytes) : Nil
      @views.append_bytes(value)
    end

    # Appends raw `bytes`, storing payloads <= 12 bytes inline and larger ones in data blocks.
    @[AlwaysInline]
    def append_bytes(bytes : Bytes) : Nil
      @views.append_bytes(bytes)
    end

    # Appends a value of exact byte length `len` by yielding a writable destination pointer.
    @[AlwaysInline]
    def append_with_bytes(len : Int32, & : Pointer(UInt8) ->) : Nil
      @views.append_with_bytes(len) { |target| yield target }
    end

    # Appends a null entry.
    @[AlwaysInline]
    def append_null : Nil
      @views.append_null
    end

    # Appends `value` if non-nil, or a null entry otherwise.
    @[AlwaysInline]
    def append_nullable(value : Bytes?) : Nil
      value ? append(value) : append_null
    end

    # Finalizes the builder, transferring buffer ownership to a new `BinaryViewArray`.
    def finish : BinaryViewArray
      array = @views.finish
      BinaryViewArray.new(array.views, array.data_buffers, array.length, array.validity)
    end

    # Releases any unfinished buffers held by the builder.
    def release : Nil
      @views.release
    end
  end
end
