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

    @[AlwaysInline]
    def size : Int32
      length
    end

    @[AlwaysInline]
    def [](index : Int) : T
      fetch(index) { raise IndexOutOfBoundsError.new("Index #{index} out of bounds for length #{length}") }
    end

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
    # Returns the optional null-validity bitmap (`nil` means all elements are valid).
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
    when .int32?, .date32?
      PrimitiveArray(Int32).new(AlignedBuffer.allocate(0_i64, pool: pool, zero: true), 0, nil, dt)
    when .int64?, .timestamp?, .duration?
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
        entries = StructArray.new([dt.map_key_name, dt.map_value_name], [keys, vals] of ColumnArray, 0)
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
