require "./array"

module Arrow
  # Arrow 8-byte `Interval(DayTime)` payload: `{days : Int32, milliseconds : Int32}`.
  struct IntervalDayTime
    getter days : Int32
    getter milliseconds : Int32

    def initialize(@days : Int32 = 0_i32, @milliseconds : Int32 = 0_i32)
    end

    def ms : Int32
      @milliseconds
    end

    def self.zero : IntervalDayTime
      new(0_i32, 0_i32)
    end

    # Packs `{days, milliseconds}` into a single `Int64` matching Arrow's little-endian layout.
    def to_i64 : Int64
      (@days.to_u32!.to_u64 | (@milliseconds.to_u32!.to_u64 << 32)).to_i64!
    end

    def self.from_i64(raw : Int64) : IntervalDayTime
      u = raw.to_u64!
      days = (u & 0xFFFF_FFFF_u64).to_u32!.to_i32!
      ms = (u >> 32).to_u32!.to_i32!
      new(days, ms)
    end

    def to_month_day_nano : IntervalMonthDayNano
      IntervalMonthDayNano.new(0_i32, @days, @milliseconds.to_i64 * 1_000_000_i64)
    end

    def ==(other : IntervalDayTime) : Bool
      @days == other.days && @milliseconds == other.milliseconds
    end

    def <=>(other : IntervalDayTime) : Int32
      cmp = @days <=> other.days
      cmp != 0 ? cmp : (@milliseconds <=> other.milliseconds)
    end

    def to_s(io : IO) : Nil
      io << @days << "d " << @milliseconds << "ms"
    end
  end

  # Arrow 16-byte `Interval(MonthDayNano)` payload: `{months : Int32, days : Int32, nanoseconds : Int64}`.
  struct IntervalMonthDayNano
    getter months : Int32
    getter days : Int32
    getter nanoseconds : Int64

    def initialize(@months : Int32 = 0_i32, @days : Int32 = 0_i32, @nanoseconds : Int64 = 0_i64)
    end

    def nanos : Int64
      @nanoseconds
    end

    def self.zero : IntervalMonthDayNano
      new(0_i32, 0_i32, 0_i64)
    end

    def +(other : IntervalMonthDayNano) : IntervalMonthDayNano
      IntervalMonthDayNano.new(
        @months &+ other.months,
        @days &+ other.days,
        @nanoseconds &+ other.nanoseconds
      )
    end

    def -(other : IntervalMonthDayNano) : IntervalMonthDayNano
      IntervalMonthDayNano.new(
        @months &- other.months,
        @days &- other.days,
        @nanoseconds &- other.nanoseconds
      )
    end

    def - : IntervalMonthDayNano
      IntervalMonthDayNano.new(0_i32 &- @months, 0_i32 &- @days, 0_i64 &- @nanoseconds)
    end

    def ==(other : IntervalMonthDayNano) : Bool
      @months == other.months && @days == other.days && @nanoseconds == other.nanoseconds
    end

    def <=>(other : IntervalMonthDayNano) : Int32
      cmp = @months <=> other.months
      return cmp if cmp != 0
      cmp = @days <=> other.days
      return cmp if cmp != 0
      @nanoseconds <=> other.nanoseconds
    end

    def to_s(io : IO) : Nil
      io << @months << "m " << @days << "d " << @nanoseconds << "ns"
    end
  end

  # Arrow-compatible `Interval` column supporting all three Arrow interval units:
  # - `IntervalUnit::YearMonth`: 4-byte `Int32` months
  # - `IntervalUnit::DayTime`: 8-byte `{days : Int32, milliseconds : Int32}` (`IntervalDayTime` / `Int64`)
  # - `IntervalUnit::MonthDayNano`: 16-byte `{months : Int32, days : Int32, nanoseconds : Int64}` (`IntervalMonthDayNano`)
  class IntervalArray < ColumnArray
    getter data_type : DataType
    getter values : AlignedBuffer
    getter validity : ValidityBitmap?
    getter length : Int32

    def unit : IntervalUnit
      @data_type.interval_unit || IntervalUnit::MonthDayNano
    end

    def byte_width : Int32
      case unit
      when .year_month?     then 4
      when .day_time?       then 8
      when .month_day_nano? then 16
      else                       16
      end
    end

    def self.from_year_month(
      items : Enumerable(Int32?),
      pool : MemoryPool = MemoryPool.default,
    ) : IntervalArray
      arr = items.is_a?(Array(Int32?)) ? items : items.to_a
      len = arr.size
      buf = AlignedBuffer.allocate(len.to_i64 * 4, pool: pool, zero: true)
      vb = ValidityBitmapBuilder.new(len, pool: pool)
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
        new(buf, len, vb.finish, DataType.interval(IntervalUnit::YearMonth))
      rescue ex
        vb.release
        buf.release
        raise ex
      end
    end

    def self.from_day_time(
      items : Enumerable(IntervalDayTime?),
      pool : MemoryPool = MemoryPool.default,
    ) : IntervalArray
      arr = items.is_a?(Array(IntervalDayTime?)) ? items : items.to_a
      len = arr.size
      buf = AlignedBuffer.allocate(len.to_i64 * 8, pool: pool, zero: true)
      vb = ValidityBitmapBuilder.new(len, pool: pool)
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
        new(buf, len, vb.finish, DataType.interval(IntervalUnit::DayTime))
      rescue ex
        vb.release
        buf.release
        raise ex
      end
    end

    def self.from_day_time_i64(
      items : Enumerable(Int64?),
      pool : MemoryPool = MemoryPool.default,
    ) : IntervalArray
      arr = items.is_a?(Array(Int64?)) ? items : items.to_a
      len = arr.size
      buf = AlignedBuffer.allocate(len.to_i64 * 8, pool: pool, zero: true)
      vb = ValidityBitmapBuilder.new(len, pool: pool)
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
        new(buf, len, vb.finish, DataType.interval(IntervalUnit::DayTime))
      rescue ex
        vb.release
        buf.release
        raise ex
      end
    end

    def self.from_month_day_nano(
      items : Enumerable(IntervalMonthDayNano?),
      pool : MemoryPool = MemoryPool.default,
    ) : IntervalArray
      arr = items.is_a?(Array(IntervalMonthDayNano?)) ? items : items.to_a
      len = arr.size
      buf = AlignedBuffer.allocate(len.to_i64 * 16, pool: pool, zero: true)
      vb = ValidityBitmapBuilder.new(len, pool: pool)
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
        new(buf, len, vb.finish, DataType.interval(IntervalUnit::MonthDayNano))
      rescue ex
        vb.release
        buf.release
        raise ex
      end
    end

    def initialize(
      @values : AlignedBuffer,
      @length : Int32,
      @validity : ValidityBitmap? = nil,
      @data_type : DataType = DataType.interval(IntervalUnit::MonthDayNano),
    )
      unless @data_type.interval?
        raise TypeError.new("IntervalArray requires DataType::Interval, got #{@data_type}")
      end
    end

    @[AlwaysInline]
    def year_month_ptr : Pointer(Int32)
      @values.as_ptr(Int32)
    end

    @[AlwaysInline]
    def day_time_ptr : Pointer(IntervalDayTime)
      @values.as_ptr(IntervalDayTime)
    end

    @[AlwaysInline]
    def day_time_i64_ptr : Pointer(Int64)
      @values.as_ptr(Int64)
    end

    @[AlwaysInline]
    def month_day_nano_ptr : Pointer(IntervalMonthDayNano)
      @values.as_ptr(IntervalMonthDayNano)
    end

    @[AlwaysInline]
    def raw_year_month(index : Int32) : Int32
      year_month_ptr[index]
    end

    @[AlwaysInline]
    def raw_day_time(index : Int32) : IntervalDayTime
      day_time_ptr[index]
    end

    @[AlwaysInline]
    def raw_day_time_i64(index : Int32) : Int64
      day_time_i64_ptr[index]
    end

    @[AlwaysInline]
    def raw_month_day_nano(index : Int32) : IntervalMonthDayNano
      month_day_nano_ptr[index]
    end

    def year_month_at(index : Int32) : Int32?
      check_bounds!(index)
      raise TypeError.new("Expected Interval(YearMonth), got #{@data_type}") unless unit.year_month?
      return nil if null?(index)
      year_month_ptr[index]
    end

    def day_time_at(index : Int32) : IntervalDayTime?
      check_bounds!(index)
      raise TypeError.new("Expected Interval(DayTime), got #{@data_type}") unless unit.day_time?
      return nil if null?(index)
      day_time_ptr[index]
    end

    def month_day_nano_at(index : Int32) : IntervalMonthDayNano?
      check_bounds!(index)
      raise TypeError.new("Expected Interval(MonthDayNano), got #{@data_type}") unless unit.month_day_nano?
      return nil if null?(index)
      month_day_nano_ptr[index]
    end

    # Unified lossless representation as `IntervalMonthDayNano?` for any interval unit.
    def [](index : Int32) : IntervalMonthDayNano?
      check_bounds!(index)
      return nil if null?(index)
      case unit
      when .year_month?
        IntervalMonthDayNano.new(year_month_ptr[index], 0_i32, 0_i64)
      when .day_time?
        day_time_ptr[index].to_month_day_nano
      when .month_day_nano?
        month_day_nano_ptr[index]
      end
    end

    def to_a : Array(IntervalMonthDayNano?)
      Array(IntervalMonthDayNano?).new(@length) { |i| self[i] }
    end

    def slice(offset : Int32, len : Int32) : IntervalArray
      if offset < 0 || len < 0 || offset + len > @length
        raise IndexOutOfBoundsError.new("Slice [#{offset}, #{offset + len}) out of bounds for length #{@length}")
      end
      bw = byte_width.to_i64
      IntervalArray.new(
        @values.slice(offset.to_i64 * bw, len.to_i64 * bw),
        len,
        @validity.try(&.slice(offset, len)),
        @data_type
      )
    end

    def retain : IntervalArray
      IntervalArray.new(@values.retain, @length, @validity.try(&.retain), @data_type)
    end

    def release : Nil
      @values.release
      @validity.try(&.release)
    end

    private def check_bounds!(index : Int32) : Nil
      if index < 0 || index >= @length
        raise IndexOutOfBoundsError.new("Index #{index} out of bounds for length #{@length}")
      end
    end
  end

  # Streaming builder for `IntervalArray`.
  class IntervalArrayBuilder
    getter length : Int32 = 0
    getter pool : MemoryPool
    getter data_type : DataType

    @values : BufferBuilder
    @validity : ValidityBitmapBuilder

    def initialize(
      unit : IntervalUnit = IntervalUnit::MonthDayNano,
      initial_capacity : Int32 = 64,
      @pool : MemoryPool = MemoryPool.default,
    )
      @data_type = DataType.interval(unit)
      bw = @data_type.primitive_byte_width.not_nil!
      @values = BufferBuilder.new(initial_capacity.to_i64 * bw, pool: @pool)
      @validity = ValidityBitmapBuilder.new(initial_capacity, pool: @pool)
    end

    def unit : IntervalUnit
      @data_type.interval_unit || IntervalUnit::MonthDayNano
    end

    def append_year_month(months : Int32) : Nil
      raise TypeError.new("Expected Interval(YearMonth), got #{@data_type}") unless unit.year_month?
      @values.append_value(months)
      @validity.append(true)
      @length += 1
    end

    def append_day_time(value : IntervalDayTime) : Nil
      raise TypeError.new("Expected Interval(DayTime), got #{@data_type}") unless unit.day_time?
      @values.append_value(value)
      @validity.append(true)
      @length += 1
    end

    def append_day_time_i64(value : Int64) : Nil
      raise TypeError.new("Expected Interval(DayTime), got #{@data_type}") unless unit.day_time?
      @values.append_value(value)
      @validity.append(true)
      @length += 1
    end

    def append_month_day_nano(value : IntervalMonthDayNano) : Nil
      raise TypeError.new("Expected Interval(MonthDayNano), got #{@data_type}") unless unit.month_day_nano?
      @values.append_value(value)
      @validity.append(true)
      @length += 1
    end

    def append(value : IntervalMonthDayNano) : Nil
      case unit
      when .year_month?
        append_year_month(value.months)
      when .day_time?
        append_day_time(IntervalDayTime.new(value.days, (value.nanoseconds.tdiv(1_000_000_i64)).to_i32))
      when .month_day_nano?
        append_month_day_nano(value)
      end
    end

    def append_null : Nil
      case unit
      when .year_month?
        @values.append_value(0_i32)
      when .day_time?
        @values.append_value(0_i64)
      when .month_day_nano?
        @values.append_value(IntervalMonthDayNano.zero)
      end
      @validity.append(false)
      @length += 1
    end

    def finish : IntervalArray
      len = @length
      @length = 0
      IntervalArray.new(@values.finish, len, @validity.finish, @data_type)
    end

    def release : Nil
      @values.release
      @validity.release
      @length = 0
    end
  end
end
