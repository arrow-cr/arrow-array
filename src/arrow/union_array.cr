require "./handles"

module Arrow
  # :nodoc:
  # `validity` for arrays that have no bitmap of their own because their nulls live in child
  # arrays. It is computed when first asked for and kept until the array is released.
  module ComputedValidity
    # :nodoc:
    # Boxed holder for the lazily computed validity bitmap so it can be published via `Atomic`.
    class Result
      # Cached validity bitmap (`nil` when no row is null).
      getter bitmap : ValidityBitmap?

      # Wraps `bitmap` for atomic publication.
      def initialize(@bitmap : ValidityBitmap?)
      end
    end

    @computed_validity = Atomic(ComputedValidity::Result?).new(nil)

    # Returns the bitmap of rows whose value is not null, or `nil` if no row is null.
    # This array type stores nulls in its children, so the bitmap is computed on first use.
    def validity : ValidityBitmap?
      if result = @computed_validity.get(:acquire)
        return result.bitmap
      end
      result = ComputedValidity::Result.new(compute_validity)
      existing, stored = @computed_validity.compare_and_set(nil, result)
      return result.bitmap if stored
      # Another thread was faster.
      result.bitmap.try(&.release)
      existing.try(&.bitmap)
    end

    # Releases the cached computed validity bitmap if one was materialized.
    private def release_computed_validity : Nil
      @computed_validity.get(:acquire).try(&.bitmap).try(&.release)
    end
  end

  # Column whose rows can have different types (`Union`). Each row names, by type id, the
  # child array holding its value: at the same index in a sparse union, at an index given
  # by `#offsets` in a dense one.
  #
  # Arrow unions have no validity bitmap; a row is null if its value in the child is. That is
  # what `#null?`, `#null_count`, and `#validity` report.
  #
  # ```
  # type = Arrow::DataType.union([
  #   Arrow::Field.new("number", Arrow::DataType.int64),
  #   Arrow::Field.new("text", Arrow::DataType.utf8_view),
  # ], Arrow::UnionMode::Dense)
  # builder = Arrow::UnionArrayBuilder.new(type)
  # builder.append(0)
  # builder.append(1)
  # builder.append(0)
  # union = builder.finish([
  #   Arrow::Int64Array.from_values([1_i64, 2_i64]),
  #   Arrow::Utf8ViewArray.from_values(["x"]),
  # ] of Arrow::ColumnArray)
  # child, row = union.locate(2)
  # child.as(Arrow::Int64Array)[row] # => 2
  # union.release
  # ```
  class UnionArray < ColumnArray
    include ComputedValidity

    # Logical `DataType::Union` descriptor for this array.
    getter data_type : DataType
    # `Int8` buffer with the type id of every row.
    getter type_ids : AlignedBuffer
    # `Int32` buffer with the child index of every row; `nil` for sparse unions.
    getter offsets : AlignedBuffer?
    # One array per member, in `data_type.child_fields` order.
    getter children : Array(ColumnArray)
    # Number of logical rows in this union array.
    getter length : Int32
    # Layout of the children.
    getter mode : UnionMode

    # Position in `#children` of each type id, -1 for ids the type does not define.
    @child_by_id : StaticArray(Int8, 128)

    # Takes ownership of all handles. Dense unions need `offsets`, sparse ones must not have
    # any. Rows are checked when they are read; call `#validate!` to check them all.
    def initialize(
      @type_ids : AlignedBuffer,
      @children : Array(ColumnArray),
      @length : Int32,
      @data_type : DataType,
      @offsets : AlignedBuffer? = nil,
    )
      ids = @data_type.union_type_ids
      mode = @data_type.union_mode
      raise TypeError.new("UnionArray cannot have type #{@data_type}") unless ids && mode
      @mode = mode
      raise ArgumentError.new("Negative UnionArray length: #{@length}") if @length < 0
      unless ids.size == @children.size
        raise SchemaError.new("#{@data_type} has #{ids.size} members, got #{@children.size} child arrays")
      end
      @child_by_id = StaticArray(Int8, 128).new(-1_i8)
      ids.each_with_index do |id, i|
        raise SchemaError.new("Union type id #{id} is negative") if id < 0
        @child_by_id[id] = i.to_i8
      end
      Offsets.check_size(@type_ids, Int8, @length.to_i64, "UnionArray type id")
      if offsets = @offsets
        raise ArgumentError.new("Sparse UnionArray cannot have offsets") if mode.sparse?
        Offsets.check_size(offsets, Int32, @length.to_i64, "UnionArray offsets")
      elsif mode.dense?
        raise ArgumentError.new("Dense UnionArray needs offsets")
      else
        @children.each_with_index do |child, i|
          next if child.length >= @length
          raise ValidationError.new("Sparse union child #{i} has #{child.length} rows, expected #{@length}")
        end
      end
    end

    # Pointer to the type id of row 0.
    # Does not keep the array alive, see `Arrow.keep_alive`.
    @[AlwaysInline]
    def type_ids_ptr : Pointer(Int8)
      @type_ids.as_ptr(Int8)
    end

    # Pointer to the child index of row 0, for dense unions.
    # Does not keep the array alive, see `Arrow.keep_alive`.
    @[AlwaysInline]
    def offsets_ptr? : Pointer(Int32)?
      @offsets.try(&.as_ptr(Int32))
    end

    # Type id of row `i`.
    def type_id(i : Int32) : Int8
      check_index!(i)
      type_ids_ptr[i]
    end

    # Position in `#children` of the array holding row `i`.
    def child_index(i : Int32) : Int32
      child_index_of(type_id(i))
    end

    # Position in `#children` of the member with the given type id.
    @[AlwaysInline]
    def child_index_of(type_id : Int8) : Int32
      index = type_id < 0 ? -1_i8 : @child_by_id.unsafe_fetch(type_id)
      raise ValidationError.new("Type id #{type_id} is not a member of #{@data_type}") if index < 0
      index.to_i32
    end

    # Child array with the given type id.
    def child_of(type_id : Int8) : ColumnArray
      @children[child_index_of(type_id)]
    end

    # Returns the child array holding the value of row `i` and the value's index in it.
    # The array is borrowed: do not release it.
    def locate(i : Int32) : {ColumnArray, Int32}
      child = @children[child_index(i)]
      return {child, i} unless offsets = offsets_ptr?
      row = offsets[i]
      unless 0 <= row < child.length
        raise ValidationError.new("Union row #{i} refers to element #{row} of a child with #{child.length}")
      end
      {child, row}
    end

    # Returns `true` if the child element selected by row `index` is null.
    def null?(index : Int32) : Bool
      child, row = locate(index)
      child.null?(row)
    end

    # Returns `true` if the child element selected by row `index` is non-null.
    def valid?(index : Int32) : Bool
      !null?(index)
    end

    # Computes a logical validity bitmap across all union rows by querying each row's child.
    private def compute_validity : ValidityBitmap?
      return nil if @children.none? { |child| child.null_count > 0 }
      builder = ValidityBitmapBuilder.new(@length, pool: @type_ids.pool)
      begin
        @length.times { |i| builder.append(valid?(i)) }
        builder.finish
      rescue ex
        builder.release
        raise ex
      end
    end

    # Returns a zero-copy slice of `len` rows starting at `offset`.
    # Caller is responsible for calling `#release` on the returned array.
    def slice(offset : Int32, len : Int32) : UnionArray
      check_slice!(offset, len)
      Handles.collect do |handles|
        ids = handles.add(@type_ids.slice(offset, len))
        offsets = handles.add(@offsets.try(&.slice(offset.to_i64 * sizeof(Int32), len.to_i64 * sizeof(Int32))))
        children = @children.map { |child| handles.add(@mode.sparse? ? child.slice(offset, len) : child.retain).as(ColumnArray) }
        UnionArray.new(ids, children, len, @data_type, offsets)
      end
    end

    # Returns a new handle retaining type IDs, optional offsets, and all child arrays.
    def retain : UnionArray
      Handles.collect do |handles|
        ids = handles.add(@type_ids.retain)
        offsets = handles.add(@offsets.try(&.retain))
        children = @children.map { |child| handles.add(child.retain).as(ColumnArray) }
        UnionArray.new(ids, children, @length, @data_type, offsets)
      end
    end

    # Deterministically releases type IDs, optional offsets, all child arrays, and any cached validity bitmap.
    def release : Nil
      @type_ids.release
      @offsets.try(&.release)
      @children.each(&.release)
      release_computed_validity
    end
  end

  # Builder for the type ids, and in dense unions the offsets, of a `UnionArray`.
  # The caller fills the child arrays itself.
  class UnionArrayBuilder
    # Number of rows currently appended.
    getter length : Int32 = 0
    # Backing `MemoryPool` used for allocations.
    getter pool : MemoryPool
    # Union type of the finished array.
    getter data_type : DataType

    @type_ids : TypedBufferBuilder(Int8)
    @offsets : TypedBufferBuilder(Int32)?
    @child_lengths : Array(Int32)
    @member_ids : Array(Int8)

    # Creates a builder for the union type `data_type`.
    def initialize(@data_type : DataType, initial_capacity : Int32 = 64, @pool : MemoryPool = MemoryPool.default)
      ids = @data_type.union_type_ids
      raise TypeError.new("UnionArrayBuilder cannot build #{@data_type}") unless ids && @data_type.union?
      @member_ids = ids
      @child_lengths = Array(Int32).new(ids.size, 0)
      @type_ids = TypedBufferBuilder(Int8).new(initial_capacity, pool: @pool)
      begin
        @offsets = TypedBufferBuilder(Int32).new(initial_capacity, pool: @pool) if @data_type.union_mode.try(&.dense?)
      rescue ex
        @type_ids.release
        raise ex
      end
    end

    # Appends a row of the member with `type_id` and returns the index its value must have in
    # that member's child array. In a dense union that is the next free index of this child, so
    # only this child grows; in a sparse one it is the row index and every child must grow by
    # one element.
    def append(type_id : Int) : Int32
      member = @member_ids.index(type_id) || raise ArgumentError.new("Type id #{type_id} is not a member of #{@data_type}")
      if offsets = @offsets
        # Growing may raise: do that before changing anything, so a failed append can be retried.
        offsets.ensure_capacity(1)
        row = @child_lengths[member]
        @type_ids.append(type_id.to_i8)
        offsets.append(row)
        @child_lengths[member] = row + 1
      else
        row = @length
        @type_ids.append(type_id.to_i8)
      end
      @length += 1
      row
    end

    # Transfers ownership of `children`, one per member, into the new array.
    def finish(children : Array(ColumnArray)) : UnionArray
      if @offsets && children.size == @child_lengths.size
        children.each_with_index do |child, i|
          next if child.length >= @child_lengths[i]
          raise ArgumentError.new("Union child #{i} has #{child.length} rows, #{@child_lengths[i]} were appended")
        end
      end
      length = @length
      @length = 0
      @child_lengths.fill(0)
      Handles.collect do |handles|
        ids = handles.add(@type_ids.finish)
        UnionArray.new(ids, children, length, @data_type, handles.add(@offsets.try(&.finish)))
      end
    end

    # Releases all internal buffers and resets this builder to empty.
    def release : Nil
      @type_ids.release
      @offsets.try(&.release)
      @child_lengths.fill(0)
      @length = 0
    end
  end
end
