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
  #
  # ```
  # pool = Arrow::MemoryPool.new
  # schema = Arrow::Schema.new([
  #   Arrow::Field.new("id", Arrow::DataType.int64, nullable: false),
  #   Arrow::Field.new("score", Arrow::DataType.float64),
  # ])
  # batch = Arrow::RecordBatch.new(schema, [
  #   Arrow::Int64Array.from_values([1_i64, 2_i64], pool: pool),
  #   Arrow::Float64Array.from_nullable([9.5, nil], pool: pool),
  # ] of Arrow::ColumnArray)
  # batch.row_count # => 2
  # batch.release
  # ```
  class RecordBatch
    # Columnar `Schema` describing the names, types, and nullability of `#columns`.
    getter schema : Schema
    # Ordered array of owned `ColumnArray`s matching `#schema`.
    getter columns : Array(ColumnArray)
    # Physical length of every backing column array prior to `#selection` filtering.
    getter physical_row_count : Int32
    # Optional late-materialization `SelectionVector` filtering/permuting physical rows.
    getter selection : SelectionVector?
    # Optional signed `Int8` changelog operation column (e.g. insert/delete/update tags).
    getter ops : Int8Array?

    # Validates `columns` against `schema` (lengths, data types, and non-nullable
    # constraints) and constructs an owning `RecordBatch`.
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
      raise ArgumentError.new("Negative RecordBatch physical_row_count: #{expected_rows}") if expected_rows < 0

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
        if !@schema[idx].nullable? && col.own_null_count > 0
          raise SchemaError.new(
            "Non-nullable column #{@schema[idx].name.inspect} contains #{col.own_null_count} nulls"
          )
        end
      end
      if o = @ops
        unless o.length == expected_rows
          raise SchemaError.new("Changelog ops array has length #{o.length}, expected #{expected_rows}")
        end
      end
      @selection.try { |sel| RecordBatch.check_selection!(sel, expected_rows) }
      @physical_row_count = expected_rows
    end

    # Raises `Arrow::IndexOutOfBoundsError` if any index in `selection` is >= `rows`.
    protected def self.check_selection!(selection : SelectionVector, rows : Int32) : Nil
      if row = selection.first_outside(rows)
        raise IndexOutOfBoundsError.new("Selection index #{row} out of bounds for #{rows} physical rows")
      end
    end

    # Internal fast constructor for already-validated transformations (`retain`,
    # `slice`, `with_selection`) skipping redundant schema & null-count checks.
    protected def initialize(
      *,
      unchecked_schema @schema : Schema,
      @columns : Array(ColumnArray),
      @physical_row_count : Int32,
      @selection : SelectionVector? = nil,
      @ops : Int8Array? = nil,
    )
    end

    # Constructs an empty (0-row) `RecordBatch` conforming to `schema`.
    def self.empty(schema : Schema, pool : MemoryPool = MemoryPool.default) : RecordBatch
      cols = Array(ColumnArray).new(schema.size)
      begin
        schema.each { |field| cols << ColumnArray.empty(field.data_type, pool) }
        new(unchecked_schema: schema, columns: cols, physical_row_count: 0)
      rescue ex
        cols.each(&.release)
        raise ex
      end
    end

    # Returns `true` if this batch carries streaming changelog operation tags (`#ops`).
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

    # Number of columns in this batch.
    def column_count : Int32
      @columns.size
    end

    # Returns `true` if this batch has zero logical rows.
    def empty? : Bool
      row_count == 0
    end

    # Returns `true` if a `SelectionVector` is attached to this batch.
    def filtered? : Bool
      !@selection.nil?
    end

    # Returns the column array at zero-based position `index`.
    def [](index : Int32) : ColumnArray
      if index < 0 || index >= @columns.size
        raise IndexOutOfBoundsError.new("Column index #{index} out of bounds for RecordBatch width #{@columns.size}")
      end
      @columns[index]
    end

    # Returns the column array named `name`, raising `SchemaError` if absent.
    def [](name : String) : ColumnArray
      @columns[@schema.index_of(name)]
    end

    # Zero-copy column projection. Retains only the requested columns (and ops).
    def project(indices : Array(Int32)) : RecordBatch
      target_schema = @schema.project(indices)
      m = indices.size
      n = @columns.size
      src = @columns.to_unsafe
      idx_ptr = indices.to_unsafe
      new_cols = Array(ColumnArray).new(m)
      new_sel : SelectionVector? = nil
      new_ops : Int8Array? = nil
      begin
        k = 0
        while k < m
          i = idx_ptr[k]
          if i < 0 || i >= n
            raise IndexOutOfBoundsError.new("Projection index #{i} out of bounds for RecordBatch width #{n}")
          end
          new_cols << src[i].retain
          k &+= 1
        end
        new_sel = @selection.try(&.retain)
        new_ops = @ops.try(&.retain)
        RecordBatch.new(
          unchecked_schema: target_schema,
          columns: new_cols,
          physical_row_count: @physical_row_count,
          selection: new_sel,
          ops: new_ops
        )
      rescue ex
        new_ops.try(&.release)
        new_sel.try(&.release)
        new_cols.each(&.release)
        raise ex
      end
    end

    # Zero-copy column projection reusing a caller-provided precomputed `Schema`.
    def project_with_schema(indices : Array(Int32), target_schema : Schema) : RecordBatch
      new_cols = Array(ColumnArray).new(indices.size)
      new_sel : SelectionVector? = nil
      new_ops : Int8Array? = nil
      begin
        indices.each do |i|
          if i < 0 || i >= @columns.size
            raise IndexOutOfBoundsError.new("Projection index #{i} out of bounds for RecordBatch width #{@columns.size}")
          end
          new_cols << @columns[i].retain
        end
        new_sel = @selection.try(&.retain)
        new_ops = @ops.try(&.retain)
        RecordBatch.new(target_schema, new_cols, @physical_row_count, new_sel, new_ops)
      rescue ex
        new_ops.try(&.release)
        new_sel.try(&.release)
        new_cols.each(&.release)
        raise ex
      end
    end

    # Zero-copy filter attachment. If this batch already carries a
    # `SelectionVector`, composes `sel` onto it. Raises `IndexOutOfBoundsError` if `sel`
    # refers to rows this batch does not have.
    def with_selection(
      sel : SelectionVector,
      pool : MemoryPool = MemoryPool.default,
    ) : RecordBatch
      new_sel = if existing = @selection
                  existing.compose(sel, pool)
                else
                  RecordBatch.check_selection!(sel, @physical_row_count)
                  sel.retain
                end
      new_cols = Array(ColumnArray).new(@columns.size)
      new_ops : Int8Array? = nil
      begin
        @columns.each { |c| new_cols << c.retain }
        new_ops = @ops.try(&.retain)
        RecordBatch.new(
          unchecked_schema: @schema,
          columns: new_cols,
          physical_row_count: @physical_row_count,
          selection: new_sel,
          ops: new_ops
        )
      rescue ex
        new_ops.try(&.release)
        new_cols.each(&.release)
        new_sel.release
        raise ex
      end
    end

    # Zero-copy logical row slice.
    def slice(offset : Int32, len : Int32) : RecordBatch
      if offset < 0 || len < 0 || offset.to_i64 + len.to_i64 > row_count.to_i64
        raise IndexOutOfBoundsError.new(
          "RecordBatch slice [#{offset}, #{offset.to_i64 + len.to_i64}) out of bounds for row_count #{row_count}"
        )
      end

      n = @columns.size
      src = @columns.to_unsafe
      new_cols = Array(ColumnArray).new(n)
      new_sel : SelectionVector? = nil
      new_ops : Int8Array? = nil
      begin
        if sel = @selection
          i = 0
          while i < n
            new_cols << src[i].retain
            i &+= 1
          end
          new_sel = sel.slice(offset, len)
          new_ops = @ops.try(&.retain)
          RecordBatch.new(
            unchecked_schema: @schema,
            columns: new_cols,
            physical_row_count: @physical_row_count,
            selection: new_sel,
            ops: new_ops
          )
        else
          i = 0
          while i < n
            new_cols << src[i].slice(offset, len)
            i &+= 1
          end
          new_ops = @ops.try(&.slice(offset, len))
          RecordBatch.new(
            unchecked_schema: @schema,
            columns: new_cols,
            physical_row_count: len,
            selection: nil,
            ops: new_ops
          )
        end
      rescue ex
        new_ops.try(&.release)
        new_sel.try(&.release)
        new_cols.each(&.release)
        raise ex
      end
    end

    # Retains a new handle sharing all underlying off-GC buffers.
    def retain : RecordBatch
      new_cols = Array(ColumnArray).new(@columns.size)
      new_sel : SelectionVector? = nil
      new_ops : Int8Array? = nil
      begin
        @columns.each { |c| new_cols << c.retain }
        new_sel = @selection.try(&.retain)
        new_ops = @ops.try(&.retain)
        RecordBatch.new(
          unchecked_schema: @schema,
          columns: new_cols,
          physical_row_count: @physical_row_count,
          selection: new_sel,
          ops: new_ops
        )
      rescue ex
        new_ops.try(&.release)
        new_sel.try(&.release)
        new_cols.each(&.release)
        raise ex
      end
    end

    # Deterministically releases all underlying off-GC buffers.
    def release : Nil
      @columns.each(&.release)
      @selection.try(&.release)
      @ops.try(&.release)
    end

    # Yields this `RecordBatch` to the block and deterministically releases it when the block exits.
    def use(& : RecordBatch -> U) : U forall U
      begin
        yield self
      ensure
        release
      end
    end
  end
end
