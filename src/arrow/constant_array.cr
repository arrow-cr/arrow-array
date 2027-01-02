require "./array"

module Arrow
  # O(1)-memory broadcast array wrapping a single-element `ColumnArray`.
  # Used for literals (e.g., `col("price") * 2.0`) so constant values are never
  # expanded into full N-row buffers unless materialized.
  #
  # ```
  # pool = Arrow::MemoryPool.new
  # scalar = Arrow::Int64Array.from_values([42_i64], pool: pool)
  # const = Arrow::ConstantArray.new(scalar, 100)
  # const.length     # => 100
  # const.null_count # => 0
  # const.release
  # ```
  class ConstantArray < ColumnArray
    # Underlying length-1 `ColumnArray` holding the broadcast scalar value.
    getter value : ColumnArray
    # Number of logical rows represented by this constant array.
    getter length : Int32
    # `nil` if the value is non-null, otherwise an all-null bitmap that is shared process-wide
    # and costs no pool memory (see `ValidityBitmap.all_null`).
    getter validity : ValidityBitmap?

    # Creates a `ConstantArray` broadcasting the single element of `value` across `length` logical rows.
    def initialize(@value : ColumnArray, @length : Int32)
      raise ArgumentError.new("ConstantArray requires a length-1 value array, got #{@value.length}") unless @value.length == 1
      raise ArgumentError.new("Negative ConstantArray length: #{@length}") if @length < 0
      @validity = ValidityBitmap.all_null(@length) if @length > 0 && @value.null?(0)
    end

    # Returns the `DataType` of the underlying `#value` array.
    def data_type : DataType
      @value.data_type
    end

    # Returns `#length` if the broadcast scalar is null, otherwise `0`.
    def null_count : Int32
      @value.null?(0) ? @length : 0
    end

    # Returns `true` if the broadcast scalar is non-null.
    @[AlwaysInline]
    def valid?(index : Int32) : Bool
      @value.valid?(0)
    end

    # Returns `true` if the broadcast scalar is null.
    @[AlwaysInline]
    def null?(index : Int32) : Bool
      @value.null?(0)
    end

    # Returns a zero-copy `ConstantArray` of length `len` sharing the underlying `#value`.
    # Caller is responsible for calling `#release` on the returned array.
    def slice(offset : Int32, len : Int32) : ConstantArray
      if offset < 0 || len < 0 || offset.to_i64 + len.to_i64 > @length.to_i64
        raise IndexOutOfBoundsError.new("Slice [#{offset}, #{offset.to_i64 + len.to_i64}) out of bounds for length #{@length}")
      end
      ConstantArray.new(@value.retain, len)
    end

    # Returns a new handle retaining the underlying `#value` array.
    def retain : ConstantArray
      ConstantArray.new(@value.retain, @length)
    end

    # Deterministically releases the underlying `#value` array and optional synthetic validity bitmap.
    def release : Nil
      @value.release
      @validity.try(&.release)
    end
  end
end
