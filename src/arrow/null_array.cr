require "./array"

module Arrow
  # Arrow-compatible `Null` column (`DataType.null`) with zero off-GC buffer allocations.
  #
  # ```
  # col = Arrow::NullColumnArray.new(3)
  # col.null_count # => 3
  # col.to_a       # => [nil, nil, nil]
  # ```
  class NullColumnArray < ColumnArray
    include ArrayElements(Nil)

    # Number of logical null rows in this array.
    getter length : Int32
    # All-null bitmap, `nil` only for an empty column. It is shared process-wide and costs no
    # pool memory (see `ValidityBitmap.all_null`).
    getter validity : ValidityBitmap?

    # Creates an all-null column of `length` rows with zero buffer allocations.
    def initialize(@length : Int32)
      raise ArgumentError.new("Negative NullColumnArray length: #{@length}") if @length < 0
      @validity = ValidityBitmap.all_null(@length) if @length > 0
    end

    # Returns `Arrow::DataType.null`.
    def data_type : DataType
      DataType.null
    end

    # Returns `#length` (every element in a `NullColumnArray` is null).
    def null_count : Int32
      @length
    end

    # Always returns `false`.
    @[AlwaysInline]
    def valid?(index : Int32) : Bool
      false
    end

    # Always returns `true`.
    @[AlwaysInline]
    def null?(index : Int32) : Bool
      true
    end

    # Always returns `nil`.
    @[AlwaysInline]
    def unsafe_fetch(index : Int) : Nil
      nil
    end

    # Materializes an `Array(Nil)` of length `#length`.
    def to_a : Array(Nil)
      Array(Nil).new(@length, nil)
    end

    # Returns a new `NullColumnArray` of length `len` after validating slice bounds.
    def slice(offset : Int32, len : Int32) : NullColumnArray
      if offset < 0 || len < 0 || offset.to_i64 + len.to_i64 > @length.to_i64
        raise IndexOutOfBoundsError.new(
          "NullColumnArray slice [#{offset}, #{offset.to_i64 + len.to_i64}) out of bounds for length #{@length}"
        )
      end
      NullColumnArray.new(len)
    end

    # Returns a new `NullColumnArray` of the same `#length`.
    def retain : NullColumnArray
      NullColumnArray.new(@length)
    end

    # Releases the optional shared all-null validity bitmap handle.
    def release : Nil
      @validity.try(&.release)
    end
  end
end
