module Arrow
  # Shared `Indexable(T)` mixin for flat columnar arrays and `SelectionVector`.
  #
  # Provides Crystal `Indexable` / `Enumerable` ergonomics (`each`, `map`,
  # `compact_map`, `[]?`, negative indices, `Int64` indices, etc.) while
  # preserving `Arrow::IndexOutOfBoundsError` on out-of-bounds `[]` access and
  # reference-identity `#hash` (so hashing a released off-GC array never
  # dereferences freed memory).
  module ArrayElements(T)
    include Indexable(T)

    # Returns the number of elements in this collection (delegates to `#length`).
    @[AlwaysInline]
    def size : Int32
      length
    end

    # Returns the element at `index`, supporting negative indices.
    # Raises `Arrow::IndexOutOfBoundsError` if `index` is out of bounds.
    @[AlwaysInline]
    def [](index : Int) : T
      fetch(index) { raise IndexOutOfBoundsError.new("Index #{index} out of bounds for length #{length}") }
    end

    # Hashes this collection by object identity rather than element contents so
    # hashing a released off-GC array never dereferences freed memory.
    def hash(hasher)
      hasher.reference(self)
    end
  end

  # Base type for all off-GC columnar arrays.
  #
  # Subclasses own zero or more `AlignedBuffer`s and an optional
  # `ValidityBitmap`. Callers in streaming operators should call `#release`
  # when done with an array so buffers recycle immediately into `MemoryPool`.
  #
  # ```
  # pool = Arrow::MemoryPool.new
  # col = Arrow::Int64Array.from_nullable([10_i64, nil, 30_i64], pool: pool)
  # col.length     # => 3
  # col.null_count # => 1
  # col.release
  # ```
  abstract class ColumnArray
    # Returns the logical `Arrow::DataType` of this array.
    abstract def data_type : DataType
    # Returns the number of logical elements in this array.
    abstract def length : Int32
    # Returns the optional null-validity bitmap. `nil` means that no element is null, for every
    # array type: those without a bitmap of their own (null, constant, union, and run-end
    # encoded arrays) provide a synthetic or computed one if they contain nulls.
    #
    # The bitmap belongs to the array: `#retain` it to keep it longer. (The nulls a
    # `DictionaryArray` has inside its dictionary are not included; look at `values` for those.)
    abstract def validity : ValidityBitmap?

    # Alias for `#length`.
    def size : Int32
      length
    end

    # Returns `true` if this array contains zero elements.
    def empty? : Bool
      length == 0
    end

    # Returns the number of null elements in this array.
    def null_count : Int32
      if v = validity
        v.null_count
      else
        0
      end
    end

    # Returns the number of nulls that this array itself marks. Unions and run-end encoded
    # arrays never mark any: their `#null_count` is that of their children. A column or child
    # whose `Field` is not nullable must have none.
    def own_null_count : Int32
      data_type.union? || data_type.run_end_encoded? ? 0 : null_count
    end

    # Returns `true` if the element at `index` is non-null.
    @[AlwaysInline]
    def valid?(index : Int32) : Bool
      if v = validity
        v.valid?(index)
      else
        true
      end
    end

    # Returns `true` if the element at `index` is null.
    @[AlwaysInline]
    def null?(index : Int32) : Bool
      !valid?(index)
    end

    # Zero-copy logical slice sharing the underlying off-GC buffers.
    abstract def slice(offset : Int32, len : Int32) : ColumnArray

    # Returns a new handle sharing the underlying buffers (increments refcount).
    abstract def retain : ColumnArray

    # Deterministically releases all underlying off-GC buffers.
    abstract def release : Nil

    # Yields this column array to the block and deterministically releases it when the block exits.
    def use(& : self -> U) : U forall U
      begin
        yield self
      ensure
        release
      end
    end

    # Raises `Arrow::ReleasedError` if this array has been released.
    #
    # Reading a released array does the same. Kernels ask first, before they
    # allocate anything for a result.
    def ensure_readable : Nil
      # The bitmap of these two is computed on demand.
      validity.try(&.buffer.data_ptr) unless data_type.union? || data_type.run_end_encoded?
      case array = self.as(ColumnArray)
      when PrimitiveArray       then array.values.data_ptr
      when Decimal128Array      then array.values.data_ptr
      when IntervalArray        then array.values.data_ptr
      when FixedSizeBinaryArray then array.values.data_ptr
      when BooleanArray         then array.values.buffer.data_ptr
      when Utf8ViewArray        then array.views.data_ptr
      when BinaryViewArray      then array.views.data_ptr
      when ListArray            then array.offsets.data_ptr
      when ListViewArray        then array.offsets.data_ptr
      when MapArray             then array.offsets.data_ptr
      when UnionArray           then array.type_ids.data_ptr
      when DictionaryArray      then array.keys.values.data_ptr
      when RunEndEncodedArray   then array.run_ends.ensure_readable
      when ConstantArray        then array.value.ensure_readable
      when FixedSizeListArray   then array.values.ensure_readable
      when StructArray          then array.children.each(&.ensure_readable)
      end
    end

    # Raises `Arrow::IndexOutOfBoundsError` unless `0 <= index < length`.
    protected def check_index!(index : Int32) : Nil
      return if 0 <= index < length
      raise IndexOutOfBoundsError.new("Index #{index} out of bounds for length #{length}")
    end

    # Raises `Arrow::IndexOutOfBoundsError` unless `[offset, offset + len)` lies
    # within `0...length`.
    protected def check_slice!(offset : Int32, len : Int32) : Nil
      return if offset >= 0 && len >= 0 && offset.to_i64 + len <= length
      raise IndexOutOfBoundsError.new("Slice [#{offset}, #{offset.to_i64 + len}) out of bounds for length #{length}")
    end

    # Constructs an empty (length 0) `ColumnArray` for any `Arrow::DataType`.
    def self.empty(dt : DataType, pool : MemoryPool = MemoryPool.default) : ColumnArray
      Arrow.empty_array(dt, pool)
    end
  end

  # Constructs an empty (length 0) `ColumnArray` for any `Arrow::DataType`.
  def self.empty_array(dt : DataType, pool : MemoryPool = MemoryPool.default) : ColumnArray
    case dt.kind
    when .null?
      NullColumnArray.new(0)
    when .boolean?
      BooleanArray.new(ValidityBitmap.new(AlignedBuffer.allocate(0_i64, pool: pool, zero: true), 0, 0), nil, 0)
    when .int8?
      PrimitiveArray(Int8).new(AlignedBuffer.allocate(0_i64, pool: pool, zero: true), 0, nil, dt)
    when .int16?
      PrimitiveArray(Int16).new(AlignedBuffer.allocate(0_i64, pool: pool, zero: true), 0, nil, dt)
    when .int32?, .date32?, .time32?, .decimal32?
      PrimitiveArray(Int32).new(AlignedBuffer.allocate(0_i64, pool: pool, zero: true), 0, nil, dt)
    when .int64?, .timestamp?, .duration?, .date64?, .time64?, .decimal64?
      PrimitiveArray(Int64).new(AlignedBuffer.allocate(0_i64, pool: pool, zero: true), 0, nil, dt)
    when .uint8?
      PrimitiveArray(UInt8).new(AlignedBuffer.allocate(0_i64, pool: pool, zero: true), 0, nil, dt)
    when .uint16?
      PrimitiveArray(UInt16).new(AlignedBuffer.allocate(0_i64, pool: pool, zero: true), 0, nil, dt)
    when .uint32?
      PrimitiveArray(UInt32).new(AlignedBuffer.allocate(0_i64, pool: pool, zero: true), 0, nil, dt)
    when .uint64?
      PrimitiveArray(UInt64).new(AlignedBuffer.allocate(0_i64, pool: pool, zero: true), 0, nil, dt)
    when .float32?
      PrimitiveArray(Float32).new(AlignedBuffer.allocate(0_i64, pool: pool, zero: true), 0, nil, dt)
    when .float16?
      PrimitiveArray(Float16).new(AlignedBuffer.allocate(0_i64, pool: pool), 0, nil, dt)
    when .decimal256?
      PrimitiveArray(Int256).new(AlignedBuffer.allocate(0_i64, pool: pool), 0, nil, dt)
    when .fixed_size_binary?
      FixedSizeBinaryArray.new(AlignedBuffer.allocate(0_i64, pool: pool), 0, nil, dt)
    when .fixed_size_list?
      Handles.collect do |handles|
        FixedSizeListArray.new(handles.add(empty_array(dt.list_element_type, pool)), dt.fixed_list_size, 0, nil, dt)
      end
    when .list_view?
      Handles.collect do |handles|
        values = handles.add(empty_array(dt.list_element_type, pool))
        ListViewArray.new(AlignedBuffer.allocate(0_i64, pool: pool), AlignedBuffer.allocate(0_i64, pool: pool), values, 0, nil, dt)
      end
    when .union?
      Handles.collect do |handles|
        children = (dt.child_types || [] of DataType).map { |type| handles.add(empty_array(type, pool)).as(ColumnArray) }
        offsets = dt.union_mode.try(&.dense?) ? AlignedBuffer.allocate(0_i64, pool: pool) : nil
        UnionArray.new(AlignedBuffer.allocate(0_i64, pool: pool), children, 0, dt, offsets)
      end
    when .run_end_encoded?
      Handles.collect do |handles|
        run_ends = handles.add(empty_array(dt.run_end_type, pool))
        RunEndEncodedArray.new(run_ends, handles.add(empty_array(dt.run_value_type, pool)), 0, 0, dt)
      end
    when .float64?
      PrimitiveArray(Float64).new(AlignedBuffer.allocate(0_i64, pool: pool, zero: true), 0, nil, dt)
    when .utf8_view?
      Utf8ViewArray.new(AlignedBuffer.allocate(0_i64, pool: pool, zero: true), [] of AlignedBuffer, 0, nil)
    when .binary_view?
      BinaryViewArray.new(AlignedBuffer.allocate(0_i64, pool: pool, zero: true), [] of AlignedBuffer, 0, nil)
    when .decimal128?
      Decimal128Array.new(AlignedBuffer.allocate(0_i64, pool: pool, zero: true), 0, nil, dt)
    when .interval?
      IntervalArray.new(AlignedBuffer.allocate(0_i64, pool: pool, zero: true), 0, nil, dt)
    when .list?
      offsets = AlignedBuffer.allocate(sizeof(Int32).to_i64, pool: pool, zero: true)
      list_values : ColumnArray? = nil
      begin
        list_values = empty_array(dt.list_element_type, pool)
        ListArray.new(offsets, list_values, 0, nil, 0, dt)
      rescue ex
        list_values.try(&.release)
        offsets.release
        raise ex
      end
    when .struct?
      fields = dt.struct_fields
      names = Array(String).new(fields.size) { |i| fields[i][0] }
      children = Array(ColumnArray).new(fields.size)
      begin
        fields.each { |(_, child_dt)| children << empty_array(child_dt, pool) }
        StructArray.new(names, children, 0, nil, dt)
      rescue ex
        children.each(&.release)
        raise ex
      end
    when .map?
      offsets = AlignedBuffer.allocate(sizeof(Int32).to_i64, pool: pool, zero: true)
      keys : ColumnArray? = nil
      vals : ColumnArray? = nil
      entries : StructArray? = nil
      begin
        keys = empty_array(dt.map_key_type, pool)
        vals = empty_array(dt.map_value_type, pool)
        entries = StructArray.new(
          [dt.map_key_name, dt.map_value_name], [keys, vals] of ColumnArray, 0, nil,
          DataType.struct_type(dt.child_fields || [] of Field)
        )
        keys = nil
        vals = nil
        MapArray.new(offsets, entries, 0, nil, 0, dt)
      rescue ex
        entries.try(&.release)
        keys.try(&.release)
        vals.try(&.release)
        offsets.release
        raise ex
      end
    when .dictionary?
      keys_buf = AlignedBuffer.allocate(0_i64, pool: pool, zero: true)
      keys = Int32Array.new(keys_buf, 0, nil)
      dict_values : ColumnArray? = nil
      begin
        dict_values = empty_array(dt.dict_value_type, pool)
        DictionaryArray.new(keys, dict_values, nil, dt)
      rescue ex
        dict_values.try(&.release)
        keys.release
        raise ex
      end
    else
      raise UnsupportedError.new("Arrow.empty_array not implemented for #{dt}")
    end
  end
end
