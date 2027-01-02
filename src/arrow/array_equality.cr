require "./fixed_size_binary_array"
require "./list_variants"
require "./union_array"
require "./run_end_encoded_array"
require "./nested_arrays"
require "./constant_array"
require "./record_batch"

module Arrow
  abstract class ColumnArray
    # Returns `true` if both arrays have equal types, lengths, and values, however those are
    # stored: slices, bytes under null slots, dictionary order, and run boundaries make no
    # difference, and a `ConstantArray` equals its expansion. (`#==` compares identity.)
    #
    # - Nulls equal nulls only.
    # - NaN equals NaN, whatever its bits, so that an array always equals itself; pass
    #   `nan_equal: false` for IEEE semantics. `-0.0` equals `0.0` either way.
    # - Types compare with `DataType#==`, which includes the nullability of nested fields but
    #   not metadata. With `ignore_labels: true` only `DataType#same_layout?` is required.
    #
    # ```
    # a = Arrow::Int64Array.from_nullable([1_i64, nil, 3_i64])
    # b = Arrow::Int64Array.from_nullable([0_i64, 1_i64, nil, 3_i64]).slice(1, 3)
    # a == b            # => false
    # a.value_equal?(b) # => true
    # ```
    def value_equal?(other : ColumnArray, *, nan_equal : Bool = true, ignore_labels : Bool = false) : Bool
      return false unless length == other.length
      same_type = ignore_labels ? data_type.same_layout?(other.data_type) : data_type == other.data_type
      same_type && ArrayEquality.new(nan_equal).ranges_equal?(self, 0, other, 0, length)
    end
  end

  class RecordBatch
    # Returns `true` if both batches have equal schemas and equal logical rows: selections are
    # applied, so a filtered batch equals its compacted copy. Changelog `#ops` are compared too.
    # See `ColumnArray#value_equal?` for how values compare and for the options.
    # (`#==` compares identity.)
    def value_equal?(other : RecordBatch, *, nan_equal : Bool = true, ignore_labels : Bool = false) : Bool
      return false unless row_count == other.row_count && column_count == other.column_count
      if ignore_labels
        return false unless @columns.zip(other.columns).all? { |a, b| a.data_type.same_layout?(b.data_type) }
      else
        return false unless @schema == other.schema
      end
      return false unless @ops.nil? == other.ops.nil?

      equality = ArrayEquality.new(nan_equal)
      pairs = @columns.zip(other.columns)
      if (mine = @ops) && (theirs = other.ops)
        pairs << {mine.as(ColumnArray), theirs.as(ColumnArray)}
      end
      pairs.all? do |a, b|
        equal = true
        ArrayEquality.each_common_run(self, other) do |from, to, count|
          break equal = false unless equality.ranges_equal?(a, from, b, to, count)
        end
        equal
      end
    end
  end

  # :nodoc:
  # Compares ranges of arrays whose types are known to have the same layout.
  struct ArrayEquality
    # Creates an equality helper with the given NaN comparison semantics.
    def initialize(@nan_equal : Bool)
    end

    # Yields the stretches of logical rows that are consecutive in both batches as
    # `{physical start in a, physical start in b, count}`.
    def self.each_common_run(a : RecordBatch, b : RecordBatch, & : Int32, Int32, Int32 ->) : Nil
      rows = a.row_count
      mine = a.selection.try(&.indices_ptr)
      theirs = b.selection.try(&.indices_ptr)
      row = 0
      while row < rows
        from = mine ? mine[row].to_i32 : row
        to = theirs ? theirs[row].to_i32 : row
        count = 1
        while row + count < rows &&
              (mine.nil? || mine[row + count] == from.to_i64 + count) &&
              (theirs.nil? || theirs[row + count] == to.to_i64 + count)
          count += 1
        end
        yield from, to, count
        row += count
      end
    ensure
      Arrow.keep_alive(a, b)
    end

    # Returns `true` if `count` elements starting at `a[i]` and `b[j]` are value-equal.
    def ranges_equal?(a : ColumnArray, i : Int32, b : ColumnArray, j : Int32, count : Int32) : Bool
      return true if count == 0
      if a.is_a?(ConstantArray) || b.is_a?(ConstantArray)
        return constants_equal?(a, i, b, j, count)
      end
      case {a, b}
      when {NullColumnArray, NullColumnArray}       then return true
      when {UnionArray, UnionArray}                 then return unions_equal?(a, i, b, j, count)
      when {RunEndEncodedArray, RunEndEncodedArray} then return runs_equal?(a, i, b, j, count)
      when {DictionaryArray, DictionaryArray}       then return dictionaries_equal?(a, i, b, j, count)
      end

      a_valid = a.validity
      b_valid = b.validity
      return valid_equal?(a, i, b, j, count) unless a_valid || b_valid

      # Nulls must line up; the rows between them are compared a stretch at a time.
      start = k = 0
      while k < count
        valid = a_valid.nil? || a_valid.valid?(i + k)
        return false if valid != (b_valid.nil? || b_valid.valid?(j + k))
        unless valid
          return false if k > start && !valid_equal?(a, i + start, b, j + start, k - start)
          start = k + 1
        end
        k += 1
      end
      k == start || valid_equal?(a, i + start, b, j + start, k - start)
    end

    # Compares `count` rows that are non-null on both sides.
    private def valid_equal?(a : ColumnArray, i : Int32, b : ColumnArray, j : Int32, count : Int32) : Bool
      {% begin %}
      case {a, b}
      {% for type in %w(Int8 Int16 Int32 Int64 UInt8 UInt16 UInt32 UInt64 Int256) %}
      when {PrimitiveArray({{type.id}}), PrimitiveArray({{type.id}})}
        bytes_equal?(a.values_ptr + i, b.values_ptr + j, count)
      {% end %}
      {% for type in %w(Float16 Float32 Float64) %}
      when {PrimitiveArray({{type.id}}), PrimitiveArray({{type.id}})}
        floats_equal?(a.values_ptr + i, b.values_ptr + j, count)
      {% end %}
      when {Decimal128Array, Decimal128Array}
        bytes_equal?(a.values_ptr + i, b.values_ptr + j, count)
      when {IntervalArray, IntervalArray}
        width = a.byte_width.to_i64
        bytes_equal?(a.values.data_ptr + i * width, b.values.data_ptr + j * width, count * width)
      when {BooleanArray, BooleanArray}
        count.times.all? { |k| a.raw_value(i + k) == b.raw_value(j + k) }
      when {Utf8ViewArray, Utf8ViewArray}, {BinaryViewArray, BinaryViewArray}
        count.times.all? { |k| a.raw_equals_bytes?(i + k, b.raw_bytes(j + k)) }
      when {FixedSizeBinaryArray, FixedSizeBinaryArray}
        width = a.byte_width.to_i64
        bytes_equal?(a.values_ptr + i * width, b.values_ptr + j * width, count * width)
      when {ListArray, ListArray}
        lists_equal?(a, i, b, j, count)
      when {ListViewArray, ListViewArray}
        lists_equal?(a, i, b, j, count)
      when {FixedSizeListArray, FixedSizeListArray}
        size = a.list_size
        ranges_equal?(a.values, i * size, b.values, j * size, count * size)
      when {MapArray, MapArray}
        count.times.all? do |k|
          elements_equal?(a.entries, a.entry_range(i + k), b.entries, b.entry_range(j + k))
        end
      when {StructArray, StructArray}
        a.children.zip(b.children).all? { |x, y| ranges_equal?(x, i, y, j, count) }
      else
        raise UnsupportedError.new("Cannot compare #{a.class} with #{b.class}")
      end
      {% end %}
    ensure
      Arrow.keep_alive(a, b)
    end

    # Compares `count` raw values of type `T` byte-for-byte via `memcmp`.
    private def bytes_equal?(a : Pointer(T), b : Pointer(T), count : Int) : Bool forall T
      AlignedLibC.memcmp(a.as(Void*), b.as(Void*), count.to_u64 * sizeof(T)) == 0
    end

    # Compares `count` floating-point values, respecting `@nan_equal`.
    private def floats_equal?(a : Pointer(T), b : Pointer(T), count : Int32) : Bool forall T
      count.times do |k|
        x = a[k]
        y = b[k]
        return false unless x == y || (@nan_equal && x.nan? && y.nan?)
      end
      true
    end

    # Compares `count` list or list-view elements starting at `a[i]` and `b[j]`.
    private def lists_equal?(a : L, i : Int32, b : L, j : Int32, count : Int32) : Bool forall L
      count.times.all? { |k| elements_equal?(a.values, a.value_range(i + k), b.values, b.value_range(j + k)) }
    end

    # Compares the elements of one list each.
    private def elements_equal?(a : ColumnArray, range : {Int32, Int32}, b : ColumnArray, other : {Int32, Int32}) : Bool
      size = range[1] - range[0]
      size == other[1] - other[0] && ranges_equal?(a, range[0], b, other[0], size)
    end

    # Compares ranges when at least one side is a `ConstantArray`.
    private def constants_equal?(a : ColumnArray, i : Int32, b : ColumnArray, j : Int32, count : Int32) : Bool
      if a.is_a?(ConstantArray) && b.is_a?(ConstantArray)
        return ranges_equal?(a.value, 0, b.value, 0, 1)
      end
      count.times.all? do |k|
        if a.is_a?(ConstantArray)
          ranges_equal?(a.value, 0, b, j + k, 1)
        elsif b.is_a?(ConstantArray)
          ranges_equal?(a, i + k, b.value, 0, 1)
        end
      end
    end

    # Compares `count` elements of two `UnionArray`s by type ID and located child value.
    private def unions_equal?(a : UnionArray, i : Int32, b : UnionArray, j : Int32, count : Int32) : Bool
      count.times.all? do |k|
        next false unless a.type_id(i + k) == b.type_id(j + k)
        x, x_row = a.locate(i + k)
        y, y_row = b.locate(j + k)
        ranges_equal?(x, x_row, y, y_row, 1)
      end
    end

    # Compares `count` elements of two `RunEndEncodedArray`s by stepping across overlapping runs.
    private def runs_equal?(a : RunEndEncodedArray, i : Int32, b : RunEndEncodedArray, j : Int32, count : Int32) : Bool
      done = 0
      a_run = a.physical_index(i)
      b_run = b.physical_index(j)
      while done < count
        return false unless ranges_equal?(a.values, a_run, b.values, b_run, 1)
        a_stop = a.run_end(a_run) - a.offset - i
        b_stop = b.run_end(b_run) - b.offset - j
        stop = Math.min(a_stop, b_stop)
        break if stop >= count
        raise ValidationError.new("Run ends do not increase") if stop <= done
        done = stop.to_i32
        a_run += 1 if a_stop == stop
        b_run += 1 if b_stop == stop
      end
      true
    end

    # Compares `count` elements of two `DictionaryArray`s by resolving dictionary values.
    private def dictionaries_equal?(a : DictionaryArray, i : Int32, b : DictionaryArray, j : Int32, count : Int32) : Bool
      # With equal dictionaries, equal keys settle a row without looking at the values.
      # Finding out takes one pass over them, which only pays off for enough rows.
      size = a.values.length
      shared = size == b.values.length && size <= count && ranges_equal?(a.values, 0, b.values, 0, size)
      count.times.all? do |k|
        x = dictionary_key(a, i + k)
        y = dictionary_key(b, j + k)
        if x && y
          (shared && x == y) || ranges_equal?(a.values, x, b.values, y, 1)
        else
          x.nil? && y.nil?
        end
      end
    end

    # Key of a row, or `nil` if the key or the value it refers to is null.
    private def dictionary_key(array : DictionaryArray, row : Int32) : Int32?
      return nil if array.null?(row)
      key = array.keys.raw_value(row)
      unless 0 <= key < array.values.length
        raise ValidationError.new("Dictionary key #{key} is outside 0...#{array.values.length}")
      end
      array.values.null?(key) ? nil : key
    end
  end
end
