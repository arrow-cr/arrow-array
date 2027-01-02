require "./array"

module Arrow
  # Arrow 8-byte `Interval(DayTime)` payload: `{days : Int32, milliseconds : Int32}`.
  #
  # Ordering via `Comparable` is lexicographical (field-by-field) on
  # `(days, milliseconds)`, NOT calendar-normalized duration.
  struct IntervalDayTime
    include Comparable(IntervalDayTime)

    # Signed 32-bit day component.
    getter days : Int32
    # Signed 32-bit millisecond component.
    getter milliseconds : Int32

    # Creates an `IntervalDayTime` from `days` and `milliseconds`.
    def initialize(@days : Int32 = 0_i32, @milliseconds : Int32 = 0_i32)
    end

    # Alias for `#milliseconds`.
    def ms : Int32
      @milliseconds
    end

    # Returns a zero `IntervalDayTime` (`0d 0ms`).
    def self.zero : IntervalDayTime
      new(0_i32, 0_i32)
    end

    # Packs `{days, milliseconds}` into a single `Int64` matching Arrow's little-endian layout.
    def to_i64 : Int64
      (@days.to_u32!.to_u64 | (@milliseconds.to_u32!.to_u64 << 32)).to_i64!
    end

    # Unpacks a little-endian `Int64` Arrow `DayTime` payload into an `IntervalDayTime`.
    def self.from_i64(raw : Int64) : IntervalDayTime
      u = raw.to_u64!
      days = (u & 0xFFFF_FFFF_u64).to_u32!.to_i32!
      ms = (u >> 32).to_u32!.to_i32!
      new(days, ms)
    end

    # Widens this interval losslessly to an `IntervalMonthDayNano` (`months = 0`).
    def to_month_day_nano : IntervalMonthDayNano
      IntervalMonthDayNano.new(0_i32, @days, @milliseconds.to_i64 * 1_000_000_i64)
    end

    # Returns `true` if both `days` and `milliseconds` are equal.
    def ==(other : IntervalDayTime) : Bool
      @days == other.days && @milliseconds == other.milliseconds
    end

    # Lexicographical comparison by `(days, milliseconds)`.
    def <=>(other : IntervalDayTime) : Int32
      cmp = @days <=> other.days
      cmp != 0 ? cmp : (@milliseconds <=> other.milliseconds)
    end

    # Writes a human-readable representation (`"<days>d <milliseconds>ms"`) to `io`.
    def to_s(io : IO) : Nil
      io << @days << "d " << @milliseconds << "ms"
    end
  end

  # Arrow 16-byte `Interval(MonthDayNano)` payload: `{months : Int32, days : Int32, nanoseconds : Int64}`.
  #
  # Ordering via `Comparable` is lexicographical (field-by-field) on
  # `(months, days, nanoseconds)`, NOT calendar-normalized duration.
  struct IntervalMonthDayNano
    include Comparable(IntervalMonthDayNano)

    # Signed 32-bit calendar months component.
    getter months : Int32
    # Signed 32-bit days component.
    getter days : Int32
    # Signed 64-bit nanoseconds component.
    getter nanoseconds : Int64

    # Creates an `IntervalMonthDayNano` from `months`, `days`, and `nanoseconds`.
    def initialize(@months : Int32 = 0_i32, @days : Int32 = 0_i32, @nanoseconds : Int64 = 0_i64)
    end

    # Alias for `#nanoseconds`.
    def nanos : Int64
      @nanoseconds
    end

    # Returns a zero `IntervalMonthDayNano` (`0m 0d 0ns`).
    def self.zero : IntervalMonthDayNano
      new(0_i32, 0_i32, 0_i64)
    end

    # Component-wise wrapping addition of two intervals.
    def +(other : IntervalMonthDayNano) : IntervalMonthDayNano
      IntervalMonthDayNano.new(
        @months &+ other.months,
        @days &+ other.days,
        @nanoseconds &+ other.nanoseconds
      )
    end

    # Component-wise wrapping subtraction of two intervals.
    def -(other : IntervalMonthDayNano) : IntervalMonthDayNano
      IntervalMonthDayNano.new(
        @months &- other.months,
        @days &- other.days,
        @nanoseconds &- other.nanoseconds
      )
    end

    # Component-wise wrapping negation of this interval.
    def - : IntervalMonthDayNano
      IntervalMonthDayNano.new(0_i32 &- @months, 0_i32 &- @days, 0_i64 &- @nanoseconds)
    end

    # Returns `true` if `months`, `days`, and `nanoseconds` are all equal.
    def ==(other : IntervalMonthDayNano) : Bool
      @months == other.months && @days == other.days && @nanoseconds == other.nanoseconds
    end

    # Lexicographical comparison by `(months, days, nanoseconds)`.
    def <=>(other : IntervalMonthDayNano) : Int32
      cmp = @months <=> other.months
      return cmp if cmp != 0
      cmp = @days <=> other.days
      return cmp if cmp != 0
      @nanoseconds <=> other.nanoseconds
    end

    # Writes a human-readable representation (`"<months>m <days>d <nanoseconds>ns"`) to `io`.
    def to_s(io : IO) : Nil
      io << @months << "m " << @days << "d " << @nanoseconds << "ns"
    end
  end

  # Layout invariants verified at load time (constant-folded by LLVM).
  raise "IntervalDayTime must be 8 bytes, got #{sizeof(IntervalDayTime)}" unless sizeof(IntervalDayTime) == 8
  raise "IntervalMonthDayNano must be 16 bytes, got #{sizeof(IntervalMonthDayNano)}" unless sizeof(IntervalMonthDayNano) == 16

  # Arrow-compatible `Interval` column supporting all three Arrow interval units:
  # - `IntervalUnit::YearMonth`: 4-byte `Int32` months
  # - `IntervalUnit::DayTime`: 8-byte `{days : Int32, milliseconds : Int32}` (`IntervalDayTime` / `Int64`)
  # - `IntervalUnit::MonthDayNano`: 16-byte `{months : Int32, days : Int32, nanoseconds : Int64}` (`IntervalMonthDayNano`)
  #
  # ```
  # pool = Arrow::MemoryPool.new
  # arr = Arrow::IntervalArray.from_year_month([12_i32, nil, 6_i32], pool: pool)
  # arr.year_month_at(0) # => 12
  # arr.release
  # ```
  class IntervalArray < ColumnArray
    include ArrayElements(IntervalMonthDayNano?)

    # Logical `DataType::Interval(unit)` descriptor for this array.
    getter data_type : DataType
    # Backing 64-byte aligned buffer holding `length` contiguous interval payloads.
    getter values : AlignedBuffer
    # Optional null-validity bitmap (`nil` when all elements are valid).
    getter validity : ValidityBitmap?
    # Number of logical elements in this array.
    getter length : Int32

    # Returns the `IntervalUnit` (`YearMonth`, `DayTime`, or `MonthDayNano`) of this array.
    def unit : IntervalUnit
      @data_type.interval_unit || IntervalUnit::MonthDayNano
    end

    # Returns the fixed element byte width (`4` for `YearMonth`, `8` for `DayTime`, `16` for `MonthDayNano`).
    def byte_width : Int32
      case unit
      when .year_month?     then 4
      when .day_time?       then 8
      when .month_day_nano? then 16
      else                       16
      end
    end

    # Builds a `YearMonth` `IntervalArray` from an enumerable of nullable month counts (`Int32?`).
    def self.from_year_month(
      items : Enumerable(Int32?),
      pool : MemoryPool = MemoryPool.default,
    ) : IntervalArray
      arr = items.is_a?(Array(Int32?)) ? items : items.to_a
      len = arr.size
      buf = AlignedBuffer.allocate(len.to_i64 * 4_i64, pool: pool, zero: true)
      vb = ValidityBitmapBuilder.new(len, pool: pool)
      valid : ValidityBitmap? = nil
      begin
        ptr = buf.as_ptr(Int32)
        arr.each_with_index do |v, i|
          if v.nil?
            vb.append(false)
          else
            ptr[i] = v
            vb.append(true)
          end
        end
        valid = vb.finish
        new(buf, len, valid, DataType.interval(IntervalUnit::YearMonth))
      rescue ex
        valid.try(&.release)
        vb.release
        buf.release
        raise ex
      end
    end

    # Builds a `DayTime` `IntervalArray` from an enumerable of nullable `IntervalDayTime?` values.
    def self.from_day_time(
      items : Enumerable(IntervalDayTime?),
      pool : MemoryPool = MemoryPool.default,
    ) : IntervalArray
      arr = items.is_a?(Array(IntervalDayTime?)) ? items : items.to_a
      len = arr.size
      buf = AlignedBuffer.allocate(len.to_i64 * 8_i64, pool: pool, zero: true)
      vb = ValidityBitmapBuilder.new(len, pool: pool)
      valid : ValidityBitmap? = nil
      begin
        ptr = buf.as_ptr(IntervalDayTime)
        arr.each_with_index do |v, i|
          if v.nil?
            vb.append(false)
          else
            ptr[i] = v
            vb.append(true)
          end
        end
        valid = vb.finish
        new(buf, len, valid, DataType.interval(IntervalUnit::DayTime))
      rescue ex
        valid.try(&.release)
        vb.release
        buf.release
        raise ex
      end
    end

    # Builds a `DayTime` `IntervalArray` from an enumerable of nullable packed `Int64?` values.
    def self.from_day_time_i64(
      items : Enumerable(Int64?),
      pool : MemoryPool = MemoryPool.default,
    ) : IntervalArray
      arr = items.is_a?(Array(Int64?)) ? items : items.to_a
      len = arr.size
      buf = AlignedBuffer.allocate(len.to_i64 * 8_i64, pool: pool, zero: true)
      vb = ValidityBitmapBuilder.new(len, pool: pool)
      valid : ValidityBitmap? = nil
      begin
        ptr = buf.as_ptr(Int64)
        arr.each_with_index do |v, i|
          if v.nil?
            vb.append(false)
          else
            ptr[i] = v
            vb.append(true)
          end
        end
        valid = vb.finish
        new(buf, len, valid, DataType.interval(IntervalUnit::DayTime))
      rescue ex
        valid.try(&.release)
        vb.release
        buf.release
        raise ex
      end
    end

    # Builds a `MonthDayNano` `IntervalArray` from an enumerable of nullable `IntervalMonthDayNano?` values.
    def self.from_month_day_nano(
      items : Enumerable(IntervalMonthDayNano?),
      pool : MemoryPool = MemoryPool.default,
    ) : IntervalArray
      arr = items.is_a?(Array(IntervalMonthDayNano?)) ? items : items.to_a
      len = arr.size
      buf = AlignedBuffer.allocate(len.to_i64 * 16_i64, pool: pool, zero: true)
      vb = ValidityBitmapBuilder.new(len, pool: pool)
      valid : ValidityBitmap? = nil
      begin
        ptr = buf.as_ptr(IntervalMonthDayNano)
        arr.each_with_index do |v, i|
          if v.nil?
            vb.append(false)
          else
            ptr[i] = v
            vb.append(true)
          end
        end
        valid = vb.finish
        new(buf, len, valid, DataType.interval(IntervalUnit::MonthDayNano))
      rescue ex
        valid.try(&.release)
        vb.release
        buf.release
        raise ex
      end
    end

    # Wraps an off-GC `values` buffer of `length` intervals with optional `validity` and `data_type`.
    def initialize(
      @values : AlignedBuffer,
      @length : Int32,
      @validity : ValidityBitmap? = nil,
      @data_type : DataType = DataType.interval(IntervalUnit::MonthDayNano),
    )
      unless @data_type.interval?
        raise TypeError.new("IntervalArray requires DataType::Interval, got #{@data_type}")
      end
      raise ArgumentError.new("Negative IntervalArray length: #{@length}") if @length < 0
      needed_bytes = @length.to_i64 * byte_width.to_i64
      if @values.byte_length < needed_bytes
        raise ArgumentError.new(
          "IntervalArray values buffer too small: #{@values.byte_length} bytes, need #{needed_bytes}"
        )
      end
      if (v = @validity) && v.length != @length
        raise ArgumentError.new("IntervalArray validity length #{v.length} != length #{@length}")
      end
    end

    # Returns a raw `Pointer(Int32)` view of the buffer for `YearMonth` intervals.
    @[AlwaysInline]
    def year_month_ptr : Pointer(Int32)
      @values.as_ptr(Int32)
    end

    # Returns a raw `Pointer(IntervalDayTime)` view of the buffer for `DayTime` intervals.
    @[AlwaysInline]
    def day_time_ptr : Pointer(IntervalDayTime)
      @values.as_ptr(IntervalDayTime)
    end

    # Returns a raw packed `Pointer(Int64)` view of the buffer for `DayTime` intervals.
    @[AlwaysInline]
    def day_time_i64_ptr : Pointer(Int64)
      @values.as_ptr(Int64)
    end

    # Returns a raw `Pointer(IntervalMonthDayNano)` view of the buffer for `MonthDayNano` intervals.
    @[AlwaysInline]
    def month_day_nano_ptr : Pointer(IntervalMonthDayNano)
      @values.as_ptr(IntervalMonthDayNano)
    end

    # Returns the raw `Int32` month count at `index` without null or unit checks.
    @[AlwaysInline]
    def raw_year_month(index : Int32) : Int32
      year_month_ptr[index]
    end

    # Returns the raw `IntervalDayTime` at `index` without null or unit checks.
    @[AlwaysInline]
    def raw_day_time(index : Int32) : IntervalDayTime
      day_time_ptr[index]
    end

    # Returns the raw packed `Int64` `DayTime` payload at `index` without null or unit checks.
    @[AlwaysInline]
    def raw_day_time_i64(index : Int32) : Int64
      day_time_i64_ptr[index]
    end

    # Returns the raw `IntervalMonthDayNano` at `index` without null or unit checks.
    @[AlwaysInline]
    def raw_month_day_nano(index : Int32) : IntervalMonthDayNano
      month_day_nano_ptr[index]
    end

    # Bounds- and unit-checked `YearMonth` lookup at `index`, returning `nil` if null.
    def year_month_at(index : Int32) : Int32?
      check_bounds!(index)
      raise TypeError.new("Expected Interval(YearMonth), got #{@data_type}") unless unit.year_month?
      return nil if null?(index)
      year_month_ptr[index]
    end

    # Bounds- and unit-checked `DayTime` lookup at `index`, returning `nil` if null.
    def day_time_at(index : Int32) : IntervalDayTime?
      check_bounds!(index)
      raise TypeError.new("Expected Interval(DayTime), got #{@data_type}") unless unit.day_time?
      return nil if null?(index)
      day_time_ptr[index]
    end

    # Bounds- and unit-checked `MonthDayNano` lookup at `index`, returning `nil` if null.
    def month_day_nano_at(index : Int32) : IntervalMonthDayNano?
      check_bounds!(index)
      raise TypeError.new("Expected Interval(MonthDayNano), got #{@data_type}") unless unit.month_day_nano?
      return nil if null?(index)
      month_day_nano_ptr[index]
    end

    # Unified lossless representation as `IntervalMonthDayNano?` for any interval unit.
    @[AlwaysInline]
    def unsafe_fetch(index : Int) : IntervalMonthDayNano?
      i = index.to_i32!
      return nil if null?(i)
      case unit
      when .year_month?
        IntervalMonthDayNano.new(year_month_ptr[i], 0_i32, 0_i64)
      when .day_time?
        day_time_ptr[i].to_month_day_nano
      when .month_day_nano?
        month_day_nano_ptr[i]
      end
    end

    # Materializes all elements into an `Array(IntervalMonthDayNano?)`.
    def to_a : Array(IntervalMonthDayNano?)
      v = @validity
      case unit
      when .year_month?
        ptr = year_month_ptr
        if v
          Array(IntervalMonthDayNano?).new(@length) { |i| v.valid?(i) ? IntervalMonthDayNano.new(ptr[i], 0_i32, 0_i64) : nil }
        else
          Array(IntervalMonthDayNano?).new(@length) { |i| IntervalMonthDayNano.new(ptr[i], 0_i32, 0_i64) }
        end
      when .day_time?
        ptr = day_time_ptr
        if v
          Array(IntervalMonthDayNano?).new(@length) { |i| v.valid?(i) ? ptr[i].to_month_day_nano : nil }
        else
          Array(IntervalMonthDayNano?).new(@length) { |i| ptr[i].to_month_day_nano }
        end
      else
        ptr = month_day_nano_ptr
        if v
          Array(IntervalMonthDayNano?).new(@length) { |i| v.valid?(i) ? ptr[i] : nil }
        else
          Array(IntervalMonthDayNano?).new(@length) { |i| ptr[i] }
        end
      end
    ensure
      Arrow.keep_alive(self)
    end

    # Returns a zero-copy slice of `len` elements starting at `offset`.
    # Caller is responsible for calling `#release` on the returned array.
    def slice(offset : Int32, len : Int32) : IntervalArray
      if offset < 0 || len < 0 || offset.to_i64 + len.to_i64 > @length.to_i64
        raise IndexOutOfBoundsError.new("Slice [#{offset}, #{offset.to_i64 + len.to_i64}) out of bounds for length #{@length}")
      end
      bw = byte_width.to_i64
      sliced_vals = @values.slice(offset.to_i64 * bw, len.to_i64 * bw)
      sliced_valid : ValidityBitmap? = nil
      begin
        sliced_valid = @validity.try(&.slice(offset, len))
        IntervalArray.new(sliced_vals, len, sliced_valid, @data_type)
      rescue ex
        sliced_valid.try(&.release)
        sliced_vals.release
        raise ex
      end
    end

    # Returns a new handle sharing the underlying value buffer and validity bitmap (increments refcounts).
    def retain : IntervalArray
      ret_vals = @values.retain
      ret_valid : ValidityBitmap? = nil
      begin
        ret_valid = @validity.try(&.retain)
        IntervalArray.new(ret_vals, @length, ret_valid, @data_type)
      rescue ex
        ret_valid.try(&.release)
        ret_vals.release
        raise ex
      end
    end

    # Deterministically releases the underlying value buffer and optional validity bitmap.
    def release : Nil
      @values.release
      @validity.try(&.release)
    end

    # Raises `Arrow::IndexOutOfBoundsError` unless `0 <= index < @length`.
    private def check_bounds!(index : Int32) : Nil
      if index < 0 || index >= @length
        raise IndexOutOfBoundsError.new("Index #{index} out of bounds for length #{@length}")
      end
    end
  end

  # Streaming builder for `IntervalArray`.
  class IntervalArrayBuilder
    # Number of milliseconds in a standard 24-hour day (`86_400_000`).
    MS_PER_DAY = 86_400_000_i64

    # Number of interval elements currently appended.
    getter length : Int32 = 0
    # Backing `MemoryPool` used for allocations.
    getter pool : MemoryPool
    # `DataType::Interval(unit)` descriptor for the finished array.
    getter data_type : DataType

    @ym_values : TypedBufferBuilder(Int32)? = nil
    @dt_values : TypedBufferBuilder(IntervalDayTime)? = nil
    @mdn_values : TypedBufferBuilder(IntervalMonthDayNano)? = nil
    @validity : ValidityBitmapBuilder

    # Creates a new `IntervalArrayBuilder` for the given `IntervalUnit`.
    def initialize(
      unit : IntervalUnit = IntervalUnit::MonthDayNano,
      initial_capacity : Int32 = 64,
      @pool : MemoryPool = MemoryPool.default,
    )
      @data_type = DataType.interval(unit)
      case unit
      when .year_month?
        @ym_values = TypedBufferBuilder(Int32).new(initial_capacity, pool: @pool)
      when .day_time?
        @dt_values = TypedBufferBuilder(IntervalDayTime).new(initial_capacity, pool: @pool)
      when .month_day_nano?
        @mdn_values = TypedBufferBuilder(IntervalMonthDayNano).new(initial_capacity, pool: @pool)
      end
      @validity = ValidityBitmapBuilder.new(initial_capacity, pool: @pool)
    end

    # Returns the `IntervalUnit` targeted by this builder.
    def unit : IntervalUnit
      @data_type.interval_unit || IntervalUnit::MonthDayNano
    end

    # Appends a `YearMonth` month count (raises `TypeError` for other units).
    def append_year_month(months : Int32) : Nil
      raise TypeError.new("Expected Interval(YearMonth), got #{@data_type}") unless unit.year_month?
      push(@ym_values, months, true)
    end

    # Appends an `IntervalDayTime` value (raises `TypeError` for other units).
    def append_day_time(value : IntervalDayTime) : Nil
      raise TypeError.new("Expected Interval(DayTime), got #{@data_type}") unless unit.day_time?
      push(@dt_values, value, true)
    end

    # Appends a packed `Int64` `DayTime` payload (raises `TypeError` for other units).
    def append_day_time_i64(value : Int64) : Nil
      raise TypeError.new("Expected Interval(DayTime), got #{@data_type}") unless unit.day_time?
      push(@dt_values, IntervalDayTime.from_i64(value), true)
    end

    # Appends an `IntervalMonthDayNano` value (raises `TypeError` for other units).
    def append_month_day_nano(value : IntervalMonthDayNano) : Nil
      raise TypeError.new("Expected Interval(MonthDayNano), got #{@data_type}") unless unit.month_day_nano?
      push(@mdn_values, value, true)
    end

    # Appends an `IntervalMonthDayNano`, converting it into this builder's target `#unit`.
    # Raises `CastError` if a non-zero component has no equivalent in that unit
    # (months in `DayTime`; days or nanoseconds in `YearMonth`). `DayTime` truncates
    # nanoseconds to whole milliseconds.
    def append(value : IntervalMonthDayNano) : Nil
      case unit
      when .year_month?
        if value.days != 0 || value.nanoseconds != 0
          raise CastError.new("Interval #{value} has day/time components and cannot be stored as YearMonth")
        end
        append_year_month(value.months)
      when .day_time?
        if value.months != 0
          raise CastError.new("Interval #{value} has months and cannot be stored as DayTime")
        end
        # Fold whole days out of nanoseconds before narrowing remaining ms to Int32
        # so intervals >= 24.85 days never overflow Int32.
        total_ms = value.nanoseconds.tdiv(1_000_000_i64)
        extra_days = total_ms.tdiv(MS_PER_DAY)
        rem_ms = total_ms.remainder(MS_PER_DAY)
        total_days = value.days.to_i64 + extra_days
        if total_days < Int32::MIN || total_days > Int32::MAX
          raise OverflowError.new("DayTime interval days #{total_days} overflows Int32")
        end
        append_day_time(IntervalDayTime.new(total_days.to_i32, rem_ms.to_i32))
      when .month_day_nano?
        append_month_day_nano(value)
      end
    end

    # Appends a null interval entry.
    def append_null : Nil
      case unit
      when .year_month?
        push(@ym_values, 0_i32, false)
      when .day_time?
        push(@dt_values, IntervalDayTime.zero, false)
      when .month_day_nano?
        push(@mdn_values, IntervalMonthDayNano.zero, false)
      end
    end

    # Growing may raise: that happens before anything changes, so a failed append can be retried.
    @[AlwaysInline]
    private def push(values : TypedBufferBuilder(T)?, value : T, valid : Bool) : Nil forall T
      builder = values.not_nil!
      builder.ensure_capacity(1)
      @validity.append(valid)
      builder.append(value)
      @length += 1
    end

    # Finalizes the builder, transferring buffer ownership to a new `IntervalArray`.
    def finish : IntervalArray
      len = @length
      @length = 0
      vals = case unit
             when .year_month?     then @ym_values.not_nil!.finish
             when .day_time?       then @dt_values.not_nil!.finish
             when .month_day_nano? then @mdn_values.not_nil!.finish
             else                       @mdn_values.not_nil!.finish
             end
      valid : ValidityBitmap? = nil
      begin
        valid = @validity.finish
        IntervalArray.new(vals, len, valid, @data_type)
      rescue ex
        valid.try(&.release)
        vals.release
        raise ex
      end
    end

    # Releases all internal buffers and resets this builder to empty.
    def release : Nil
      @ym_values.try(&.release)
      @dt_values.try(&.release)
      @mdn_values.try(&.release)
      @validity.release
      @length = 0
    end
  end
end
