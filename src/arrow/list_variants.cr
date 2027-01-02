require "./handles"
require "./selection_vector"

module Arrow
  # List column whose rows all have the same number of elements (`FixedSizeList<T, n>`),
  # such as vectors and embeddings.
  #
  # Row `i` owns elements `i * list_size ... (i + 1) * list_size` of `#values`. That includes
  # null rows, which take up space as well.
  #
  # ```
  # values = Arrow::Float32Array.from_values([1_f32, 2_f32, 3_f32, 4_f32])
  # vectors = Arrow::FixedSizeListArray.new(values, list_size: 2, length: 2)
  # vectors.value_range(1) # => {2, 4}
  # vectors.release
  # ```
  class FixedSizeListArray < ColumnArray
    # Logical `DataType::FixedSizeList` descriptor for this array.
    getter data_type : DataType
    # Child array with at least `length * list_size` elements, the first belonging to row 0.
    getter values : ColumnArray
    # Optional null-validity bitmap (`nil` when all list rows are valid).
    getter validity : ValidityBitmap?
    # Number of logical list rows in this array.
    getter length : Int32
    # Number of elements in every row.
    getter list_size : Int32

    # Takes ownership of `values` and `validity`. `data_type` defaults to a list of nullable
    # elements named `"item"`.
    def initialize(
      @values : ColumnArray,
      @list_size : Int32,
      @length : Int32,
      @validity : ValidityBitmap? = nil,
      data_type : DataType? = nil,
    )
      raise ArgumentError.new("Negative FixedSizeListArray length: #{@length}") if @length < 0
      @data_type = data_type || DataType.fixed_size_list(@values.data_type, @list_size)
      unless @data_type.fixed_size_list? && @data_type.fixed_size == @list_size
        raise TypeError.new("FixedSizeListArray of size #{@list_size} cannot have type #{@data_type}")
      end
      if @length.to_i64 * @list_size > @values.length
        raise ValidationError.new(
          "FixedSizeListArray of #{@length} rows of #{@list_size} needs more than #{@values.length} child elements"
        )
      end
      if (v = @validity) && v.length != @length
        raise ArgumentError.new("FixedSizeListArray validity length #{v.length} != length #{@length}")
      end
    end

    # Returns the `{start_index, end_index}` range into `#values` for row `i`.
    def value_range(i : Int32) : {Int32, Int32}
      check_index!(i)
      {i * @list_size, (i + 1) * @list_size}
    end

    # Number of elements at row `i`: `#list_size`, or 0 if the row is null.
    def list_length(i : Int32) : Int32
      check_index!(i)
      null?(i) ? 0 : @list_size
    end

    # Zero-copy slice of `#values` for row `i`, to be released by the caller.
    def list_slice(i : Int32) : ColumnArray
      check_index!(i)
      @values.slice(i * @list_size, @list_size)
    end

    # Like `#list_slice`, but `nil` for a null row.
    def list_slice?(i : Int32) : ColumnArray?
      check_index!(i)
      null?(i) ? nil : list_slice(i)
    end

    # Returns a zero-copy slice of `len` list rows starting at `offset`.
    # Caller is responsible for calling `#release` on the returned array.
    def slice(offset : Int32, len : Int32) : FixedSizeListArray
      check_slice!(offset, len)
      Handles.collect do |handles|
        values = handles.add(@values.slice(offset * @list_size, len * @list_size))
        FixedSizeListArray.new(values, @list_size, len, handles.add(@validity.try(&.slice(offset, len))), @data_type)
      end
    end

    # Returns a new handle sharing the underlying child array and validity bitmap (increments refcounts).
    def retain : FixedSizeListArray
      Handles.collect do |handles|
        values = handles.add(@values.retain)
        FixedSizeListArray.new(values, @list_size, @length, handles.add(@validity.try(&.retain)), @data_type)
      end
    end

    # Deterministically releases the child values array and optional validity bitmap.
    def release : Nil
      @values.release
      @validity.try(&.release)
    end
  end

  # Row and validity builder for `FixedSizeListArray`. The caller appends `list_size`
  # elements to its own child builder for every row, null rows included.
  class FixedSizeListArrayBuilder
    # Number of rows currently appended.
    getter length : Int32 = 0
    # Backing `MemoryPool` used for allocations.
    getter pool : MemoryPool
    # Number of elements in every row.
    getter list_size : Int32

    @validity : ValidityBitmapBuilder

    # Creates a builder for rows of `list_size` elements.
    def initialize(@list_size : Int32, initial_capacity : Int32 = 64, @pool : MemoryPool = MemoryPool.default)
      raise ArgumentError.new("Negative FixedSizeList size: #{@list_size}") if @list_size < 0
      @validity = ValidityBitmapBuilder.new(initial_capacity, pool: @pool)
    end

    # Appends a non-null row.
    def append_list : Nil
      append(true)
    end

    # Appends a null row, which still needs `list_size` (arbitrary or null) child elements.
    def append_null : Nil
      append(false)
    end

    # Appends a validity bit and increments the row count, checking for `Int32::MAX` overflow.
    private def append(valid : Bool) : Nil
      raise OverflowError.new("FixedSizeListArrayBuilder length exceeds Int32::MAX") if @length == Int32::MAX
      @validity.append(valid)
      @length += 1
    end

    # Transfers ownership of `values` into the new array.
    def finish(values : ColumnArray, data_type : DataType? = nil) : FixedSizeListArray
      length = @length
      if length.to_i64 * @list_size != values.length
        raise ArgumentError.new("#{length} rows of #{@list_size} elements do not match #{values.length} child elements")
      end
      @length = 0
      Handles.collect do |handles|
        FixedSizeListArray.new(values, @list_size, length, handles.add(@validity.finish), data_type)
      end
    end

    # Releases the validity buffer and resets this builder to empty.
    def release : Nil
      @validity.release
      @length = 0
    end
  end

  # List column with an offset and a size per row (`ListView<T>`), so rows may share
  # elements, skip some, and come in any order.
  #
  # ```
  # values = Arrow::Int64Array.from_values([1_i64, 2_i64, 3_i64])
  # builder = Arrow::ListViewArrayBuilder.new
  # builder.append_view(1, 2)
  # builder.append_view(0, 3)
  # views = builder.finish(values)
  # views.value_range(1) # => {0, 3}
  # views.release
  # ```
  class ListViewArray < ColumnArray
    # Logical `DataType::ListView` descriptor for this array.
    getter data_type : DataType
    # `Int32` buffer with the index in `#values` of each row's first element.
    getter offsets : AlignedBuffer
    # `Int32` buffer with the number of elements in each row.
    getter sizes : AlignedBuffer
    # Child array holding the elements of all rows.
    getter values : ColumnArray
    # Optional null-validity bitmap (`nil` when all list-view rows are valid).
    getter validity : ValidityBitmap?
    # Number of logical list-view rows in this array.
    getter length : Int32

    # Takes ownership of all handles. The ranges are checked when they are read; call
    # `#validate!` to check them all.
    def initialize(
      @offsets : AlignedBuffer,
      @sizes : AlignedBuffer,
      @values : ColumnArray,
      @length : Int32,
      @validity : ValidityBitmap? = nil,
      data_type : DataType? = nil,
    )
      raise ArgumentError.new("Negative ListViewArray length: #{@length}") if @length < 0
      Offsets.check_size(@offsets, Int32, @length.to_i64, "ListViewArray offsets")
      Offsets.check_size(@sizes, Int32, @length.to_i64, "ListViewArray sizes")
      if (v = @validity) && v.length != @length
        raise ArgumentError.new("ListViewArray validity length #{v.length} != length #{@length}")
      end
      @data_type = data_type || DataType.list_view(@values.data_type)
      raise TypeError.new("ListViewArray cannot have type #{@data_type}") unless @data_type.list_view?
    end

    # Creates a `ListViewArray` from the `Int64` offsets and sizes of a `LargeListView`,
    # copying them to `Int32`. Takes ownership of all handles once it returns; raises
    # `ValidationError` for values outside the child array.
    def self.from_large(
      offsets : AlignedBuffer,
      sizes : AlignedBuffer,
      values : ColumnArray,
      length : Int32,
      validity : ValidityBitmap? = nil,
      data_type : DataType? = nil,
      pool : MemoryPool = MemoryPool.default,
    ) : ListViewArray
      raise ArgumentError.new("Negative ListViewArray length: #{length}") if length < 0
      result = Handles.collect do |handles|
        small_offsets = handles.add(Offsets.narrow(offsets, 0_i64, length.to_i64, values.length, pool, "LargeListView offset"))
        small_sizes = handles.add(Offsets.narrow(sizes, 0_i64, length.to_i64, values.length, pool, "LargeListView size"))
        new(small_offsets, small_sizes, values, length, validity, data_type)
      end
      offsets.release
      sizes.release
      result
    end

    # Pointer to the offset of row 0.
    # Does not keep the array alive, see `Arrow.keep_alive`.
    @[AlwaysInline]
    def offsets_ptr : Pointer(Int32)
      @offsets.as_ptr(Int32)
    end

    # Pointer to the size of row 0.
    # Does not keep the array alive, see `Arrow.keep_alive`.
    @[AlwaysInline]
    def sizes_ptr : Pointer(Int32)
      @sizes.as_ptr(Int32)
    end

    # Returns the `{start_index, end_index}` range into `#values` for row `i`, checked to lie inside it.
    def value_range(i : Int32) : {Int32, Int32}
      check_index!(i)
      start = offsets_ptr[i]
      size = sizes_ptr[i]
      if start < 0 || size < 0 || start.to_i64 + size > @values.length
        raise ValidationError.new("ListView row #{i} spans #{size} elements at #{start} of a child with #{@values.length}")
      end
      {start, start + size}
    end

    # Number of elements at row `i`, 0 if the row is null.
    def list_length(i : Int32) : Int32
      check_index!(i)
      null?(i) ? 0 : sizes_ptr[i]
    end

    # Zero-copy slice of `#values` for row `i`, to be released by the caller.
    def list_slice(i : Int32) : ColumnArray
      from, to = value_range(i)
      @values.slice(from, to - from)
    end

    # Like `#list_slice`, but `nil` for a null row.
    def list_slice?(i : Int32) : ColumnArray?
      check_index!(i)
      null?(i) ? nil : list_slice(i)
    end

    # Returns what it takes to rewrite this array as a `ListArray`: an `Int32` offsets buffer
    # of `length + 1` entries and the indices of the child elements in row order, to be
    # gathered from `#values` with a take kernel. Null rows become empty. The caller owns both.
    def list_layout(pool : MemoryPool = MemoryPool.default) : {AlignedBuffer, SelectionVector}
      total = 0_i64
      @length.times do |i|
        next if null?(i)
        from, to = value_range(i) # raises for a view outside the child
        total += to - from
      end
      raise OverflowError.new("ListView with #{total} elements in total exceeds Int32::MAX") if total > Int32::MAX

      Handles.collect do |handles|
        list_offsets = handles.add(AlignedBuffer.allocate((@length.to_i64 + 1) * sizeof(Int32), pool: pool))
        indices = handles.add(AlignedBuffer.allocate(total * sizeof(UInt32), pool: pool))
        offset_ptr = list_offsets.as_ptr(Int32)
        index_ptr = indices.as_ptr(UInt32)
        position = 0
        offset_ptr[0] = 0
        @length.times do |i|
          unless null?(i)
            from, to = value_range(i)
            while from < to
              index_ptr[position] = from.to_u32!
              position &+= 1
              from &+= 1
            end
          end
          offset_ptr[i.to_i64 + 1] = position
        end
        {list_offsets, SelectionVector.new(indices, position)}
      end
    end

    # Returns a zero-copy slice of `len` rows starting at `offset`.
    # Caller is responsible for calling `#release` on the returned array.
    def slice(offset : Int32, len : Int32) : ListViewArray
      check_slice!(offset, len)
      Handles.collect do |handles|
        ListViewArray.new(
          handles.add(@offsets.slice(offset.to_i64 * sizeof(Int32), len.to_i64 * sizeof(Int32))),
          handles.add(@sizes.slice(offset.to_i64 * sizeof(Int32), len.to_i64 * sizeof(Int32))),
          handles.add(@values.retain), len, handles.add(@validity.try(&.slice(offset, len))), @data_type
        )
      end
    end

    # Returns a new handle sharing the underlying buffers and child values array (increments refcounts).
    def retain : ListViewArray
      Handles.collect do |handles|
        ListViewArray.new(
          handles.add(@offsets.retain), handles.add(@sizes.retain), handles.add(@values.retain),
          @length, handles.add(@validity.try(&.retain)), @data_type
        )
      end
    end

    # Deterministically releases offsets, sizes, child values, and optional validity bitmap.
    def release : Nil
      @offsets.release
      @sizes.release
      @values.release
      @validity.try(&.release)
    end
  end

  # Builder for `ListViewArray`. The caller fills the child array itself.
  class ListViewArrayBuilder
    # Number of rows currently appended.
    getter length : Int32 = 0
    # Child index after the furthest element any row refers to; `#append_list` continues there.
    getter current_offset : Int32 = 0
    # Backing `MemoryPool` used for allocations.
    getter pool : MemoryPool

    @offsets : TypedBufferBuilder(Int32)
    @sizes : TypedBufferBuilder(Int32)
    @validity : ValidityBitmapBuilder

    # Creates a builder with space for `initial_capacity` rows.
    def initialize(initial_capacity : Int32 = 64, @pool : MemoryPool = MemoryPool.default)
      @offsets = TypedBufferBuilder(Int32).new(initial_capacity, pool: @pool)
      @sizes = begin
        TypedBufferBuilder(Int32).new(initial_capacity, pool: @pool)
      rescue ex
        @offsets.release
        raise ex
      end
      @validity = ValidityBitmapBuilder.new(initial_capacity, pool: @pool)
    end

    # Appends a row of the next `element_count` child elements.
    def append_list(element_count : Int32) : Nil
      append_view(@current_offset, element_count)
    end

    # Appends a row of the `size` child elements starting at `offset`.
    def append_view(offset : Int32, size : Int32) : Nil
      raise ArgumentError.new("Negative list view: offset #{offset}, size #{size}") if offset < 0 || size < 0
      stop = offset.to_i64 + size
      raise OverflowError.new("ListViewArray offset #{stop} exceeds Int32::MAX") if stop > Int32::MAX
      push(offset, size, true)
      @current_offset = Math.max(@current_offset, stop.to_i32)
    end

    # Appends a null row.
    def append_null : Nil
      push(0, 0, false)
    end

    # Atomically reserves capacity and appends an `(offset, size, valid)` entry.
    private def push(offset : Int32, size : Int32, valid : Bool) : Nil
      # Growing may raise: do that before changing anything, so a failed append can be retried.
      @offsets.ensure_capacity(1)
      @sizes.ensure_capacity(1)
      @validity.append(valid)
      @offsets.append(offset)
      @sizes.append(size)
      @length += 1
    end

    # Transfers ownership of `values` into the new array.
    def finish(values : ColumnArray, data_type : DataType? = nil) : ListViewArray
      if values.length < @current_offset
        raise ArgumentError.new("ListViewArray values length #{values.length} is smaller than final offset #{@current_offset}")
      end
      length = @length
      @length = 0
      @current_offset = 0
      Handles.collect do |handles|
        ListViewArray.new(
          handles.add(@offsets.finish), handles.add(@sizes.finish), values, length,
          handles.add(@validity.finish), data_type
        )
      end
    end

    # Releases all internal buffers and resets this builder to empty.
    def release : Nil
      @offsets.release
      @sizes.release
      @validity.release
      @length = 0
      @current_offset = 0
    end
  end
end
