require "./array_equality"
require "./dictionary_encoder"

module Arrow
  abstract class ColumnArray
    # Checks everything about this array and its children that reading it relies on, and
    # raises `ValidationError` at the first violation. Constructors only make O(1) checks, so
    # code that builds arrays from untrusted bytes should call this before handing them out;
    # afterwards no accessor or kernel can read outside the buffers.
    #
    # Checked are null counts against their bitmaps, list offsets (in range and never
    # decreasing), list view ranges, string and binary views (inside their data buffer,
    # matching prefix, zero padding), dictionary keys, union type ids and offsets, run ends,
    # and that child arrays have the types `#data_type` declares. What null rows hold does
    # not matter, except for offsets. Costs one pass over that metadata, not over plain values.
    #
    # With `values: true` it also makes sure that values are what the type promises: UTF-8
    # strings, decimals within their precision, times within a day, `Date64` on whole days, and
    # no nulls in children declared non-nullable. Violations of those are wrong data but safe to read.
    def validate!(values : Bool = false) : Nil
      validity.try(&.validate!)
    end

    # Raises `ValidationError` prefixed with this array's data type.
    protected def invalid!(message : String) : NoReturn
      raise ValidationError.new("#{data_type} array: #{message}")
    end

    # Yields the index of every non-null row.
    protected def each_valid_index(& : Int32 ->) : Nil
      bitmap = validity
      i = 0
      while i < length
        yield i if bitmap.nil? || bitmap.valid?(i)
        i &+= 1
      end
    end

    # Verifies that `child` matches the layout declared at `index` in `#data_type`
    # and recursively validates `child`.
    protected def validate_child!(child : ColumnArray, index : Int32, values : Bool) : Nil
      declared = data_type.child_types.try(&.[index]?)
      unless declared && declared.same_layout?(child.data_type)
        invalid!("child #{index} has type #{child.data_type}")
      end
      child.validate!(values)
    end

    # Returns `true` unless the child field at `index` is explicitly declared non-nullable.
    protected def child_nullable?(index : Int32) : Bool
      data_type.child_fields.try(&.[index]?).try(&.nullable?) != false
    end
  end

  class PrimitiveArray(T)
    # Validates the validity bitmap, storage width against `#data_type`, and
    # (when `values` is `true`) logical value bounds for time, date64, and decimal types.
    def validate!(values : Bool = false) : Nil
      super
      expected = data_type.primitive_byte_width
      invalid!("stored as #{T}") if expected != sizeof(T) || data_type.interval? || data_type.decimal128?
      validate_values! if values
    end

    # Checks logical value constraints for time, date64, and decimal primitive arrays.
    private def validate_values! : Nil
      {% if T == Int32 || T == Int64 %}
        case data_type.kind
        when .time32?, .time64?
          per_day = 86_400_i64 * {1_i64, 1_000_i64, 1_000_000_i64, 1_000_000_000_i64}[(data_type.time_unit || TimeUnit::Second).value]
          each_valid_index do |i|
            value = raw_value(i)
            invalid!("time #{value} at row #{i} is not within a day") unless 0 <= value < per_day
          end
        when .date64?
          each_valid_index do |i|
            invalid!("date #{raw_value(i)} at row #{i} is not a whole day") unless raw_value(i).remainder(86_400_000) == 0
          end
        when .decimal32?, .decimal64?
          limit = {{T}}.new(10) ** data_type.decimal_precision
          each_valid_index do |i|
            invalid!("value #{raw_value(i)} at row #{i} exceeds the precision") unless -limit < raw_value(i) < limit
          end
        end
      {% elsif T == Int256 %}
        limit = Int256.pow10(data_type.decimal_precision)
        lowest = -limit
        each_valid_index do |i|
          invalid!("value #{raw_value(i)} at row #{i} exceeds the precision") unless lowest < raw_value(i) < limit
        end
      {% end %}
    end
  end

  class Decimal128Array
    # Validates the validity bitmap and, when `values` is `true`, verifies that every
    # non-null unscaled value fits within `#precision` decimal digits.
    def validate!(values : Bool = false) : Nil
      super
      return unless values
      limit = POW10_U128[precision].to_i128
      each_valid_index do |i|
        invalid!("value #{raw_value(i)} at row #{i} exceeds the precision") unless -limit < raw_value(i) < limit
      end
    end
  end

  {% for name in %w(Utf8ViewArray BinaryViewArray) %}
    class {{name.id}}
      # Validates the validity bitmap, every non-null view slot against its data
      # buffers (bounds, prefix, zero padding), and (when `values` is `true` for
      # UTF-8 arrays) UTF-8 validity.
      def validate!(values : Bool = false) : Nil
        super
        check_utf8 = values && data_type.string?
        each_valid_index do |i|
          problem = StringView.problem(views_ptr + i, @data_buffers)
          invalid!("view at row #{i} #{problem}") if problem
          invalid!("row #{i} is not valid UTF-8") if check_utf8 && !Unicode.valid?(raw_bytes(i))
        end
      ensure
        Arrow.keep_alive(self)
      end
    end
  {% end %}

  {% for name in %w(ListArray MapArray) %}
    class {{name.id}}
      # Validates the validity bitmap, child array types and nullability, and
      # verifies that offsets are in range and monotonically non-decreasing.
      def validate!(values : Bool = false) : Nil
        super
        {% if name == "ListArray" %}
          child = @values
          validate_child!(child, 0, values)
          invalid!("null in non-nullable elements") if values && !child_nullable?(0) && child.own_null_count > 0
        {% else %}
          child = @entries
          child.validity.try(&.validate!)
          2.times { |i| validate_child!(child.child(i), i, values) }
          if values
            invalid!("null entry or key") if child.null_count > 0 || child.child(0).own_null_count > 0
            invalid!("null in non-nullable values") if !child_nullable?(1) && child.child(1).own_null_count > 0
          end
        {% end %}
        Offsets.check_ends(offsets_ptr, @length, child.length, "{{name.id}}")
        Offsets.check_order(offsets_ptr, @length, "{{name.id}}")
      ensure
        Arrow.keep_alive(self)
      end
    end
  {% end %}

  class FixedSizeListArray
    # Validates the validity bitmap, child values array, and (when `values` is `true`)
    # non-nullability of elements within non-null list rows.
    def validate!(values : Bool = false) : Nil
      super
      validate_child!(@values, 0, values)
      return if !values || child_nullable?(0) || @values.own_null_count == 0
      each_valid_index do |i|
        @list_size.times { |k| invalid!("null in non-nullable elements of row #{i}") if @values.null?(i * @list_size + k) }
      end
    end
  end

  class ListViewArray
    # Validates the validity bitmap, child values array, per-row offset/size ranges,
    # and (when `values` is `true`) non-nullability of elements within non-null rows.
    def validate!(values : Bool = false) : Nil
      super
      validate_child!(@values, 0, values)
      @length.times { |i| value_range(i) }
      return if !values || child_nullable?(0) || @values.own_null_count == 0
      each_valid_index do |i|
        from, to = value_range(i)
        (from...to).each { |k| invalid!("null in non-nullable elements of row #{i}") if @values.null?(k) }
      end
    end
  end

  class StructArray
    # Validates the validity bitmap, child count and types, each child array, and
    # (when `values` is `true`) non-nullability of non-nullable struct fields.
    def validate!(values : Bool = false) : Nil
      super
      declared = data_type.child_types.try(&.size) || 0
      invalid!("#{@children.size} children") if declared != @children.size
      @children.each_with_index do |child, index|
        validate_child!(child, index, values)
        next if !values || child_nullable?(index) || child.own_null_count == 0
        each_valid_index { |i| invalid!("null in non-nullable field #{@field_names[index]} at row #{i}") if child.null?(i) }
      end
    end
  end

  class DictionaryArray
    # Validates the validity bitmap, keys array, dictionary values array, and checks
    # that every non-null key indexes within `0...values.length`.
    def validate!(values : Bool = false) : Nil
      super
      @keys.validate!
      # Keys are always stored as Int32, whatever index type the array declares.
      declared = data_type.child_types.try(&.[1]?)
      invalid!("dictionary has type #{@values.data_type}") unless declared && declared.same_layout?(@values.data_type)
      @values.validate!(values)
      size = @values.length
      each_valid_index do |i|
        key = @keys.raw_value(i)
        invalid!("key #{key} at row #{i} is outside 0...#{size}") unless 0 <= key < size
      end
    end
  end

  class UnionArray
    # Validates every row's type ID and dense offset, all child arrays, and
    # (when `values` is `true`) non-nullability of non-nullable member fields.
    def validate!(values : Bool = false) : Nil
      # `validity` is derived from the rows, so they come first.
      @length.times { |i| locate(i) }
      @children.each_with_index do |child, index|
        validate_child!(child, index, values)
        next if !values || child_nullable?(index) || child.own_null_count == 0
        @length.times { |i| invalid!("null in non-nullable member at row #{i}") if child_index(i) == index && null?(i) }
      end
    end
  end

  class RunEndEncodedArray
    # Validates run-ends and values child arrays, verifies run ends contain no nulls
    # and are strictly increasing, and (when `values` is `true`) checks value nullability.
    def validate!(values : Bool = false) : Nil
      validate_child!(@run_ends, 0, values)
      validate_child!(@values, 1, values)
      invalid!("null run end") if @run_ends.null_count > 0
      previous = 0_i64
      @run_ends.length.times do |run|
        stop = run_end(run)
        invalid!("run end #{stop} at run #{run} does not exceed #{previous}") if stop <= previous
        previous = stop
      end
      invalid!("null in non-nullable values") if values && !child_nullable?(1) && @values.own_null_count > 0
    end
  end

  class ConstantArray
    # Delegates validation to the underlying single-element `#value` array.
    def validate!(values : Bool = false) : Nil
      @value.validate!(values)
    end
  end

  class RecordBatch
    # Validates all columns (see `ColumnArray#validate!`), the changelog `#ops`, and the
    # `#selection`. Raises `ValidationError`.
    def validate!(values : Bool = false) : Nil
      @columns.each_with_index do |column, i|
        column.validate!(values)
      rescue ex : ValidationError
        raise ValidationError.new("Column #{@schema[i].name.inspect}: #{ex.message}", cause: ex)
      end
      @ops.try(&.validate!)
      @selection.try do |selection|
        if row = selection.first_outside(@physical_row_count)
          raise ValidationError.new("Selection refers to row #{row} of #{@physical_row_count}")
        end
      end
    end
  end
end
