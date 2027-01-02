require "./array"
require "./primitive_array"
require "./boolean_array"
require "./utf8_view_array"
require "./record_batch"
require "./handles"

module Arrow
  # Arrow-compatible variable-length list column (`List<T>`).
  #
  # Layout:
  # - `offsets`: off-GC `Int32` `AlignedBuffer` of length `>= offset + length + 1`.
  #   Row `i` owns elements `offsets[offset + i] ... offsets[offset + i + 1]` in `values`.
  # - `values`: flat child `ColumnArray` holding concatenated list elements.
  # - `validity`: optional `ValidityBitmap` for null list rows.
  #
  # ```
  # pool = Arrow::MemoryPool.new
  # list = Arrow::ListArray.from_int64_lists([[1_i64, 2_i64], nil, [3_i64]], pool: pool)
  # list.list_length(0) # => 2
  # list.null?(1)       # => true
  # list.release
  # ```
  class ListArray < ColumnArray
    # Logical `DataType::List` descriptor for this array.
    getter data_type : DataType
    # Off-GC `Int32` offset buffer of length `>= offset + length + 1`.
    getter offsets : AlignedBuffer
    # Flat child `ColumnArray` storing concatenated list elements.
    getter values : ColumnArray
    # Optional null-validity bitmap (`nil` when all list rows are valid).
    getter validity : ValidityBitmap?
    # Starting logical row offset into `#offsets` (non-zero after `#slice`).
    getter offset : Int32
    # Number of logical list rows in this array.
    getter length : Int32

    # Wraps `offsets`, child `values`, and optional `validity` into a `ListArray`.
    # Raises `ValidationError` if the first or last offset is outside `values`; `#validate!`
    # checks all of them.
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
      needed_bytes = (@offset.to_i64 + @length.to_i64 + 1_i64) * sizeof(Int32).to_i64
      if @offsets.byte_length < needed_bytes
        raise ArgumentError.new(
          "ListArray offsets buffer too small: #{@offsets.byte_length} bytes, need #{needed_bytes}"
        )
      end
      if (v = @validity) && v.length != @length
        raise ArgumentError.new("ListArray validity length #{v.length} != length #{@length}")
      end
      Offsets.check_ends(offsets_ptr, @length, @values.length, "ListArray")
      @data_type = data_type || DataType.list(@values.data_type)
    end

    # Creates a `ListArray` from the `Int64` offsets of a `LargeList`, copying them to
    # `Int32`: arrays never exceed `Int32::MAX` elements here, so no valid offset is lost and
    # there is no separate large list type. `offset` is the first row in `offsets`, which must
    # hold `offset + length + 1` of them.
    #
    # Takes ownership of all handles once it returns. Raises `ValidationError` for offsets
    # outside `values` or in decreasing order.
    def self.from_large_offsets(
      offsets : AlignedBuffer,
      values : ColumnArray,
      length : Int32,
      validity : ValidityBitmap? = nil,
      offset : Int32 = 0,
      data_type : DataType? = nil,
      pool : MemoryPool = MemoryPool.default,
    ) : ListArray
      raise ArgumentError.new("Negative ListArray length #{length} or offset #{offset}") if length < 0 || offset < 0
      result = Handles.collect do |handles|
        narrow = handles.add(Offsets.narrow(offsets, offset.to_i64, length.to_i64 + 1, values.length, pool, "LargeList offset"))
        Offsets.check_order(narrow.as_ptr(Int32), length, "LargeList")
        new(narrow, values, length, validity, 0, data_type)
      end
      offsets.release
      result
    end

    # Pointer to logical offset 0 of this (possibly sliced) ListArray.
    # Does not keep the array alive, see `Arrow.keep_alive`.
    @[AlwaysInline]
    def offsets_ptr : Pointer(Int32)
      @offsets.as_ptr(Int32) + @offset
    end

    # Returns the `{start_index, end_index}` range into `#values` for logical row `i`.
    # Raises `ValidationError` if the offsets of an array that has not been validated do not fit.
    def value_range(i : Int32) : {Int32, Int32}
      if i < 0 || i >= @length
        raise IndexOutOfBoundsError.new("Index #{i} out of bounds for ListArray length #{@length}")
      end
      Offsets.range(offsets_ptr, i, @values.length)
    end

    # Number of elements in list at row `i` (0 for null or empty list).
    def list_length(i : Int32) : Int32
      if i < 0 || i >= @length
        raise IndexOutOfBoundsError.new("Index #{i} out of bounds for ListArray length #{@length}")
      end
      return 0 if null?(i)
      ptr = offsets_ptr
      ptr[i + 1] - ptr[i]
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
      if offset < 0 || len < 0 || offset.to_i64 + len.to_i64 > @length.to_i64
        raise IndexOutOfBoundsError.new(
          "ListArray slice [#{offset}, #{offset.to_i64 + len.to_i64}) out of bounds for length #{@length}"
        )
      end
      new_offset = @offset.to_i64 + offset.to_i64
      raise OverflowError.new("ListArray offset #{new_offset} exceeds Int32::MAX") if new_offset > Int32::MAX

      ret_offsets = @offsets.retain
      ret_values : ColumnArray? = nil
      sliced_valid : ValidityBitmap? = nil
      begin
        ret_values = @values.retain
        sliced_valid = @validity.try(&.slice(offset, len))
        ListArray.new(ret_offsets, ret_values, len, sliced_valid, new_offset.to_i32, @data_type)
      rescue ex
        sliced_valid.try(&.release)
        ret_values.try(&.release)
        ret_offsets.release
        raise ex
      end
    end

    # Returns a new handle sharing the underlying offsets, values, and validity bitmap (increments refcounts).
    def retain : ListArray
      ret_offsets = @offsets.retain
      ret_values : ColumnArray? = nil
      ret_valid : ValidityBitmap? = nil
      begin
        ret_values = @values.retain
        ret_valid = @validity.try(&.retain)
        ListArray.new(ret_offsets, ret_values, @length, ret_valid, @offset, @data_type)
      rescue ex
        ret_valid.try(&.release)
        ret_values.try(&.release)
        ret_offsets.release
        raise ex
      end
    end

    # Deterministically releases the offsets buffer, child values array, and optional validity bitmap.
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
      val_builder : PrimitiveArrayBuilder(Int64)? = nil
      begin
        val_builder = PrimitiveArrayBuilder(Int64).new(lists.size, pool: pool)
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
        val_builder.try(&.release)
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
      val_builder : PrimitiveArrayBuilder(UInt64)? = nil
      begin
        val_builder = PrimitiveArrayBuilder(UInt64).new(lists.size, pool: pool)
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
        val_builder.try(&.release)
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
      val_builder : PrimitiveArrayBuilder(Float64)? = nil
      begin
        val_builder = PrimitiveArrayBuilder(Float64).new(lists.size, pool: pool)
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
        val_builder.try(&.release)
        raise ex
      end
    end

    # Convenience constructor for `List<Utf8View>` from Crystal string arrays.
    def self.from_utf8_lists(
      lists : Array(Array(String)?),
      pool : MemoryPool = MemoryPool.default,
    ) : ListArray
      list_builder = ListArrayBuilder.new(lists.size, pool: pool)
      val_builder : Utf8ViewArrayBuilder? = nil
      begin
        val_builder = Utf8ViewArrayBuilder.new(lists.size, pool: pool)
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
        val_builder.try(&.release)
        raise ex
      end
    end
  end

  # Streaming offset & validity builder for `ListArray`.
  # Caller appends element counts (`append_list`) or nulls (`append_null`),
  # then supplies the completed flat child `values` array to `#finish`.
  class ListArrayBuilder
    # Number of list rows currently appended.
    getter length : Int32 = 0
    # Cumulative child element offset written to the offsets buffer so far.
    getter current_offset : Int32 = 0
    # Backing `MemoryPool` used for allocations.
    getter pool : MemoryPool

    @off_alloc : RawAllocation? = nil
    @off_ptr : Pointer(Int32) = Pointer(Int32).null
    @off_cap : Int32 = 0
    @validity : ValidityBitmapBuilder? = nil

    # Creates a new `ListArrayBuilder` pre-allocating space for `initial_capacity` list rows.
    def initialize(initial_capacity : Int32 = 64, @pool : MemoryPool = MemoryPool.default)
      raise ArgumentError.new("Negative ListArrayBuilder initial_capacity: #{initial_capacity}") if initial_capacity < 0
      cap = initial_capacity < Int32::MAX ? initial_capacity + 1 : Int32::MAX
      alloc = @pool.allocate_allocation(cap.to_i64 * sizeof(Int32).to_i64, zero: false)
      @off_alloc = alloc
      @off_ptr = alloc.pointer.as(Pointer(Int32))
      @off_cap = Math.min(alloc.capacity // sizeof(Int32).to_i64, Int32::MAX.to_i64).to_i32
      @off_ptr[0] = 0_i32
    end

    # Appends a non-null list row spanning `element_count` elements in the flat child array.
    @[AlwaysInline]
    def append_list(element_count : Int32) : Nil
      raise ArgumentError.new("Negative list element_count: #{element_count}") if element_count < 0
      len = @length
      needed = len.to_i64 + 2_i64
      grow_offsets(needed) if needed > @off_cap.to_i64
      next_offset = @current_offset.to_i64 + element_count.to_i64
      raise OverflowError.new("ListArray offset #{next_offset} exceeds Int32::MAX") if next_offset > Int32::MAX
      off = next_offset.to_i32
      @off_ptr[len &+ 1] = off
      if v = @validity
        v.append(true)
      end
      # Last, so that an append that ran out of memory can be retried.
      @current_offset = off
      @length = len &+ 1
    end

    # Appends a null list row (advancing the offset by 0 elements).
    @[AlwaysInline]
    def append_null : Nil
      len = @length
      needed = len.to_i64 + 2_i64
      grow_offsets(needed) if needed > @off_cap.to_i64
      @off_ptr[len &+ 1] = @current_offset
      v = @validity || init_validity(len)
      v.append(false)
      @length = len &+ 1
    end

    # Transfers ownership of `values` into the newly constructed `ListArray`.
    # Builder may be safely reused after `#finish` without allocating until next append/finish.
    def finish(values : ColumnArray, data_type : DataType? = nil) : ListArray
      if values.length < @current_offset
        raise ArgumentError.new(
          "ListArray values length #{values.length} is smaller than final offset #{@current_offset}"
        )
      end
      len = @length
      alloc = @off_alloc
      v = @validity
      @off_alloc = nil
      @off_ptr = Pointer(Int32).null
      @off_cap = 0
      @validity = nil
      @length = 0
      @current_offset = 0

      offsets_bytes = (len.to_i64 + 1_i64) * sizeof(Int32).to_i64
      offsets_buf = if alloc
                      AlignedBuffer.new(unchecked_allocation: alloc, byte_offset: 0_i64, byte_length: offsets_bytes)
                    else
                      buf = AlignedBuffer.allocate(sizeof(Int32).to_i64, pool: @pool, zero: true)
                      buf
                    end
      valid : ValidityBitmap? = nil
      begin
        valid = v ? v.finish : nil
        ListArray.new(offsets_buf, values, len, valid, 0, data_type)
      rescue ex
        valid.try(&.release)
        offsets_buf.release
        raise ex
      end
    end

    # Releases all internal offset and validity buffers and resets this builder.
    def release : Nil
      if alloc = @off_alloc
        @off_alloc = nil
        @off_ptr = Pointer(Int32).null
        @off_cap = 0
        alloc.release
      end
      if v = @validity
        @validity = nil
        v.release
      end
      @length = 0
      @current_offset = 0
    end

    # Lazily allocates the validity bitmap builder and backfills `prior_valid` valid bits.
    @[NoInline]
    private def init_validity(prior_valid : Int32) : ValidityBitmapBuilder
      cap = Math.max(@off_cap, prior_valid + 1)
      v = ValidityBitmapBuilder.new(cap, pool: @pool)
      v.append_valid_run(prior_valid) if prior_valid > 0
      @validity = v
      v
    end

    # Grows the `Int32` offsets buffer to hold at least `needed` offset entries.
    @[NoInline]
    private def grow_offsets(needed : Int64) : Nil
      if needed > Int32::MAX
        raise OverflowError.new("ListArrayBuilder offsets length #{needed} exceeds Int32::MAX")
      end
      elem_size = sizeof(Int32).to_i64
      doubled = @off_cap == 0 ? 64_i64 : @off_cap.to_i64 * 2_i64
      new_cap = Math.max(doubled, needed)
      new_cap = Int32::MAX.to_i64 if new_cap > Int32::MAX.to_i64
      alloc = @pool.allocate_allocation(new_cap * elem_size, zero: false)
      raw = alloc.pointer
      if old = @off_alloc
        copy_count = @length.to_i64 + 1_i64
        AlignedLibC.memcpy(raw.as(Void*), old.pointer.as(Void*), (copy_count * elem_size).to_u64)
        old.release
      else
        raw.as(Pointer(Int32))[0] = 0_i32
      end
      @off_alloc = alloc
      @off_ptr = raw.as(Pointer(Int32))
      @off_cap = Math.min(alloc.capacity // elem_size, Int32::MAX.to_i64).to_i32
    end
  end

  # Arrow-compatible nested struct column (`Struct<f1: T1, f2: T2, ...>`).
  #
  # Owns equal-length child `ColumnArray`s and an optional struct-level
  # `ValidityBitmap`.
  #
  # ```
  # pool = Arrow::MemoryPool.new
  # ids = Arrow::Int64Array.from_values([1_i64, 2_i64], pool: pool)
  # tags = Arrow::Utf8ViewArray.from_values(["a", "b"], pool: pool)
  # st = Arrow::StructArray.new(["id", "tag"], [ids, tags] of Arrow::ColumnArray)
  # st.field_count # => 2
  # st.release
  # ```
  class StructArray < ColumnArray
    # Logical `DataType::Struct` descriptor for this array.
    getter data_type : DataType
    # Ordered list of struct child field names.
    getter field_names : Array(String)
    # Ordered list of owned equal-length child `ColumnArray`s.
    getter children : Array(ColumnArray)
    # Optional struct-level null-validity bitmap (`nil` when all struct rows are valid).
    getter validity : ValidityBitmap?
    # Number of logical struct rows in this array.
    getter length : Int32

    @name_to_index : Hash(String, Int32)

    # Creates a `StructArray` owning `children` paired with `field_names` and an optional `validity` bitmap.
    def initialize(
      field_names : Array(String),
      @children : Array(ColumnArray),
      length : Int32? = nil,
      @validity : ValidityBitmap? = nil,
      data_type : DataType? = nil,
    )
      @field_names = field_names.dup
      unless @field_names.size == @children.size
        raise SchemaError.new(
          "StructArray field_names count (#{@field_names.size}) != children count (#{@children.size})"
        )
      end

      expected_len = length || (@children.empty? ? 0 : @children[0].length)
      raise ArgumentError.new("Negative StructArray length: #{expected_len}") if expected_len < 0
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

    # Internal constructor sharing immutable `@field_names` and `@name_to_index`
    # across zero-copy `slice` and `retain` handles.
    protected def initialize(
      *,
      shared_field_names @field_names : Array(String),
      shared_name_to_index @name_to_index : Hash(String, Int32),
      @children : Array(ColumnArray),
      @length : Int32,
      @validity : ValidityBitmap?,
      @data_type : DataType,
    )
    end

    # Returns the number of child fields in this struct.
    def field_count : Int32
      @children.size
    end

    # Returns the child `ColumnArray` named `name`, raising `SchemaError` if absent.
    def child(name : String) : ColumnArray
      idx = @name_to_index[name]? || raise SchemaError.new(
        "Struct field #{name.inspect} not found in [#{@field_names.join(", ")}]"
      )
      @children[idx]
    end

    # Returns the child `ColumnArray` at zero-based position `idx`.
    def child(idx : Int32) : ColumnArray
      if idx < 0 || idx >= @children.size
        raise IndexOutOfBoundsError.new(
          "StructArray child index #{idx} out of bounds for #{@children.size} fields"
        )
      end
      @children[idx]
    end

    # Returns a zero-copy slice of `len` struct rows starting at `offset`.
    # Caller is responsible for calling `#release` on the returned array.
    def slice(offset : Int32, len : Int32) : StructArray
      if offset < 0 || len < 0 || offset.to_i64 + len.to_i64 > @length.to_i64
        raise IndexOutOfBoundsError.new(
          "StructArray slice [#{offset}, #{offset.to_i64 + len.to_i64}) out of bounds for length #{@length}"
        )
      end
      sliced_children = Array(ColumnArray).new(@children.size)
      sliced_valid : ValidityBitmap? = nil
      begin
        @children.each { |c| sliced_children << c.slice(offset, len) }
        sliced_valid = @validity.try(&.slice(offset, len))
        StructArray.new(
          shared_field_names: @field_names,
          shared_name_to_index: @name_to_index,
          children: sliced_children,
          length: len,
          validity: sliced_valid,
          data_type: @data_type
        )
      rescue ex
        sliced_valid.try(&.release)
        sliced_children.each(&.release)
        raise ex
      end
    end

    # Returns a new handle retaining all child arrays and the optional validity bitmap.
    def retain : StructArray
      retained_children = Array(ColumnArray).new(@children.size)
      ret_valid : ValidityBitmap? = nil
      begin
        @children.each { |c| retained_children << c.retain }
        ret_valid = @validity.try(&.retain)
        StructArray.new(
          shared_field_names: @field_names,
          shared_name_to_index: @name_to_index,
          children: retained_children,
          length: @length,
          validity: ret_valid,
          data_type: @data_type
        )
      rescue ex
        ret_valid.try(&.release)
        retained_children.each(&.release)
        raise ex
      end
    end

    # Deterministically releases all child arrays and the optional validity bitmap.
    def release : Nil
      @children.each(&.release)
      @validity.try(&.release)
    end
  end

  # Streaming struct-level validity builder for `StructArray`.
  # Caller appends per-row validity (`append` / `append_valid` / `append_null`),
  # then supplies the completed equal-length child arrays to `#finish`.
  class StructArrayBuilder
    # Ordered list of struct child field names.
    getter field_names : Array(String)
    # Number of struct rows currently appended.
    getter length : Int32 = 0
    # Backing `MemoryPool` used for allocations.
    getter pool : MemoryPool

    @validity : ValidityBitmapBuilder

    # Creates a new `StructArrayBuilder` for the given `field_names`.
    def initialize(
      field_names : Array(String),
      initial_capacity : Int32 = 64,
      @pool : MemoryPool = MemoryPool.default,
    )
      @field_names = field_names.dup
      @validity = ValidityBitmapBuilder.new(initial_capacity, pool: @pool)
    end

    # Appends a struct row with validity bit `valid` (`true` = non-null, `false` = null).
    @[AlwaysInline]
    def append(valid : Bool = true) : Nil
      @validity.append(valid)
      @length += 1
    end

    # Appends a non-null struct row.
    @[AlwaysInline]
    def append_valid : Nil
      append(true)
    end

    # Appends a null struct row.
    @[AlwaysInline]
    def append_null : Nil
      append(false)
    end

    # Transfers ownership of `children` into the newly constructed `StructArray`.
    def finish(children : Array(ColumnArray), data_type : DataType? = nil) : StructArray
      len = @length
      @length = 0
      valid = @validity.finish
      begin
        StructArray.new(@field_names, children, len, valid, data_type)
      rescue ex
        valid.try(&.release)
        raise ex
      end
    end

    # Releases the internal validity builder and resets length to 0.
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
  #
  # ```
  # pool = Arrow::MemoryPool.new
  # mb = Arrow::MapArrayBuilder.new(2, pool: pool)
  # mb.append_map(2)
  # mb.append_null
  # keys = Arrow::Utf8ViewArray.from_values(["a", "b"], pool: pool)
  # vals = Arrow::Int64Array.from_values([1_i64, 2_i64], pool: pool)
  # map = mb.finish(keys, vals)
  # map.map_length(0) # => 2
  # map.release
  # ```
  class MapArray < ColumnArray
    # Logical `DataType::Map` descriptor for this array.
    getter data_type : DataType
    # Off-GC `Int32` offset buffer of length `>= offset + length + 1`.
    getter offsets : AlignedBuffer
    # Flat 2-field `StructArray<key, value>` holding concatenated map entries.
    getter entries : StructArray
    # Optional null-validity bitmap (`nil` when all map rows are valid).
    getter validity : ValidityBitmap?
    # Starting logical row offset into `#offsets` (non-zero after `#slice`).
    getter offset : Int32
    # Number of logical map rows in this array.
    getter length : Int32

    # Wraps `offsets`, 2-field `entries` struct array, and optional `validity` into a `MapArray`.
    # Raises `ValidationError` if the first or last offset is outside `entries`; `#validate!`
    # checks all of them.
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
      needed_bytes = (@offset.to_i64 + @length.to_i64 + 1_i64) * sizeof(Int32).to_i64
      if @offsets.byte_length < needed_bytes
        raise ArgumentError.new(
          "MapArray offsets buffer too small: #{@offsets.byte_length} bytes, need #{needed_bytes}"
        )
      end
      if (v = @validity) && v.length != @length
        raise ArgumentError.new("MapArray validity length #{v.length} != length #{@length}")
      end
      Offsets.check_ends(offsets_ptr, @length, @entries.length, "MapArray")
      @data_type = data_type || DataType.map(
        @entries.child(0).data_type,
        @entries.child(1).data_type,
        key_name: @entries.field_names[0],
        value_name: @entries.field_names[1]
      )
    end

    # Pointer to logical offset 0 of this (possibly sliced) MapArray.
    # Does not keep the array alive, see `Arrow.keep_alive`.
    @[AlwaysInline]
    def offsets_ptr : Pointer(Int32)
      @offsets.as_ptr(Int32) + @offset
    end

    # Returns the flat key `ColumnArray` (`entries.child(0)`).
    def keys : ColumnArray
      @entries.child(0)
    end

    # Returns the flat value `ColumnArray` (`entries.child(1)`).
    def values : ColumnArray
      @entries.child(1)
    end

    # Returns the `{start_index, end_index}` range into `#entries` for logical row `i`.
    # Raises `ValidationError` if the offsets of an array that has not been validated do not fit.
    def entry_range(i : Int32) : {Int32, Int32}
      if i < 0 || i >= @length
        raise IndexOutOfBoundsError.new("Index #{i} out of bounds for MapArray length #{@length}")
      end
      Offsets.range(offsets_ptr, i, @entries.length)
    end

    # Alias for `#entry_range`.
    def value_range(i : Int32) : {Int32, Int32}
      entry_range(i)
    end

    # Returns the number of key-value entries in map row `i` (`0` for null or empty maps).
    def map_length(i : Int32) : Int32
      if i < 0 || i >= @length
        raise IndexOutOfBoundsError.new("Index #{i} out of bounds for MapArray length #{@length}")
      end
      return 0 if null?(i)
      ptr = offsets_ptr
      ptr[i + 1] - ptr[i]
    end

    # Returns a zero-copy slice of `#entries` for row `i`.
    # Caller owns the returned `StructArray` handle and must `#release` it.
    def map_slice(i : Int32) : StructArray
      s, e = entry_range(i)
      @entries.slice(s, e - s)
    end

    # Returns a zero-copy slice of `#entries` for row `i`, or `nil` if row `i` is null.
    # Caller owns any non-nil returned `StructArray` handle and must `#release` it.
    def map_slice?(i : Int32) : StructArray?
      if i < 0 || i >= @length
        raise IndexOutOfBoundsError.new("Index #{i} out of bounds for MapArray length #{@length}")
      end
      return nil if null?(i)
      map_slice(i)
    end

    # Returns a zero-copy slice of `#keys` for map row `i`.
    # Caller owns the returned `ColumnArray` handle and must `#release` it.
    def keys_slice(i : Int32) : ColumnArray
      s, e = entry_range(i)
      keys.slice(s, e - s)
    end

    # Returns a zero-copy slice of `#values` for map row `i`.
    # Caller owns the returned `ColumnArray` handle and must `#release` it.
    def values_slice(i : Int32) : ColumnArray
      s, e = entry_range(i)
      values.slice(s, e - s)
    end

    # Returns a zero-copy slice of `len` map rows starting at `offset`.
    # Caller is responsible for calling `#release` on the returned array.
    def slice(offset : Int32, len : Int32) : MapArray
      if offset < 0 || len < 0 || offset.to_i64 + len.to_i64 > @length.to_i64
        raise IndexOutOfBoundsError.new(
          "MapArray slice [#{offset}, #{offset.to_i64 + len.to_i64}) out of bounds for length #{@length}"
        )
      end
      new_offset = @offset.to_i64 + offset.to_i64
      raise OverflowError.new("MapArray offset #{new_offset} exceeds Int32::MAX") if new_offset > Int32::MAX

      ret_offsets = @offsets.retain
      ret_entries : StructArray? = nil
      sliced_valid : ValidityBitmap? = nil
      begin
        ret_entries = @entries.retain
        sliced_valid = @validity.try(&.slice(offset, len))
        MapArray.new(ret_offsets, ret_entries, len, sliced_valid, new_offset.to_i32, @data_type)
      rescue ex
        sliced_valid.try(&.release)
        ret_entries.try(&.release)
        ret_offsets.release
        raise ex
      end
    end

    # Returns a new handle retaining offsets, entries, and the optional validity bitmap.
    def retain : MapArray
      ret_offsets = @offsets.retain
      ret_entries : StructArray? = nil
      ret_valid : ValidityBitmap? = nil
      begin
        ret_entries = @entries.retain
        ret_valid = @validity.try(&.retain)
        MapArray.new(ret_offsets, ret_entries, @length, ret_valid, @offset, @data_type)
      rescue ex
        ret_valid.try(&.release)
        ret_entries.try(&.release)
        ret_offsets.release
        raise ex
      end
    end

    # Deterministically releases the offsets buffer, entries struct array, and optional validity bitmap.
    def release : Nil
      @offsets.release
      @entries.release
      @validity.try(&.release)
    end
  end

  # Streaming offset & validity builder for `MapArray`.
  class MapArrayBuilder
    # Number of map rows currently appended.
    getter length : Int32 = 0
    # Cumulative entry offset written to the offsets buffer so far.
    getter current_offset : Int32 = 0
    # Backing `MemoryPool` used for allocations.
    getter pool : MemoryPool

    @offsets : TypedBufferBuilder(Int32)
    @validity : ValidityBitmapBuilder

    # Creates a new `MapArrayBuilder` pre-allocating space for `initial_capacity` map rows.
    def initialize(initial_capacity : Int32 = 64, @pool : MemoryPool = MemoryPool.default)
      raise ArgumentError.new("Negative MapArrayBuilder initial_capacity: #{initial_capacity}") if initial_capacity < 0
      cap = initial_capacity < Int32::MAX ? initial_capacity + 1 : Int32::MAX
      @offsets = TypedBufferBuilder(Int32).new(cap, pool: @pool)
      @validity = ValidityBitmapBuilder.new(initial_capacity, pool: @pool)
      @offsets.append(0_i32)
    end

    # Appends a non-null map row spanning `entry_count` key-value pairs.
    @[AlwaysInline]
    def append_map(entry_count : Int32) : Nil
      raise ArgumentError.new("Negative map entry_count: #{entry_count}") if entry_count < 0
      @offsets.append(0_i32) if @offsets.empty?
      next_offset = @current_offset.to_i64 + entry_count.to_i64
      raise OverflowError.new("MapArray offset #{next_offset} exceeds Int32::MAX") if next_offset > Int32::MAX
      # Growing may raise: do that before changing anything, so a failed append can be retried.
      @offsets.ensure_capacity(1)
      @validity.append(true)
      @current_offset = next_offset.to_i32
      @offsets.append(@current_offset)
      @length += 1
    end

    # Appends a null map row (advancing the offset by 0 entries).
    @[AlwaysInline]
    def append_null : Nil
      @offsets.append(0_i32) if @offsets.empty?
      @offsets.ensure_capacity(1)
      @validity.append(false)
      @offsets.append(@current_offset)
      @length += 1
    end

    # Transfers ownership of `entries` (`StructArray<key, value>`) into the new `MapArray`.
    # Builder may be safely reused after `#finish` without allocating until next append/finish.
    def finish(entries : StructArray, data_type : DataType? = nil) : MapArray
      if entries.length < @current_offset
        raise ArgumentError.new(
          "MapArray entries length #{entries.length} is smaller than final offset #{@current_offset}"
        )
      end
      @offsets.append(0_i32) if @offsets.empty?
      len = @length
      @length = 0
      @current_offset = 0
      offsets_buf = @offsets.finish
      valid : ValidityBitmap? = nil
      begin
        valid = @validity.finish
        MapArray.new(offsets_buf, entries, len, valid, 0, data_type)
      rescue ex
        valid.try(&.release)
        offsets_buf.release
        raise ex
      end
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

    # Releases all internal offset and validity buffers and resets this builder.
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
  #
  # ```
  # pool = Arrow::MemoryPool.new
  # raw = Arrow::Utf8ViewArray.from_values(["us", "eu", "us"], pool: pool)
  # dict = Arrow::DictionaryArray.encode(raw, pool: pool)
  # dict.dictionary_size    # => 2
  # dict.value_string_at(1) # => "eu"
  # dict.release
  # raw.release
  # ```
  class DictionaryArray < ColumnArray
    # Logical `DataType::Dictionary` descriptor for this array.
    getter data_type : DataType
    # Dense `Int32Array` of dictionary indices (one per logical row).
    getter keys : Int32Array
    # Deduplicated dictionary value `ColumnArray` indexed by `#keys`.
    getter values : ColumnArray
    # Optional key-level null-validity bitmap (`nil` when no key is null).
    getter validity : ValidityBitmap?

    # Creates a `DictionaryArray` from `keys`, dictionary `values`, and optional `validity`.
    # Keys are not checked against the dictionary size here; `#validate!` does that.
    def initialize(
      @keys : Int32Array,
      @values : ColumnArray,
      validity : ValidityBitmap? = nil,
      data_type : DataType? = nil,
    )
      if (v = validity) && v.length != @keys.length
        raise ArgumentError.new("DictionaryArray validity length #{v.length} != keys length #{@keys.length}")
      end
      if @values.empty? && !@keys.empty? && validity.nil? && @keys.validity.nil?
        raise ValidationError.new("DictionaryArray has #{@keys.length} keys but an empty dictionary")
      end
      @validity = if validity && (kv = @keys.validity)
                    combined = validity.bitwise_and(kv, @keys.values.pool)
                    validity.release
                    combined
                  elsif validity
                    validity
                  elsif kv = @keys.validity
                    kv.retain
                  else
                    nil
                  end
      @data_type = data_type || DataType.dictionary(@keys.data_type, @values.data_type)
    end

    # Internal constructor for `slice` and `retain` where `@validity` already
    # reflects any combined key validity without recomputing `bitwise_and`.
    protected def initialize(
      *,
      internal_keys @keys : Int32Array,
      @values : ColumnArray,
      @validity : ValidityBitmap?,
      @data_type : DataType,
    )
    end

    # Returns the number of logical rows in this dictionary array (`keys.length`).
    def length : Int32
      @keys.length
    end

    # Returns the number of entries in the backing dictionary (`values.length`).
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
    # Raises if row `i` is null or dictionary value at key is null; use `#value_string_at?` for nullable access.
    def value_string_at(i : Int32) : String
      if i < 0 || i >= length
        raise IndexOutOfBoundsError.new("Index #{i} out of bounds for DictionaryArray length #{length}")
      end
      raise ArgumentError.new("Row #{i} is null in DictionaryArray") if null?(i)
      dict = @values.as(Utf8ViewArray)
      k = @keys.raw_value(i)
      if k < 0 || k >= dict.length
        raise IndexOutOfBoundsError.new("Dictionary key #{k} out of bounds for dictionary size #{dict.length}")
      end
      raise ArgumentError.new("Dictionary value at key #{k} is null") if dict.null?(k)
      String.new(dict.raw_bytes(k))
    ensure
      Arrow.keep_alive(self)
    end

    # Nullable string lookup at row `i` (returns `nil` for both key-level and value-level nulls).
    def value_string_at?(i : Int32) : String?
      if i < 0 || i >= length
        raise IndexOutOfBoundsError.new("Index #{i} out of bounds for DictionaryArray length #{length}")
      end
      return nil if null?(i)
      dict = @values.as(Utf8ViewArray)
      k = @keys.raw_value(i)
      if k < 0 || k >= dict.length
        raise IndexOutOfBoundsError.new("Dictionary key #{k} out of bounds for dictionary size #{dict.length}")
      end
      return nil if dict.null?(k)
      String.new(dict.raw_bytes(k))
    ensure
      Arrow.keep_alive(self)
    end

    # Dictionary-encodes a `Utf8ViewArray` into a `DictionaryArray`.
    # Deduplicates strings via zero-copy `Bytes` hashing against the input buffers.
    # Places validity on `keys` per the Arrow columnar specification.
    def self.encode(
      utf8_array : Utf8ViewArray,
      pool : MemoryPool = MemoryPool.default,
    ) : DictionaryArray
      len = utf8_array.length
      keys_buf : AlignedBuffer? = AlignedBuffer.allocate(len.to_i64 * sizeof(Int32).to_i64, pool: pool, zero: false)
      dict_builder : Utf8ViewArrayBuilder? = nil
      keys_arr : Int32Array? = nil
      dict_values : Utf8ViewArray? = nil
      valid_bm : ValidityBitmap? = nil

      begin
        keys_ptr = keys_buf.not_nil!.as_ptr(Int32)
        dict_builder = Utf8ViewArrayBuilder.new(Math.min(len, 256), pool: pool)
        dict_map = Hash(Bytes, Int32).new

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

        valid_bm = utf8_array.validity.try(&.retain)
        kb = keys_buf.not_nil!
        keys_buf = nil
        keys_arr = Int32Array.new(kb, len, valid_bm)
        valid_bm = nil
        dict_values = dict_builder.finish
        DictionaryArray.new(keys_arr, dict_values)
      rescue ex
        dict_values.try(&.release)
        keys_arr.try(&.release)
        valid_bm.try(&.release)
        keys_buf.try(&.release)
        dict_builder.try(&.release)
        raise ex
      end
    ensure
      Arrow.keep_alive(keys_buf, utf8_array)
    end

    # Decodes this `DictionaryArray` back into a dense `Utf8ViewArray`.
    # Retains dictionary data buffers zero-copy and gathers 16-byte `StringView` slots.
    # Handles both key-level and dictionary value-level nulls.
    def decode_utf8(pool : MemoryPool = MemoryPool.default) : Utf8ViewArray
      dict = @values.as(Utf8ViewArray)
      len = length
      dict_len = dict.length
      out_views = AlignedBuffer.allocate(len.to_i64 * sizeof(StringView).to_i64, pool: pool, zero: false)
      retained_data = Array(AlignedBuffer).new(dict.data_buffers.size)
      out_valid : ValidityBitmap? = nil
      vb : ValidityBitmapBuilder? = nil

      begin
        out_ptr = out_views.as_ptr(StringView)
        dict_views = dict.views_ptr
        keys_ptr = @keys.values_ptr
        key_valid = @validity
        dict_valid = dict.validity

        if dict_valid
          vb = ValidityBitmapBuilder.new(len, pool: pool)
          len.times do |i|
            if key_valid && key_valid.null?(i)
              out_ptr[i] = StringView.new
              vb.append(false)
            else
              k = keys_ptr[i]
              if k < 0 || k >= dict_len
                raise IndexOutOfBoundsError.new("Dictionary key #{k} out of bounds for dictionary size #{dict_len}")
              end
              if dict_valid.null?(k)
                out_ptr[i] = StringView.new
                vb.append(false)
              else
                out_ptr[i] = dict_views[k]
                vb.append(true)
              end
            end
          end
          out_valid = vb.finish
        elsif key_valid
          len.times do |i|
            if key_valid.valid?(i)
              k = keys_ptr[i]
              if k < 0 || k >= dict_len
                raise IndexOutOfBoundsError.new("Dictionary key #{k} out of bounds for dictionary size #{dict_len}")
              end
              out_ptr[i] = dict_views[k]
            else
              out_ptr[i] = StringView.new
            end
          end
          out_valid = key_valid.retain
        else
          len.times do |i|
            k = keys_ptr[i]
            if k < 0 || k >= dict_len
              raise IndexOutOfBoundsError.new("Dictionary key #{k} out of bounds for dictionary size #{dict_len}")
            end
            out_ptr[i] = dict_views[k]
          end
        end

        dict.data_buffers.each { |b| retained_data << b.retain }
        Utf8ViewArray.new(out_views, retained_data, len, out_valid)
      rescue ex
        out_valid.try(&.release)
        vb.try(&.release)
        retained_data.each(&.release)
        out_views.release
        raise ex
      end
    ensure
      Arrow.keep_alive(self)
    end

    # Estimated uncompressed bytes / dictionary-encoded bytes ratio (> 1.0 indicates savings).
    def compression_ratio : Float64
      n = length
      return 1.0 if n == 0

      case vals = @values
      when Utf8ViewArray
        keys_ptr = @keys.values_ptr
        dict_views = vals.views_ptr
        dict_len = vals.length

        # Uncompressed Utf8View footprint: 16-byte view per row + outline bytes (> 12B)
        uncompressed = n.to_f64 * sizeof(StringView)
        n.times do |i|
          next if null?(i)
          k = keys_ptr[i]
          if k < 0 || k >= dict_len
            raise IndexOutOfBoundsError.new("Dictionary key #{k} out of bounds for dictionary size #{dict_len}")
          end
          next if vals.null?(k)
          str_len = dict_views[k].length
          uncompressed += str_len if str_len > StringView::INLINE_MAX_LEN
        end

        # Encoded footprint: Int32 keys + unique dictionary views + unique outline bytes
        encoded = n.to_f64 * sizeof(Int32) + dict_len.to_f64 * sizeof(StringView)
        dict_len.times do |d|
          next if vals.null?(d)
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
    ensure
      Arrow.keep_alive(self)
    end

    # Returns a zero-copy slice of `len` rows starting at `offset`.
    # Caller is responsible for calling `#release` on the returned array.
    def slice(offset : Int32, len : Int32) : DictionaryArray
      if offset < 0 || len < 0 || offset.to_i64 + len.to_i64 > length.to_i64
        raise IndexOutOfBoundsError.new(
          "DictionaryArray slice [#{offset}, #{offset.to_i64 + len.to_i64}) out of bounds for length #{length}"
        )
      end
      sliced_keys = @keys.slice(offset, len)
      ret_values : ColumnArray? = nil
      sliced_valid : ValidityBitmap? = nil
      begin
        ret_values = @values.retain
        sliced_valid = @validity.try(&.slice(offset, len))
        DictionaryArray.new(
          internal_keys: sliced_keys,
          values: ret_values,
          validity: sliced_valid,
          data_type: @data_type
        )
      rescue ex
        sliced_valid.try(&.release)
        ret_values.try(&.release)
        sliced_keys.release
        raise ex
      end
    end

    # Returns a new handle retaining keys, dictionary values, and the optional validity bitmap.
    def retain : DictionaryArray
      ret_keys = @keys.retain
      ret_values : ColumnArray? = nil
      ret_valid : ValidityBitmap? = nil
      begin
        ret_values = @values.retain
        ret_valid = @validity.try(&.retain)
        DictionaryArray.new(
          internal_keys: ret_keys,
          values: ret_values,
          validity: ret_valid,
          data_type: @data_type
        )
      rescue ex
        ret_valid.try(&.release)
        ret_values.try(&.release)
        ret_keys.release
        raise ex
      end
    end

    # Deterministically releases keys, dictionary values, and the optional validity bitmap.
    def release : Nil
      @keys.release
      @values.release
      @validity.try(&.release)
    end
  end
end
