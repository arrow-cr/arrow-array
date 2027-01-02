require "./handles"

module Arrow
  # Column of binary values that all have the same number of bytes (`FixedSizeBinary(n)`),
  # such as UUIDs and hashes, stored back to back.
  #
  # `#[]`, `#each`, and `#to_a` copy every value; use `#raw_bytes` or `#equals_bytes?` in hot paths.
  #
  # ```
  # arr = Arrow::FixedSizeBinaryArray.from_nullable([Bytes[1, 2], nil], byte_width: 2)
  # arr[0] # => Bytes[1, 2]
  # arr[1] # => nil
  # arr.release
  # ```
  class FixedSizeBinaryArray < ColumnArray
    include ArrayElements(Bytes?)

    # Logical `DataType::FixedSizeBinary(byte_width)` descriptor for this array.
    getter data_type : DataType
    # Buffer of `length * byte_width` bytes.
    getter values : AlignedBuffer
    # Optional null-validity bitmap (`nil` when all elements are valid).
    getter validity : ValidityBitmap?
    # Number of logical elements in this array.
    getter length : Int32
    # Number of bytes in each value.
    getter byte_width : Int32

    # Copies `items`, each of which must have `byte_width` bytes.
    def self.from_values(items : Enumerable(Bytes), byte_width : Int32, pool : MemoryPool = MemoryPool.default) : FixedSizeBinaryArray
      from_nullable(items, byte_width, pool)
    end

    # Copies `items`, each of which must be `nil` or have `byte_width` bytes.
    def self.from_nullable(items : Enumerable(Bytes?), byte_width : Int32, pool : MemoryPool = MemoryPool.default) : FixedSizeBinaryArray
      items = items.to_a # counting an iterator would use it up
      builder = FixedSizeBinaryArrayBuilder.new(byte_width, items.size, pool: pool)
      begin
        items.each { |item| builder.append_nullable(item) }
        builder.finish
      rescue ex
        builder.release
        raise ex
      end
    end

    # Wraps `values` as `length` elements of `data_type` (`DataType.fixed_size_binary(n)`).
    def initialize(@values : AlignedBuffer, @length : Int32, @validity : ValidityBitmap?, @data_type : DataType)
      unless @data_type.fixed_size_binary? && (width = @data_type.fixed_size)
        raise TypeError.new("FixedSizeBinaryArray requires DataType::FixedSizeBinary, got #{@data_type}")
      end
      @byte_width = width
      raise ArgumentError.new("Negative FixedSizeBinaryArray length: #{@length}") if @length < 0
      Offsets.check_size(@values, UInt8, @length.to_i64 * width, "FixedSizeBinaryArray values")
      if (v = @validity) && v.length != @length
        raise ArgumentError.new("FixedSizeBinaryArray validity length #{v.length} != length #{@length}")
      end
    end

    # Pointer to the first byte of the first value.
    # Does not keep the array alive, see `Arrow.keep_alive`.
    @[AlwaysInline]
    def values_ptr : Pointer(UInt8)
      @values.data_ptr
    end

    # Zero-copy view of the bytes at `index`, without a null or bounds check.
    # Does not keep the array alive, see `Arrow.keep_alive`.
    @[AlwaysInline]
    def raw_bytes(index : Int32) : Bytes
      Bytes.new(values_ptr + index.to_i64 * @byte_width, @byte_width)
    end

    # Compares the bytes at `index` with `target`; `false` if the row is null.
    @[AlwaysInline]
    def equals_bytes?(index : Int32, target : Bytes) : Bool
      !null?(index) && raw_bytes(index) == target
    end

    # Materializes an owned `Bytes` copy at `index`, or returns `nil` if null.
    @[AlwaysInline]
    def unsafe_fetch(index : Int) : Bytes?
      i = index.to_i32!
      null?(i) ? nil : raw_bytes(i).dup
    ensure
      Arrow.keep_alive(self)
    end

    # Returns a zero-copy slice of `len` elements starting at `offset`.
    # Caller is responsible for calling `#release` on the returned array.
    def slice(offset : Int32, len : Int32) : FixedSizeBinaryArray
      check_slice!(offset, len)
      Handles.collect do |handles|
        values = handles.add(@values.slice(offset.to_i64 * @byte_width, len.to_i64 * @byte_width))
        FixedSizeBinaryArray.new(values, len, handles.add(@validity.try(&.slice(offset, len))), @data_type)
      end
    end

    # Returns a new handle sharing the underlying value buffer and validity bitmap (increments refcounts).
    def retain : FixedSizeBinaryArray
      Handles.collect do |handles|
        values = handles.add(@values.retain)
        FixedSizeBinaryArray.new(values, @length, handles.add(@validity.try(&.retain)), @data_type)
      end
    end

    # Deterministically releases the underlying value buffer and optional validity bitmap.
    def release : Nil
      @values.release
      @validity.try(&.release)
    end
  end

  # Growable builder for `FixedSizeBinaryArray`.
  class FixedSizeBinaryArrayBuilder
    # Number of elements currently appended.
    getter length : Int32 = 0
    # Backing `MemoryPool` used for allocations.
    getter pool : MemoryPool
    # Type of the finished array.
    getter data_type : DataType

    @values : BufferBuilder
    @validity : ValidityBitmapBuilder
    @byte_width : Int32

    # Creates a builder for values of `byte_width` bytes.
    def initialize(@byte_width : Int32, initial_capacity : Int32 = 64, @pool : MemoryPool = MemoryPool.default)
      raise ArgumentError.new("Negative FixedSizeBinaryArrayBuilder initial_capacity: #{initial_capacity}") if initial_capacity < 0
      @data_type = DataType.fixed_size_binary(@byte_width)
      @values = BufferBuilder.new(initial_capacity.to_i64 * @byte_width, pool: @pool)
      @validity = ValidityBitmapBuilder.new(initial_capacity, pool: @pool)
    end

    # Appends a copy of `value`, which must have exactly `byte_width` bytes.
    def append(value : Bytes) : Nil
      if value.size != @byte_width
        raise ArgumentError.new("FixedSizeBinary(#{@byte_width}) cannot hold a value of #{value.size} bytes")
      end
      reserve(true)
      @values.append(value)
      @length += 1
    end

    # Appends a null entry.
    def append_null : Nil
      reserve(false)
      (@values.data_ptr + @values.byte_length).clear(@byte_width)
      @values.advance(@byte_width)
      @length += 1
    end

    # Appends `value` if non-nil, or a null entry otherwise.
    def append_nullable(value : Bytes?) : Nil
      value ? append(value) : append_null
    end

    # Everything that may raise, so that a failed append leaves the builder as it was.
    @[AlwaysInline]
    private def reserve(valid : Bool) : Nil
      raise OverflowError.new("FixedSizeBinaryArrayBuilder length exceeds Int32::MAX") if @length == Int32::MAX
      @values.ensure_capacity(@byte_width)
      @validity.append(valid)
    end

    # Finalizes the builder, transferring buffer ownership to a new array.
    def finish : FixedSizeBinaryArray
      length = @length
      @length = 0
      Handles.collect do |handles|
        values = handles.add(@values.finish)
        FixedSizeBinaryArray.new(values, length, handles.add(@validity.finish), @data_type)
      end
    end

    # Releases all internal buffers and resets this builder to empty.
    def release : Nil
      @values.release
      @validity.release
      @length = 0
    end
  end
end
