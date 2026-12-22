require "./array"
require "./primitive_array"
require "./boolean_array"
require "./utf8_view_array"
require "./record_batch"

module Arrow
  # Arrow-compatible variable-length list column (`List<T>`).
  #
  # Layout:
  # - `offsets`: off-GC `Int32` `AlignedBuffer` of length `>= offset + length + 1`.
  #   Row `i` owns elements `offsets[offset + i] ... offsets[offset + i + 1]` in `values`.
  # - `values`: flat child `ColumnArray` holding concatenated list elements.
  # - `validity`: optional `ValidityBitmap` for null list rows.
  class ListArray < ColumnArray
    getter data_type : DataType
    getter offsets : AlignedBuffer
    getter values : ColumnArray
    getter validity : ValidityBitmap?
    getter offset : Int32
    getter length : Int32

    def initialize(
      @offsets : AlignedBuffer,
      @values : ColumnArray,
      @length : Int32,
      @validity : ValidityBitmap? = nil,
      @offset : Int32 = 0,
      data_type : DataType? = nil,
    )
      raise ArgumentError.new("Negative ListArray length: #{@length}") if @length < 0
      raise ArgumentError.new("Negative ListArray offset: #{@offset}") if @offset < 0
      needed_bytes = (@offset + @length + 1) * sizeof(Int32)
      if @offsets.byte_length < needed_bytes
        raise ArgumentError.new(
          "ListArray offsets buffer too small: #{@offsets.byte_length} bytes, need #{needed_bytes}"
        )
      end
      @data_type = data_type || DataType.list(@values.data_type)
    end

    @[AlwaysInline]
    def offsets_ptr : Pointer(Int32)
      @offsets.as_ptr(Int32)
    end

    # Returns the `{start_index, end_index}` range into `#values` for logical row `i`.
    def value_range(i : Int32) : {Int32, Int32}
      if i < 0 || i >= @length
        raise IndexOutOfBoundsError.new("Index #{i} out of bounds for ListArray length #{@length}")
      end
      ptr = offsets_ptr
      {ptr[@offset + i], ptr[@offset + i + 1]}
    end

    # Number of elements in list at row `i` (0 for null or empty list).
    def list_length(i : Int32) : Int32
      return 0 if null?(i)
      s, e = value_range(i)
      e - s
    end

    # Returns a zero-copy slice of `#values` for row `i`.
    # Caller owns the returned `ColumnArray` handle and must `#release` it.
    def list_slice(i : Int32) : ColumnArray
      s, e = value_range(i)
      @values.slice(s, e - s)
    end

    # Returns a zero-copy slice of `#values` for row `i`, or `nil` if row `i` is null.
    # Caller owns any non-nil returned `ColumnArray` handle and must `#release` it.
    def list_slice?(i : Int32) : ColumnArray?
      if i < 0 || i >= @length
        raise IndexOutOfBoundsError.new("Index #{i} out of bounds for ListArray length #{@length}")
      end
      return nil if null?(i)
      list_slice(i)
    end

    # Zero-copy logical slice sharing offsets, values, and validity buffers.
    def slice(offset : Int32, len : Int32) : ListArray
      if offset < 0 || len < 0 || offset + len > @length
        raise IndexOutOfBoundsError.new(
          "ListArray slice [#{offset}, #{offset + len}) out of bounds for length #{@length}"
        )
      end
      ListArray.new(
        @offsets.retain,
        @values.retain,
        len,
        @validity.try(&.slice(offset, len)),
        @offset + offset,
        @data_type
      )
    end

    def retain : ListArray
      ListArray.new(
        @offsets.retain,
        @values.retain,
        @length,
        @validity.try(&.retain),
        @offset,
        @data_type
      )
    end

    def release : Nil
      @offsets.release
      @values.release
      @validity.try(&.release)
    end

    # Convenience constructor for `List<Int64>` from Crystal arrays.
    def self.from_int64_lists(
      lists : Array(Array(Int64)?),
      pool : MemoryPool = MemoryPool.default,
    ) : ListArray
      list_builder = ListArrayBuilder.new(lists.size, pool: pool)
      val_builder = PrimitiveArrayBuilder(Int64).new(lists.size * 2, pool: pool)
      begin
        lists.each do |sub|
          if sub.nil?
            list_builder.append_null
          else
            sub.each { |v| val_builder.append(v) }
            list_builder.append_list(sub.size)
          end
        end
        values = val_builder.finish
        begin
          list_builder.finish(values)
        rescue ex
          values.release
          raise ex
        end
      rescue ex
        list_builder.release
        val_builder.release
        raise ex
      end
    end

    # Convenience constructor for `List<UInt64>` from Crystal arrays.
    def self.from_uint64_lists(
      lists : Array(Array(UInt64)?),
      pool : MemoryPool = MemoryPool.default,
      element_name : String = "item",
    ) : ListArray
      list_builder = ListArrayBuilder.new(lists.size, pool: pool)
      val_builder = PrimitiveArrayBuilder(UInt64).new(lists.size * 2, pool: pool)
      begin
        lists.each do |sub|
          if sub.nil?
            list_builder.append_null
          else
            sub.each { |v| val_builder.append(v) }
            list_builder.append_list(sub.size)
          end
        end
        values = val_builder.finish
        begin
          list_builder.finish(values, DataType.list(DataType.uint64, element_name))
        rescue ex
          values.release
          raise ex
        end
      rescue ex
        list_builder.release
        val_builder.release
        raise ex
      end
    end

    # Convenience constructor for `List<Float64>` from Crystal arrays.
    def self.from_float64_lists(
      lists : Array(Array(Float64)?),
      pool : MemoryPool = MemoryPool.default,
      element_name : String = "item",
    ) : ListArray
      list_builder = ListArrayBuilder.new(lists.size, pool: pool)
      val_builder = PrimitiveArrayBuilder(Float64).new(lists.size * 2, pool: pool)
      begin
        lists.each do |sub|
          if sub.nil?
            list_builder.append_null
          else
            sub.each { |v| val_builder.append(v) }
            list_builder.append_list(sub.size)
          end
        end
        values = val_builder.finish
        begin
          list_builder.finish(values, DataType.list(DataType.float64, element_name))
        rescue ex
          values.release
          raise ex
        end
      rescue ex
        list_builder.release
        val_builder.release
        raise ex
      end
    end

    # Convenience constructor for `List<Utf8View>` from Crystal string arrays.
    def self.from_utf8_lists(
      lists : Array(Array(String)?),
      pool : MemoryPool = MemoryPool.default,
    ) : ListArray
      list_builder = ListArrayBuilder.new(lists.size, pool: pool)
      val_builder = Utf8ViewArrayBuilder.new(lists.size * 2, pool: pool)
      begin
        lists.each do |sub|
          if sub.nil?
            list_builder.append_null
          else
            sub.each { |s| val_builder.append(s) }
            list_builder.append_list(sub.size)
          end
        end
        values = val_builder.finish
        begin
          list_builder.finish(values)
        rescue ex
          values.release
          raise ex
        end
      rescue ex
        list_builder.release
        val_builder.release
        raise ex
      end
    end
  end

  # Streaming offset & validity builder for `ListArray`.
  # Caller appends element counts (`append_list`) or nulls (`append_null`),
  # then supplies the completed flat child `values` array to `#finish`.
  class ListArrayBuilder
    getter length : Int32 = 0
    getter current_offset : Int32 = 0
    getter pool : MemoryPool

    @offsets : BufferBuilder
    @validity : ValidityBitmapBuilder

    def initialize(initial_capacity : Int32 = 64, @pool : MemoryPool = MemoryPool.default)
      @offsets = BufferBuilder.new((initial_capacity + 1) * sizeof(Int32), pool: @pool)
      @validity = ValidityBitmapBuilder.new(initial_capacity, pool: @pool)
      @offsets.append_value(0_i32)
    end

    @[AlwaysInline]
    def append_list(element_count : Int32) : Nil
      raise ArgumentError.new("Negative list element_count: #{element_count}") if element_count < 0
      @current_offset += element_count
      @offsets.append_value(@current_offset)
      @validity.append(true)
      @length += 1
    end

    @[AlwaysInline]
    def append_null : Nil
      @offsets.append_value(@current_offset)
      @validity.append(false)
      @length += 1
    end

    # Transfers ownership of `values` into the newly constructed `ListArray`.
    def finish(values : ColumnArray, data_type : DataType? = nil) : ListArray
      if values.length < @current_offset
        raise ArgumentError.new(
          "ListArray values length #{values.length} is smaller than final offset #{@current_offset}"
        )
      end
      len = @length
      @length = 0
      @current_offset = 0
      ListArray.new(@offsets.finish, values, len, @validity.finish, 0, data_type)
    end

    def release : Nil
      @offsets.release
      @validity.release
      @length = 0
      @current_offset = 0
    end
  end

  # Arrow-compatible nested struct column (`Struct<f1: T1, f2: T2, ...>`).
  #
  # Owns equal-length child `ColumnArray`s and an optional struct-level
  # `ValidityBitmap`.
  class StructArray < ColumnArray
    getter data_type : DataType
    getter field_names : Array(String)
    getter children : Array(ColumnArray)
    getter validity : ValidityBitmap?
    getter length : Int32

    @name_to_index : Hash(String, Int32)

    def initialize(
      @field_names : Array(String),
      @children : Array(ColumnArray),
      length : Int32? = nil,
      @validity : ValidityBitmap? = nil,
      data_type : DataType? = nil,
    )
      unless @field_names.size == @children.size
        raise SchemaError.new(
          "StructArray field_names count (#{@field_names.size}) != children count (#{@children.size})"
        )
      end

      expected_len = length || (@children.empty? ? 0 : @children[0].length)
      @children.each_with_index do |c, idx|
        unless c.length == expected_len
          raise SchemaError.new(
            "StructArray child #{@field_names[idx].inspect} has length #{c.length}, expected #{expected_len}"
          )
        end
      end
      if (v = @validity) && v.length != expected_len
        raise SchemaError.new(
          "StructArray validity length #{v.length} != length #{expected_len}"
        )
      end

      @length = expected_len
      @name_to_index = Hash(String, Int32).new(initial_capacity: @field_names.size)
      @field_names.each_with_index { |n, i| @name_to_index[n] ||= i }

      @data_type = data_type || begin
        fields = Array({String, DataType}).new(@field_names.size) do |i|
          {@field_names[i], @children[i].data_type}
        end
        DataType.struct_type(fields)
      end
    end

    def field_count : Int32
      @children.size
    end

    def child(name : String) : ColumnArray
      idx = @name_to_index[name]? || raise SchemaError.new(
        "Struct field #{name.inspect} not found in [#{@field_names.join(", ")}]"
      )
      @children[idx]
    end

    def child(idx : Int32) : ColumnArray
      @children[idx]
    end

    def slice(offset : Int32, len : Int32) : StructArray
      if offset < 0 || len < 0 || offset + len > @length
        raise IndexOutOfBoundsError.new(
          "StructArray slice [#{offset}, #{offset + len}) out of bounds for length #{@length}"
        )
      end
      sliced_children = Array(ColumnArray).new(@children.size)
      begin
        @children.each { |c| sliced_children << c.slice(offset, len) }
        StructArray.new(
          @field_names.dup,
          sliced_children,
          len,
          @validity.try(&.slice(offset, len)),
          @data_type
        )
      rescue ex
        sliced_children.each(&.release)
        raise ex
      end
    end

    def retain : StructArray
      StructArray.new(
        @field_names.dup,
        @children.map(&.retain),
        @length,
        @validity.try(&.retain),
        @data_type
      )
    end

    def release : Nil
      @children.each(&.release)
      @validity.try(&.release)
    end
  end

  # Streaming struct-level validity builder for `StructArray`.
  # Caller appends per-row validity (`append` / `append_valid` / `append_null`),
  # then supplies the completed equal-length child arrays to `#finish`.
  class StructArrayBuilder
    getter field_names : Array(String)
    getter length : Int32 = 0
    getter pool : MemoryPool

    @validity : ValidityBitmapBuilder

    def initialize(
      @field_names : Array(String),
      initial_capacity : Int32 = 64,
      @pool : MemoryPool = MemoryPool.default,
    )
      @validity = ValidityBitmapBuilder.new(initial_capacity, pool: @pool)
    end

    @[AlwaysInline]
    def append(valid : Bool = true) : Nil
      @validity.append(valid)
      @length += 1
    end

    @[AlwaysInline]
    def append_valid : Nil
      append(true)
    end

    @[AlwaysInline]
    def append_null : Nil
      append(false)
    end

    # Transfers ownership of `children` into the newly constructed `StructArray`.
    def finish(children : Array(ColumnArray), data_type : DataType? = nil) : StructArray
      len = @length
      @length = 0
      StructArray.new(@field_names.dup, children, len, @validity.finish, data_type)
    end

    def release : Nil
      @validity.release
      @length = 0
    end
  end

  # Arrow-compatible key-value map column (`Map<K, V>`).
  #
  # Physical layout (Arrow specification):
  # - `offsets`: off-GC `Int32` `AlignedBuffer` of length `>= offset + length + 1`.
  #   Row `i` owns entries `offsets[offset + i] ... offsets[offset + i + 1]` in `entries`.
  # - `entries`: flat `StructArray<key: K, value: V>` holding concatenated key-value pairs.
  # - `validity`: optional `ValidityBitmap` for null map rows.
  class MapArray < ColumnArray
    getter data_type : DataType
    getter offsets : AlignedBuffer
    getter entries : StructArray
    getter validity : ValidityBitmap?
    getter offset : Int32
    getter length : Int32

    def initialize(
      @offsets : AlignedBuffer,
      @entries : StructArray,
      @length : Int32,
      @validity : ValidityBitmap? = nil,
      @offset : Int32 = 0,
      data_type : DataType? = nil,
    )
      raise ArgumentError.new("Negative MapArray length: #{@length}") if @length < 0
      raise ArgumentError.new("Negative MapArray offset: #{@offset}") if @offset < 0
      unless @entries.field_count == 2
        raise SchemaError.new("MapArray entries StructArray must have 2 fields (key, value), got #{@entries.field_count}")
      end
      needed_bytes = (@offset + @length + 1) * sizeof(Int32)
      if @offsets.byte_length < needed_bytes
        raise ArgumentError.new(
          "MapArray offsets buffer too small: #{@offsets.byte_length} bytes, need #{needed_bytes}"
        )
      end
      @data_type = data_type || DataType.map(
        @entries.child(0).data_type,
        @entries.child(1).data_type,
        key_name: @entries.field_names[0],
        value_name: @entries.field_names[1]
      )
    end

    @[AlwaysInline]
    def offsets_ptr : Pointer(Int32)
      @offsets.as_ptr(Int32)
    end

    def keys : ColumnArray
      @entries.child(0)
    end

    def values : ColumnArray
      @entries.child(1)
    end

    def entry_range(i : Int32) : {Int32, Int32}
      if i < 0 || i >= @length
        raise IndexOutOfBoundsError.new("Index #{i} out of bounds for MapArray length #{@length}")
      end
      ptr = offsets_ptr
      {ptr[@offset + i], ptr[@offset + i + 1]}
    end

    def value_range(i : Int32) : {Int32, Int32}
      entry_range(i)
    end

    def map_length(i : Int32) : Int32
      return 0 if null?(i)
      s, e = entry_range(i)
      e - s
    end

    # Returns a zero-copy slice of `#entries` for row `i`.
    # Caller owns the returned `StructArray` handle and must `#release` it.
    def map_slice(i : Int32) : StructArray
      s, e = entry_range(i)
      @entries.slice(s, e - s)
    end

    def map_slice?(i : Int32) : StructArray?
      if i < 0 || i >= @length
        raise IndexOutOfBoundsError.new("Index #{i} out of bounds for MapArray length #{@length}")
      end
      return nil if null?(i)
      map_slice(i)
    end

    def keys_slice(i : Int32) : ColumnArray
      s, e = entry_range(i)
      keys.slice(s, e - s)
    end

    def values_slice(i : Int32) : ColumnArray
      s, e = entry_range(i)
      values.slice(s, e - s)
    end

    def slice(offset : Int32, len : Int32) : MapArray
      if offset < 0 || len < 0 || offset + len > @length
        raise IndexOutOfBoundsError.new(
          "MapArray slice [#{offset}, #{offset + len}) out of bounds for length #{@length}"
        )
      end
      MapArray.new(
        @offsets.retain,
        @entries.retain,
        len,
        @validity.try(&.slice(offset, len)),
        @offset + offset,
        @data_type
      )
    end

    def retain : MapArray
      MapArray.new(
        @offsets.retain,
        @entries.retain,
        @length,
        @validity.try(&.retain),
        @offset,
        @data_type
      )
    end

    def release : Nil
      @offsets.release
      @entries.release
      @validity.try(&.release)
    end
  end

  # Streaming offset & validity builder for `MapArray`.
  class MapArrayBuilder
    getter length : Int32 = 0
    getter current_offset : Int32 = 0
    getter pool : MemoryPool

    @offsets : BufferBuilder
    @validity : ValidityBitmapBuilder

    def initialize(initial_capacity : Int32 = 64, @pool : MemoryPool = MemoryPool.default)
      @offsets = BufferBuilder.new((initial_capacity + 1) * sizeof(Int32), pool: @pool)
      @validity = ValidityBitmapBuilder.new(initial_capacity, pool: @pool)
      @offsets.append_value(0_i32)
    end

    @[AlwaysInline]
    def append_map(entry_count : Int32) : Nil
      raise ArgumentError.new("Negative map entry_count: #{entry_count}") if entry_count < 0
      @current_offset += entry_count
      @offsets.append_value(@current_offset)
      @validity.append(true)
      @length += 1
    end

    @[AlwaysInline]
    def append_null : Nil
      @offsets.append_value(@current_offset)
      @validity.append(false)
      @length += 1
    end

    # Transfers ownership of `entries` (`StructArray<key, value>`) into the new `MapArray`.
    def finish(entries : StructArray, data_type : DataType? = nil) : MapArray
      if entries.length < @current_offset
        raise ArgumentError.new(
          "MapArray entries length #{entries.length} is smaller than final offset #{@current_offset}"
        )
      end
      len = @length
      @length = 0
      @current_offset = 0
      MapArray.new(@offsets.finish, entries, len, @validity.finish, 0, data_type)
    end

    # Convenience finish transferring ownership of separate `keys` and `values` arrays.
    def finish(
      keys : ColumnArray,
      values : ColumnArray,
      data_type : DataType? = nil,
    ) : MapArray
      key_name = data_type.try(&.map_key_name) || "key"
      value_name = data_type.try(&.map_value_name) || "value"
      entries = StructArray.new([key_name, value_name], [keys, values] of ColumnArray)
      begin
        finish(entries, data_type)
      rescue ex
        entries.release
        raise ex
      end
    end

    def release : Nil
      @offsets.release
      @validity.release
      @length = 0
      @current_offset = 0
    end
  end

  # Arrow-compatible dictionary-encoded column (`Dictionary<Int32, T>`).
  #
  # Compresses low-cardinality columns by storing dense `Int32` indices
  # (`keys`) pointing into a deduplicated dictionary (`values`).
  class DictionaryArray < ColumnArray
    getter data_type : DataType
    getter keys : Int32Array
    getter values : ColumnArray
    getter validity : ValidityBitmap?

    def initialize(
      @keys : Int32Array,
      @values : ColumnArray,
      validity : ValidityBitmap? = nil,
      data_type : DataType? = nil,
    )
      @validity = if validity
                    validity
                  elsif kv = @keys.validity
                    kv.retain
                  else
                    nil
                  end
      @data_type = data_type || DataType.dictionary(@keys.data_type, @values.data_type)
    end

    def length : Int32
      @keys.length
    end

    def dictionary_size : Int32
      @values.length
    end

    # Returns the `Int32` dictionary key at row `i`.
    def key_at(i : Int32) : Int32
      if i < 0 || i >= length
        raise IndexOutOfBoundsError.new("Index #{i} out of bounds for DictionaryArray length #{length}")
      end
      @keys.raw_value(i)
    end

    # Returns the decoded `String` at row `i` (requires `values` to be a `Utf8ViewArray`).
    # Raises if row `i` is null; use `#value_string_at?` for nullable access.
    def value_string_at(i : Int32) : String
      if i < 0 || i >= length
        raise IndexOutOfBoundsError.new("Index #{i} out of bounds for DictionaryArray length #{length}")
      end
      raise ArgumentError.new("Row #{i} is null in DictionaryArray") if null?(i)
      dict = @values.as(Utf8ViewArray)
      k = @keys.raw_value(i)
      String.new(dict.raw_bytes(k))
    end

    # Nullable string lookup at row `i`.
    def value_string_at?(i : Int32) : String?
      if i < 0 || i >= length
        raise IndexOutOfBoundsError.new("Index #{i} out of bounds for DictionaryArray length #{length}")
      end
      return nil if null?(i)
      dict = @values.as(Utf8ViewArray)
      k = @keys.raw_value(i)
      String.new(dict.raw_bytes(k))
    end

    # Dictionary-encodes a `Utf8ViewArray` into a `DictionaryArray`.
    # Deduplicates strings via zero-copy `Bytes` hashing against the input buffers.
    def self.encode(
      utf8_array : Utf8ViewArray,
      pool : MemoryPool = MemoryPool.default,
    ) : DictionaryArray
      len = utf8_array.length
      keys_buf = AlignedBuffer.allocate(len * sizeof(Int32), pool: pool, zero: false)
      keys_ptr = keys_buf.as_ptr(Int32)
      dict_builder = Utf8ViewArrayBuilder.new(Math.min(len, 256), pool: pool)
      dict_map = Hash(Bytes, Int32).new

      begin
        next_id = 0_i32
        len.times do |i|
          if utf8_array.null?(i)
            keys_ptr[i] = 0_i32
          else
            bytes = utf8_array.raw_bytes(i)
            if existing = dict_map[bytes]?
              keys_ptr[i] = existing
            else
              id = next_id
              next_id += 1
              dict_map[bytes] = id
              dict_builder.append_bytes(bytes)
              keys_ptr[i] = id
            end
          end
        end

        keys_arr = Int32Array.new(keys_buf, len, nil)
        dict_values = dict_builder.finish
        valid_bm = utf8_array.validity.try(&.retain)
        DictionaryArray.new(keys_arr, dict_values, valid_bm)
      rescue ex
        keys_buf.release
        dict_builder.release
        raise ex
      end
    end

    # Decodes this `DictionaryArray` back into a dense `Utf8ViewArray`.
    # Retains dictionary data buffers zero-copy and gathers 16-byte `StringView` slots.
    def decode_utf8(pool : MemoryPool = MemoryPool.default) : Utf8ViewArray
      dict = @values.as(Utf8ViewArray)
      len = length
      out_views = AlignedBuffer.allocate(len * sizeof(StringView), pool: pool, zero: false)
      out_ptr = out_views.as_ptr(StringView)
      dict_views = dict.views_ptr
      keys_ptr = @keys.values_ptr

      if v = @validity
        len.times do |i|
          if v.valid?(i)
            out_ptr[i] = dict_views[keys_ptr[i]]
          else
            out_ptr[i] = StringView.new
          end
        end
      else
        len.times do |i|
          out_ptr[i] = dict_views[keys_ptr[i]]
        end
      end

      retained_data = dict.data_buffers.map(&.retain)
      Utf8ViewArray.new(out_views, retained_data, len, @validity.try(&.retain))
    end

    # Estimated uncompressed bytes / dictionary-encoded bytes ratio (> 1.0 indicates savings).
    def compression_ratio : Float64
      n = length
      return 1.0 if n == 0

      case vals = @values
      when Utf8ViewArray
        keys_ptr = @keys.values_ptr
        dict_views = vals.views_ptr

        # Uncompressed Utf8View footprint: 16-byte view per row + outline bytes (> 12B)
        uncompressed = n.to_f64 * sizeof(StringView)
        n.times do |i|
          next if null?(i)
          str_len = dict_views[keys_ptr[i]].length
          uncompressed += str_len if str_len > StringView::INLINE_MAX_LEN
        end

        # Encoded footprint: Int32 keys + unique dictionary views + unique outline bytes
        encoded = n.to_f64 * sizeof(Int32) + vals.length.to_f64 * sizeof(StringView)
        vals.length.times do |d|
          str_len = dict_views[d].length
          encoded += str_len if str_len > StringView::INLINE_MAX_LEN
        end

        encoded > 0.0 ? uncompressed / encoded : 1.0
      else
        elem_bytes = vals.data_type.primitive_byte_width || 8
        uncompressed = n.to_f64 * elem_bytes
        encoded = n.to_f64 * sizeof(Int32) + vals.length.to_f64 * elem_bytes
        encoded > 0.0 ? uncompressed / encoded : 1.0
      end
    end

    def slice(offset : Int32, len : Int32) : DictionaryArray
      if offset < 0 || len < 0 || offset + len > length
        raise IndexOutOfBoundsError.new(
          "DictionaryArray slice [#{offset}, #{offset + len}) out of bounds for length #{length}"
        )
      end
      DictionaryArray.new(
        @keys.slice(offset, len),
        @values.retain,
        @validity.try(&.slice(offset, len)),
        @data_type
      )
    end

    def retain : DictionaryArray
      DictionaryArray.new(
        @keys.retain,
        @values.retain,
        @validity.try(&.retain),
        @data_type
      )
    end

    def release : Nil
      @keys.release
      @values.release
      @validity.try(&.release)
    end
  end
end
