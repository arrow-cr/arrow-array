require "./primitive_array"
require "./selection_vector"
require "./union_array"

module Arrow
  # Run-end encoded column (`RunEndEncoded<R, T>`): value `k` repeats up to, not including,
  # the logical row stored at `k` in `#run_ends`.
  #
  # Arrow gives this layout no validity bitmap; rows are null where the run's value is, which
  # is what `#null?`, `#null_count`, and `#validity` report. Random access takes a binary
  # search; prefer `#each_run`, or expand the array by taking `#value_indices` from `#values`.
  #
  # ```
  # builder = Arrow::RunEndEncodedArrayBuilder.new
  # builder.append_run(3)
  # builder.append_run(2)
  # runs = builder.finish(Arrow::Utf8ViewArray.from_values(["a", "b"]))
  # runs.length            # => 5
  # runs.physical_index(3) # => 1
  # runs.release
  # ```
  class RunEndEncodedArray < ColumnArray
    include ComputedValidity

    # Logical `DataType::RunEndEncoded` descriptor for this array.
    getter data_type : DataType
    # Exclusive end of every run, counted from the start of the unsliced array: an
    # `Int16Array`, `Int32Array`, or `Int64Array`. `#run_end` reads them uniformly.
    getter run_ends : ColumnArray
    # One value per run.
    getter values : ColumnArray
    # Logical index of this array's first row (non-zero after `#slice`).
    getter offset : Int32
    # Number of logical rows in this run-end encoded array.
    getter length : Int32

    # Buffer of `#run_ends` and the byte width of its elements.
    @run_end_values : AlignedBuffer
    @run_end_width : Int32

    # Takes ownership of `run_ends` (an `Int16`, `Int32`, or `Int64` array) and `values`.
    # Call `#validate!` to check that all run ends increase.
    def initialize(@run_ends : ColumnArray, @values : ColumnArray, @length : Int32, @offset : Int32 = 0, data_type : DataType? = nil)
      @run_end_values, @run_end_width = case ends = @run_ends
                                        when Int16Array then {ends.values, 2}
                                        when Int32Array then {ends.values, 4}
                                        when Int64Array then {ends.values, 8}
                                        else
                                          raise TypeError.new("Run ends must be an Int16, Int32, or Int64 array, got #{ends.data_type}")
                                        end
      @data_type = data_type || DataType.run_end_encoded(@values.data_type, @run_ends.data_type)
      raise TypeError.new("RunEndEncodedArray cannot have type #{@data_type}") unless @data_type.run_end_encoded?
      if @length < 0 || @offset < 0
        raise ArgumentError.new("Negative RunEndEncodedArray length #{@length} or offset #{@offset}")
      end
      if @values.length < @run_ends.length
        raise ValidationError.new("#{@run_ends.length} runs have only #{@values.length} values")
      end
      covered = @run_ends.empty? ? 0_i64 : run_end(@run_ends.length - 1)
      if covered < @offset.to_i64 + @length
        raise ValidationError.new("Runs end at row #{covered}, before #{@offset.to_i64 + @length}")
      end
    end

    # Exclusive end of run `run`, counted from the start of the unsliced array. Unchecked.
    @[AlwaysInline]
    def run_end(run : Int32) : Int64
      case @run_end_width
      when 2 then @run_end_values.as_ptr(Int16)[run].to_i64
      when 4 then @run_end_values.as_ptr(Int32)[run].to_i64
      else        @run_end_values.as_ptr(Int64)[run]
      end
    end

    # Index in `#values` of the value of row `i`, found by binary search.
    def physical_index(i : Int32) : Int32
      check_index!(i)
      find_run(@offset.to_i64 + i)
    end

    # Binary-searches `#run_ends` for the physical run index containing physical `row`.
    private def find_run(row : Int64) : Int32
      # The constructor made sure that the last run ends after `row`.
      low = 0
      high = @run_ends.length - 1
      while low < high
        middle = low + (high - low) // 2
        if run_end(middle) > row
          high = middle
        else
          low = middle + 1
        end
      end
      low
    end

    # Yields each run overlapping this array: its first row, its number of rows, and the
    # index of its value in `#values`. The rows cover `0...length` in order.
    def each_run(& : Int32, Int32, Int32 ->) : Nil
      return if @length == 0
      run = find_run(@offset.to_i64)
      row = 0
      while row < @length
        raise ValidationError.new("Runs end before row #{row}") if run >= @run_ends.length
        stop = Math.min(run_end(run) - @offset, @length.to_i64)
        raise ValidationError.new("Run ends do not increase at run #{run}") if stop <= row
        yield row, stop.to_i32 - row, run
        row = stop.to_i32
        run += 1
      end
    end

    # Returns, for every row, the index of its value in `#values`: taking those expands the
    # array. The caller owns the result.
    def value_indices(pool : MemoryPool = MemoryPool.default) : SelectionVector
      indices = AlignedBuffer.allocate(@length.to_i64 * sizeof(UInt32), pool: pool)
      begin
        target = indices.as_ptr(UInt32)
        each_run { |row, count, run| Slice.new(target + row, count).fill(run.to_u32) }
        SelectionVector.new(indices, @length)
      rescue ex
        indices.release
        raise ex
      end
    end

    # Returns `true` if the run covering logical row `index` holds a null value.
    def null?(index : Int32) : Bool
      @values.null?(physical_index(index))
    end

    # Returns `true` if the run covering logical row `index` holds a non-null value.
    def valid?(index : Int32) : Bool
      !null?(index)
    end

    # Computes a logical validity bitmap by expanding null runs from `#values`.
    private def compute_validity : ValidityBitmap?
      return nil if @values.null_count == 0
      builder = ValidityBitmapBuilder.new(@length, pool: @run_end_values.pool)
      begin
        each_run do |_, count, run|
          @values.null?(run) ? builder.append_null_run(count) : builder.append_valid_run(count)
        end
        builder.finish
      rescue ex
        builder.release
        raise ex
      end
    end

    # Returns a zero-copy slice of `len` logical rows starting at `offset`.
    # Caller is responsible for calling `#release` on the returned array.
    def slice(offset : Int32, len : Int32) : RunEndEncodedArray
      check_slice!(offset, len)
      new_offset = @offset.to_i64 + offset
      raise OverflowError.new("RunEndEncodedArray offset #{new_offset} exceeds Int32::MAX") if new_offset > Int32::MAX
      share(new_offset.to_i32, len)
    end

    # Returns a new handle retaining `#run_ends` and `#values`.
    def retain : RunEndEncodedArray
      share(@offset, @length)
    end

    # Retains `#run_ends` and `#values` to create a shared handle with the given `offset` and `length`.
    private def share(offset : Int32, length : Int32) : RunEndEncodedArray
      Handles.collect do |handles|
        run_ends = handles.add(@run_ends.retain)
        RunEndEncodedArray.new(run_ends, handles.add(@values.retain), length, offset, @data_type)
      end
    end

    # Deterministically releases `#run_ends`, `#values`, and any cached computed validity bitmap.
    def release : Nil
      @run_ends.release
      @values.release
      release_computed_validity
    end
  end

  # Builder for the run ends of a `RunEndEncodedArray`. The caller appends one element to
  # its own values builder per run.
  class RunEndEncodedArrayBuilder
    # Number of logical rows currently appended.
    getter length : Int32 = 0
    # Backing `MemoryPool` used for allocations.
    getter pool : MemoryPool

    @run_ends : PrimitiveArrayBuilder(Int16) | PrimitiveArrayBuilder(Int32) | PrimitiveArrayBuilder(Int64)

    # Creates a builder storing run ends as `run_end_type` (`Int16`, `Int32`, or `Int64`).
    def initialize(run_end_type : DataType = DataType.int32, initial_capacity : Int32 = 64, @pool : MemoryPool = MemoryPool.default)
      @run_ends = case run_end_type.kind
                  when .int16? then PrimitiveArrayBuilder(Int16).new(initial_capacity, @pool)
                  when .int32? then PrimitiveArrayBuilder(Int32).new(initial_capacity, @pool)
                  when .int64? then PrimitiveArrayBuilder(Int64).new(initial_capacity, @pool)
                  else              raise TypeError.new("Run ends must be Int16, Int32, or Int64, got #{run_end_type}")
                  end
    end

    # Number of runs currently appended.
    def run_count : Int32
      @run_ends.length
    end

    # Appends a run of `count` rows (at least one). Raises `OverflowError` when the run end
    # type cannot hold the new length.
    def append_run(count : Int32) : Nil
      raise ArgumentError.new("Run length must be positive, got #{count}") if count <= 0
      stop = @length + count
      case ends = @run_ends
      in PrimitiveArrayBuilder(Int16) then ends.append(stop.to_i16)
      in PrimitiveArrayBuilder(Int32) then ends.append(stop)
      in PrimitiveArrayBuilder(Int64) then ends.append(stop.to_i64)
      end
      @length = stop
    end

    # Transfers ownership of `values`, one element per run, into the new array.
    def finish(values : ColumnArray, data_type : DataType? = nil) : RunEndEncodedArray
      raise ArgumentError.new("#{run_count} runs need as many values, got #{values.length}") if values.length != run_count
      length = @length
      @length = 0
      Handles.collect do |handles|
        RunEndEncodedArray.new(handles.add(@run_ends.finish), values, length, 0, data_type)
      end
    end

    # Releases the run end buffer and resets this builder to empty.
    def release : Nil
      @run_ends.release
      @length = 0
    end
  end
end
