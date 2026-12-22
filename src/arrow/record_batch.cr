require "./array"
require "./primitive_array"
require "./selection_vector"

module Arrow
  # A columnar batch of equal-length arrays sharing a `Schema`, with optional
  # late-materialization `SelectionVector` and optional streaming changelog
  # operation tags (`ops : Int8Array?`, signed Int8 row operation codes).
  #
  # Ownership:
  # A `RecordBatch` owns its column handles, optional selection handle, and
  # optional changelog `ops` handle. Call `#release` when an operator is done
  # with a batch to return off-GC buffers immediately to the `MemoryPool`.
  class RecordBatch
    getter schema : Schema
    getter columns : Array(ColumnArray)
    getter physical_row_count : Int32
    getter selection : SelectionVector?
    getter ops : Int8Array?

    def initialize(
      @schema : Schema,
      @columns : Array(ColumnArray),
      physical_row_count : Int32? = nil,
      @selection : SelectionVector? = nil,
      @ops : Int8Array? = nil,
    )
      unless @schema.size == @columns.size
        raise SchemaError.new("Schema has #{@schema.size} fields, got #{@columns.size} columns")
      end

      expected_rows = physical_row_count || (@columns.empty? ? 0 : @columns[0].length)
      @columns.each_with_index do |col, idx|
        unless col.length == expected_rows
          raise SchemaError.new(
            "Column #{@schema[idx].name.inspect} has length #{col.length}, expected #{expected_rows}"
          )
        end
        unless col.data_type == @schema[idx].data_type
          raise TypeError.new(
            "Column #{@schema[idx].name.inspect} has type #{col.data_type}, schema declares #{@schema[idx].data_type}"
          )
        end
        if !@schema[idx].nullable? && col.null_count > 0
          raise SchemaError.new(
            "Non-nullable column #{@schema[idx].name.inspect} contains #{col.null_count} nulls"
          )
        end
      end
      if o = @ops
        unless o.length == expected_rows
          raise SchemaError.new("Changelog ops array has length #{o.length}, expected #{expected_rows}")
        end
      end
      @physical_row_count = expected_rows
    end

    def changelog? : Bool
      !@ops.nil?
    end

    # Logical row count (respects `SelectionVector` when present).
    def row_count : Int32
      if sel = @selection
        sel.length
      else
        @physical_row_count
      end
    end

    def column_count : Int32
      @columns.size
    end

    def empty? : Bool
      row_count == 0
    end

    def filtered? : Bool
      !@selection.nil?
    end

    def [](index : Int32) : ColumnArray
      @columns[index]
    end

    def [](name : String) : ColumnArray
      @columns[@schema.index_of(name)]
    end

    # Zero-copy column projection. Retains only the requested columns (and ops).
    def project(indices : Array(Int32)) : RecordBatch
      project_with_schema(indices, @schema.project(indices))
    end

    # Zero-copy column projection reusing a caller-provided precomputed `Schema`.
    def project_with_schema(indices : Array(Int32), target_schema : Schema) : RecordBatch
      new_cols = Array(ColumnArray).new(indices.size)
      indices.each { |i| new_cols << @columns[i].retain }
      RecordBatch.new(target_schema, new_cols, @physical_row_count, @selection.try(&.retain), @ops.try(&.retain))
    end

    # Zero-copy filter attachment. If this batch already carries a
    # `SelectionVector`, composes `sel` onto it.
    def with_selection(
      sel : SelectionVector,
      pool : MemoryPool = MemoryPool.default,
    ) : RecordBatch
      new_sel = if existing = @selection
                  existing.compose(sel, pool)
                else
                  sel.retain
                end
      RecordBatch.new(@schema, @columns.map(&.retain), @physical_row_count, new_sel, @ops.try(&.retain))
    end

    # Zero-copy logical row slice.
    def slice(offset : Int32, len : Int32) : RecordBatch
      if offset < 0 || len < 0 || offset + len > row_count
        raise IndexOutOfBoundsError.new("RecordBatch slice [#{offset}, #{offset + len}) out of bounds for row_count #{row_count}")
      end

      if sel = @selection
        RecordBatch.new(@schema, @columns.map(&.retain), @physical_row_count, sel.slice(offset, len), @ops.try(&.retain))
      else
        RecordBatch.new(@schema, @columns.map(&.slice(offset, len)), len, nil, @ops.try(&.slice(offset, len)))
      end
    end

    # Retains a new handle sharing all underlying off-GC buffers.
    def retain : RecordBatch
      RecordBatch.new(@schema, @columns.map(&.retain), @physical_row_count, @selection.try(&.retain), @ops.try(&.retain))
    end

    # Deterministically releases all underlying off-GC buffers.
    def release : Nil
      @columns.each(&.release)
      @selection.try(&.release)
      @ops.try(&.release)
    end
  end
end
