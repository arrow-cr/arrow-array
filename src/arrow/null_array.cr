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

    getter length : Int32
    # All-null bitmap, `nil` only for an empty column. It is shared process-wide and costs no
    # pool memory (see `ValidityBitmap.all_null`).
    getter validity : ValidityBitmap?

    # Creates an all-null column of `length` rows with zero buffer allocations.
    def initialize(@length : Int32)
      raise ArgumentError.new("Negative NullColumnArray length: #{@length}") if @length < 0
      @validity = ValidityBitmap.all_null(@length) if @length > 0
    end

    def data_type : DataType
      DataType.null
    end

    def null_count : Int32
      @length
    end

    @[AlwaysInline]
    def valid?(index : Int32) : Bool
      false
    end

    @[AlwaysInline]
    def null?(index : Int32) : Bool
      true
    end

    @[AlwaysInline]
    def unsafe_fetch(index : Int) : Nil
      nil
    end

    def to_a : Array(Nil)
      Array(Nil).new(@length, nil)
    end

    def slice(offset : Int32, len : Int32) : NullColumnArray
      if offset < 0 || len < 0 || offset.to_i64 + len.to_i64 > @length.to_i64
        raise IndexOutOfBoundsError.new(
          "NullColumnArray slice [#{offset}, #{offset.to_i64 + len.to_i64}) out of bounds for length #{@length}"
        )
      end
      NullColumnArray.new(len)
    end

    def retain : NullColumnArray
      NullColumnArray.new(@length)
    end

    def release : Nil
      @validity.try(&.release)
    end
  end
end
