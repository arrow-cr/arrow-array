require "./array"
require "./null_array"
require "./handles"
require "./primitive_array"
require "./boolean_array"
require "./utf8_view_array"
require "./binary_view_array"
require "./decimal128_array"
require "./fixed_size_binary_array"
require "./interval_array"
require "./nested_arrays"
require "./record_batch"

module Arrow
  abstract class ColumnArray
    # Converts any supported Crystal `Enumerable(T)` into the corresponding concrete
    # `ColumnArray` subclass, dispatching at compile time on `T` with zero runtime overhead.
    #
    # Both non-null (`Array(T)`) and nullable (`Array(T?)`) enumerables are supported:
    # - Primitives (`Int8`–`Int64`, `UInt8`–`UInt64`, `Float16`, `Float32`, `Float64`, `Int256`) → `PrimitiveArray(T)`
    # - `Bool` / `Bool?` → `BooleanArray`
    # - `String` / `String?` → `Utf8ViewArray`
    # - `Bytes` / `Bytes?` → `BinaryViewArray`
    # - `Nil` → `NullColumnArray`
    # - `Int128` / `Int128?` → `Decimal128Array`
    # - `IntervalDayTime` / `IntervalMonthDayNano` → `IntervalArray`
    # - `Time` / `Time?` → `Int64Array` (`Timestamp(Nanosecond, "UTC")`)
    # - `Time::Span` / `Time::Span?` → `Int64Array` (`Duration(Nanosecond)`)
    # - `Array(E)` / `Array(E)?` → `ListArray` (recursively converts elements)
    # - `Hash(K, V)` / `Hash(K, V)?` → `MapArray` (recursively converts keys and values)
    # - `NamedTuple` / `NamedTuple?` → `StructArray` (recursively converts each field)
    #
    # ```
    # pool = Arrow::MemoryPool.new
    # ids = Arrow::ColumnArray.from([1_i64, 2_i64, 3_i64], pool: pool)
    # tags = Arrow::ColumnArray.from(["api", nil, "web"], pool: pool)
    # ids.release
    # tags.release
    # ```
    def self.from(items : Enumerable(T), pool : MemoryPool = MemoryPool.default) forall T
      from_typed(items, nil, pool)
    end

    # Scoped block form of `.from`: builds the `ColumnArray`, yields it to the block,
    # and deterministically releases it when the block exits.
    def self.from(items : Enumerable(T), pool : MemoryPool = MemoryPool.default, &) forall T
      col = from_typed(items, nil, pool)
      begin
        yield col
      ensure
        col.release
      end
    end

    # :ditto:
    def self.from(items : Enumerable(T), data_type : Nil, pool : MemoryPool = MemoryPool.default) forall T
      from_typed(items, nil, pool)
    end

    # Converts any supported Crystal `Enumerable(T)` into a `ColumnArray` with an explicit
    # Arrow `data_type` (for example `Timestamp` with a specific unit/timezone, `Decimal128(p, s)`,
    # `FixedSizeBinary(n)`, `Date32`, or a `Struct`/`List`/`Map` schema).
    #
    # Raises `Arrow::TypeError` or `Arrow::SchemaError` if `data_type` is incompatible with `T`.
    def self.from(items : Enumerable(T), data_type : DataType, pool : MemoryPool = MemoryPool.default) forall T
      from_typed(items, data_type, pool)
    end

    # Scoped block form of `.from` with an explicit `data_type`: builds the `ColumnArray`,
    # yields it to the block, and deterministically releases it when the block exits.
    def self.from(items : Enumerable(T), data_type : DataType, pool : MemoryPool = MemoryPool.default, &) forall T
      col = from_typed(items, data_type, pool)
      begin
        yield col
      ensure
        col.release
      end
    end

    # :nodoc:
    private def self.from_typed(items : Enumerable(T), data_type : DT, pool : MemoryPool) forall T, DT
      {% begin %}
        {%
          nullable = T.union? && T.union_types.any? { |u| u == Nil }
          non_nil_types = T.union? ? T.union_types.reject { |u| u == Nil } : [T]
          all_arrays = !non_nil_types.empty? && non_nil_types.all? { |u| u < ::Array }
          all_hashes = !non_nil_types.empty? && non_nil_types.all? { |u| u < ::Hash }
          all_named_tuples = !non_nil_types.empty? && non_nil_types.all? { |u| u < ::NamedTuple } &&
                             non_nil_types.all? { |u| u.keys == non_nil_types[0].keys }
        %}
        {% if all_arrays %}
          {% child_type = non_nil_types.map(&.type_vars[0]).join(" | ").id %}
          if dt = data_type
            raise TypeError.new("Cannot build #{dt} from Enumerable(#{T})") unless dt.list?
          end
          arr = items.is_a?(::Array) ? items : items.to_a
          len = arr.size
          child_dt = data_type.try(&.list_element_type)
          Handles.collect do |handles|
            offsets = handles.add(AlignedBuffer.allocate((len.to_i64 + 1_i64) * sizeof(Int32).to_i64, pool: pool, zero: false))
            off_ptr = offsets.as_ptr(Int32)
            flat = ::Array({{child_type}}).new
            valid : ValidityBitmap? = nil
            {% if nullable %}
              vb = ValidityBitmapBuilder.new(len, pool: pool)
              begin
                arr.each_with_index do |row, i|
                  off_ptr[i] = flat.size
                  if row.nil?
                    vb.append(false)
                  else
                    vb.append(true)
                    row.each { |el| flat << el }
                  end
                end
                off_ptr[len] = flat.size
                valid = handles.add(vb.finish)
              rescue ex
                vb.release
                raise ex
              end
            {% else %}
              arr.each_with_index do |row, i|
                off_ptr[i] = flat.size
                row.each { |el| flat << el }
              end
              off_ptr[len] = flat.size
            {% end %}
            values = handles.add(child_dt ? ColumnArray.from(flat, child_dt, pool: pool) : ColumnArray.from(flat, pool: pool))
            ListArray.new(offsets, values, len, valid, 0, data_type)
          end
        {% elsif all_hashes %}
          {%
            key_types = non_nil_types.map(&.type_vars[0])
            key_has_nil = key_types.any? { |kt| kt == Nil || (kt.union? && kt.union_types.any? { |u| u == Nil }) }
            key_type = key_types.join(" | ").id
            val_type = non_nil_types.map(&.type_vars[1]).join(" | ").id
          %}
          {% if key_has_nil %}
            {% raise "Arrow::MapArray keys cannot be nullable (got #{key_type})" %}
          {% end %}
          if dt = data_type
            raise TypeError.new("Cannot build #{dt} from Enumerable(#{T})") unless dt.map?
          end
          arr = items.is_a?(::Array) ? items : items.to_a
          len = arr.size
          key_dt = data_type.try(&.map_key_type)
          val_dt = data_type.try(&.map_value_type)
          key_name = data_type.try(&.map_key_name) || "key"
          val_name = data_type.try(&.map_value_name) || "value"
          Handles.collect do |handles|
            offsets = handles.add(AlignedBuffer.allocate((len.to_i64 + 1_i64) * sizeof(Int32).to_i64, pool: pool, zero: false))
            off_ptr = offsets.as_ptr(Int32)
            flat_keys = ::Array({{key_type}}).new
            flat_vals = ::Array({{val_type}}).new
            valid : ValidityBitmap? = nil
            {% if nullable %}
              vb = ValidityBitmapBuilder.new(len, pool: pool)
              begin
                arr.each_with_index do |row, i|
                  off_ptr[i] = flat_keys.size
                  if row.nil?
                    vb.append(false)
                  else
                    vb.append(true)
                    row.each do |k, v|
                      flat_keys << k
                      flat_vals << v
                    end
                  end
                end
                off_ptr[len] = flat_keys.size
                valid = handles.add(vb.finish)
              rescue ex
                vb.release
                raise ex
              end
            {% else %}
              arr.each_with_index do |row, i|
                off_ptr[i] = flat_keys.size
                row.each do |k, v|
                  flat_keys << k
                  flat_vals << v
                end
              end
              off_ptr[len] = flat_keys.size
            {% end %}
            keys_col = handles.add(key_dt ? ColumnArray.from(flat_keys, key_dt, pool: pool) : ColumnArray.from(flat_keys, pool: pool))
            vals_col = handles.add(val_dt ? ColumnArray.from(flat_vals, val_dt, pool: pool) : ColumnArray.from(flat_vals, pool: pool))
            entries_fields = data_type.try(&.child_fields) || [
              Field.new(key_name, keys_col.data_type, nullable: false),
              Field.new(val_name, vals_col.data_type, nullable: true),
            ]
            entries = StructArray.new(
              [key_name, val_name],
              [keys_col, vals_col] of ColumnArray,
              flat_keys.size,
              nil,
              DataType.struct_type(entries_fields),
            )
            MapArray.new(offsets, entries, len, valid, 0, data_type)
          end
        {% elsif all_named_tuples %}
          {% nt_keys = non_nil_types[0].keys %}
          if dt = data_type
            raise TypeError.new("Cannot build #{dt} from Enumerable(#{T})") unless dt.struct?
            if fields = dt.child_fields
              unless fields.size == {{nt_keys.size}}
                raise SchemaError.new("Struct DataType has #{fields.size} fields, got {{nt_keys.size}}")
              end
              {% for key, idx in nt_keys %}
                unless fields[{{idx}}].name == {{key.stringify}}
                  raise SchemaError.new("Struct field {{idx}} is #{fields[{{idx}}].name.inspect}, got #{{{key.stringify}}.inspect}")
                end
              {% end %}
            end
          end
          arr = items.is_a?(::Array) ? items : items.to_a
          len = arr.size
          names = [
            {% for key in nt_keys %}
              {{key.stringify}},
            {% end %}
          ] of String
          child_fields = data_type.try(&.child_fields)
          Handles.collect do |handles|
            valid : ValidityBitmap? = nil
            {% if nullable %}
              vb = ValidityBitmapBuilder.new(len, pool: pool)
              begin
                arr.each { |row| vb.append(!row.nil?) }
                valid = handles.add(vb.finish)
              rescue ex
                vb.release
                raise ex
              end
            {% end %}
            children = ::Array(ColumnArray).new({{nt_keys.size}})
            {% for key, idx in nt_keys %}
              {% field_type = non_nil_types.map { |nt| nt[key] }.join(" | ").id %}
              {% if nullable %}
                col_vals_{{idx}} = ::Array({{field_type}} | Nil).new(len) do |i|
                  if row = arr[i]
                    row[{{key.symbolize}}]
                  else
                    nil
                  end
                end
              {% else %}
                col_vals_{{idx}} = ::Array({{field_type}}).new(len) { |i| arr[i][{{key.symbolize}}] }
              {% end %}
              child_dt_{{idx}} = child_fields.try(&.[{{idx}}].data_type)
              children << handles.add(
                child_dt_{{idx}} ? ColumnArray.from(col_vals_{{idx}}, child_dt_{{idx}}, pool: pool) : ColumnArray.from(col_vals_{{idx}}, pool: pool)
              )
            {% end %}
            StructArray.new(names, children, len, valid, data_type)
          end
        {% elsif non_nil_types.size != 1 %}
          {% raise "Arrow::ColumnArray.from does not support union element type #{T}" %}
        {% else %}
          {% elem = non_nil_types[0] %}
          {% if elem == Nil %}
            if dt = data_type
              raise TypeError.new("Cannot build #{dt} from Enumerable(Nil)") unless dt.null?
            end
            len = items.is_a?(Indexable) ? items.size : items.count { true }
            NullColumnArray.new(len)
          {% elsif elem == Bool %}
            if dt = data_type
              raise TypeError.new("Cannot build #{dt} from Enumerable(#{T})") unless dt.boolean?
            end
            {% if nullable %}
              BooleanArray.from_nullable(items, pool: pool)
            {% else %}
              BooleanArray.from_values(items, pool: pool)
            {% end %}
          {% elsif elem == Int8 || elem == Int16 || elem == Int32 || elem == Int64 ||
                     elem == UInt8 || elem == UInt16 || elem == UInt32 || elem == UInt64 ||
                     elem == Float16 || elem == Float32 || elem == Float64 || elem == Int256 %}
            dt = data_type || PrimitiveArray({{elem}}).default_data_type
            {% if nullable %}
              PrimitiveArray({{elem}}).from_nullable(items, pool: pool, data_type: dt)
            {% else %}
              PrimitiveArray({{elem}}).from_values(items, pool: pool, data_type: dt)
            {% end %}
          {% elsif elem == Int128 %}
            if dt = data_type
              raise TypeError.new("Cannot build #{dt} from Enumerable(#{T})") unless dt.decimal128?
            end
            {% if nullable %}
              Decimal128Array.from_nullable(items, pool: pool, data_type: data_type)
            {% else %}
              Decimal128Array.from_values(items, pool: pool, data_type: data_type)
            {% end %}
          {% elsif elem == String %}
            if dt = data_type
              raise TypeError.new("Cannot build #{dt} from Enumerable(#{T})") unless dt.string?
            end
            {% if nullable %}
              Utf8ViewArray.from_nullable(items, pool: pool)
            {% else %}
              Utf8ViewArray.from_values(items, pool: pool)
            {% end %}
          {% elsif elem == Bytes %}
            {% if DT == Nil %}
              {% if nullable %}
                BinaryViewArray.from_nullable(items, pool: pool)
              {% else %}
                BinaryViewArray.from_values(items, pool: pool)
              {% end %}
            {% else %}
              if data_type.fixed_size_binary?
                {% if nullable %}
                  FixedSizeBinaryArray.from_nullable(items, data_type.fixed_byte_width, pool: pool)
                {% else %}
                  FixedSizeBinaryArray.from_values(items, data_type.fixed_byte_width, pool: pool)
                {% end %}
              elsif data_type.binary?
                {% if nullable %}
                  BinaryViewArray.from_nullable(items, pool: pool)
                {% else %}
                  BinaryViewArray.from_values(items, pool: pool)
                {% end %}
              else
                raise TypeError.new("Cannot build #{data_type} from Enumerable(#{T})")
              end
            {% end %}
          {% elsif elem == IntervalDayTime %}
            if dt = data_type
              unless dt.interval? && dt.interval_unit.try(&.day_time?)
                raise TypeError.new("Cannot build #{dt} from Enumerable(#{T})")
              end
            end
            {% if nullable %}
              IntervalArray.from_day_time(items, pool: pool)
            {% else %}
              from_day_time_values(items, pool)
            {% end %}
          {% elsif elem == IntervalMonthDayNano %}
            if dt = data_type
              unless dt.interval? && dt.interval_unit.try(&.month_day_nano?)
                raise TypeError.new("Cannot build #{dt} from Enumerable(#{T})")
              end
            end
            {% if nullable %}
              IntervalArray.from_month_day_nano(items, pool: pool)
            {% else %}
              from_month_day_nano_values(items, pool)
            {% end %}
          {% elsif elem == Time %}
            dt = data_type || DataType.timestamp(TimeUnit::Nanosecond, "UTC")
            {% if nullable %}
              from_nullable_times(items, dt, pool)
            {% else %}
              from_times(items, dt, pool)
            {% end %}
          {% elsif elem == Time::Span %}
            dt = data_type || DataType.duration(TimeUnit::Nanosecond)
            {% if nullable %}
              from_nullable_spans(items, dt, pool)
            {% else %}
              from_spans(items, dt, pool)
            {% end %}
          {% else %}
            {% raise "Arrow::ColumnArray.from does not support element type #{T}" %}
          {% end %}
        {% end %}
      {% end %}
    end

    # Builds a non-null `Interval(DayTime)` array from an enumerable of `IntervalDayTime`.
    private def self.from_day_time_values(items : Enumerable(IntervalDayTime), pool : MemoryPool) : IntervalArray
      arr = items.is_a?(::Array(IntervalDayTime)) ? items : items.to_a
      len = arr.size
      byte_len = len.to_i64 * 8_i64
      buf = AlignedBuffer.allocate(byte_len, pool: pool, zero: false)
      begin
        if len > 0
          AlignedLibC.memcpy(buf.data_ptr.as(Void*), arr.to_unsafe.as(Void*), byte_len.to_u64)
        end
        IntervalArray.new(buf, len, nil, DataType.interval(IntervalUnit::DayTime))
      rescue ex
        buf.release
        raise ex
      end
    end

    # Builds a non-null `Interval(MonthDayNano)` array from an enumerable of `IntervalMonthDayNano`.
    private def self.from_month_day_nano_values(items : Enumerable(IntervalMonthDayNano), pool : MemoryPool) : IntervalArray
      arr = items.is_a?(::Array(IntervalMonthDayNano)) ? items : items.to_a
      len = arr.size
      byte_len = len.to_i64 * 16_i64
      buf = AlignedBuffer.allocate(byte_len, pool: pool, zero: false)
      begin
        if len > 0
          AlignedLibC.memcpy(buf.data_ptr.as(Void*), arr.to_unsafe.as(Void*), byte_len.to_u64)
        end
        IntervalArray.new(buf, len, nil, DataType.interval(IntervalUnit::MonthDayNano))
      rescue ex
        buf.release
        raise ex
      end
    end

    # Converts a Crystal `Time` into the raw `Int64` tick count for a `Timestamp` or `Date64` type.
    private def self.time_to_i64(time : Time, data_type : DataType) : Int64
      case data_type.kind
      when .timestamp?
        case data_type.time_unit || TimeUnit::Nanosecond
        when .second?      then time.to_unix
        when .millisecond? then time.to_unix * 1_000_i64 + (time.nanosecond // 1_000_000)
        when .microsecond? then time.to_unix * 1_000_000_i64 + (time.nanosecond // 1_000)
        else                    time.to_unix * 1_000_000_000_i64 + time.nanosecond
        end
      when .date64?
        time.to_unix * 1_000_i64 + (time.nanosecond // 1_000_000)
      else
        raise TypeError.new("Cannot build #{data_type} from Enumerable(Time)")
      end
    end

    # Builds a non-null `Int64Array` with `Timestamp` or `Date64` type from `Time` values.
    private def self.from_times(items : Enumerable(Time), data_type : DataType, pool : MemoryPool) : Int64Array
      unless data_type.kind.timestamp? || data_type.kind.date64?
        raise TypeError.new("Cannot build #{data_type} from Enumerable(Time)")
      end
      arr = items.is_a?(::Array(Time)) ? items : items.to_a
      len = arr.size
      buf = AlignedBuffer.allocate(len.to_i64 * sizeof(Int64).to_i64, pool: pool, zero: false)
      begin
        ptr = buf.as_ptr(Int64)
        arr.each_with_index { |t, i| ptr[i] = time_to_i64(t, data_type) }
        Int64Array.new(buf, len, nil, data_type)
      rescue ex
        buf.release
        raise ex
      end
    end

    # Builds a nullable `Int64Array` with `Timestamp` or `Date64` type from `Time?` values.
    private def self.from_nullable_times(items : Enumerable(Time?), data_type : DataType, pool : MemoryPool) : Int64Array
      unless data_type.kind.timestamp? || data_type.kind.date64?
        raise TypeError.new("Cannot build #{data_type} from Enumerable(Time?)")
      end
      arr = items.is_a?(::Array(Time?)) ? items : items.to_a
      len = arr.size
      buf = AlignedBuffer.allocate(len.to_i64 * sizeof(Int64).to_i64, pool: pool, zero: true)
      vb = ValidityBitmapBuilder.new(len, pool: pool)
      valid : ValidityBitmap? = nil
      begin
        ptr = buf.as_ptr(Int64)
        arr.each_with_index do |t, i|
          if t.nil?
            vb.append(false)
          else
            ptr[i] = time_to_i64(t, data_type)
            vb.append(true)
          end
        end
        valid = vb.finish
        Int64Array.new(buf, len, valid, data_type)
      rescue ex
        valid.try(&.release)
        vb.release
        buf.release
        raise ex
      end
    end

    # Converts a Crystal `Time::Span` into the raw `Int64` count for the given `TimeUnit`.
    private def self.span_to_i64(span : Time::Span, unit : TimeUnit) : Int64
      case unit
      when .second?      then span.to_i.to_i64
      when .millisecond? then span.to_i.to_i64 * 1_000_i64 + span.nanoseconds.tdiv(1_000_000).to_i64
      when .microsecond? then span.to_i.to_i64 * 1_000_000_i64 + span.nanoseconds.tdiv(1_000).to_i64
      else                    span.to_i.to_i64 * 1_000_000_000_i64 + span.nanoseconds.to_i64
      end
    end

    # Builds a non-null `Int64Array` with `Duration` type from `Time::Span` values.
    private def self.from_spans(items : Enumerable(Time::Span), data_type : DataType, pool : MemoryPool) : Int64Array
      unless data_type.kind.duration?
        raise TypeError.new("Cannot build #{data_type} from Enumerable(Time::Span)")
      end
      unit = data_type.time_unit || TimeUnit::Nanosecond
      arr = items.is_a?(::Array(Time::Span)) ? items : items.to_a
      len = arr.size
      buf = AlignedBuffer.allocate(len.to_i64 * sizeof(Int64).to_i64, pool: pool, zero: false)
      begin
        ptr = buf.as_ptr(Int64)
        arr.each_with_index { |s, i| ptr[i] = span_to_i64(s, unit) }
        Int64Array.new(buf, len, nil, data_type)
      rescue ex
        buf.release
        raise ex
      end
    end

    # Builds a nullable `Int64Array` with `Duration` type from `Time::Span?` values.
    private def self.from_nullable_spans(items : Enumerable(Time::Span?), data_type : DataType, pool : MemoryPool) : Int64Array
      unless data_type.kind.duration?
        raise TypeError.new("Cannot build #{data_type} from Enumerable(Time::Span?)")
      end
      unit = data_type.time_unit || TimeUnit::Nanosecond
      arr = items.is_a?(::Array(Time::Span?)) ? items : items.to_a
      len = arr.size
      buf = AlignedBuffer.allocate(len.to_i64 * sizeof(Int64).to_i64, pool: pool, zero: true)
      vb = ValidityBitmapBuilder.new(len, pool: pool)
      valid : ValidityBitmap? = nil
      begin
        ptr = buf.as_ptr(Int64)
        arr.each_with_index do |s, i|
          if s.nil?
            vb.append(false)
          else
            ptr[i] = span_to_i64(s, unit)
            vb.append(true)
          end
        end
        valid = vb.finish
        Int64Array.new(buf, len, valid, data_type)
      rescue ex
        valid.try(&.release)
        vb.release
        buf.release
        raise ex
      end
    end
  end

  class RecordBatch
    # Builds a `RecordBatch` from a `NamedTuple` of column name → Crystal `Enumerable`,
    # converting each column via `ColumnArray.from` and inferring the `Schema` (including
    # per-field nullability from whether `Nil` is in each column's element type) unless an
    # explicit `schema` is provided.
    #
    # ```
    # pool = Arrow::MemoryPool.new
    # batch = Arrow::RecordBatch.from(
    #   {region: ["us-east", "eu-west"], amount: [120.5, nil]},
    #   pool: pool,
    # )
    # batch.schema[0].nullable? # => false
    # batch.schema[1].nullable? # => true
    # batch.release
    # ```
    def self.from(
      columns : T,
      pool : MemoryPool = MemoryPool.default,
      schema : Schema? = nil,
    ) : RecordBatch forall T
      {% begin %}
        {% unless T < ::NamedTuple %}
          {% raise "Arrow::RecordBatch.from expects a NamedTuple of columns, got #{T}" %}
        {% end %}
        {% if T.keys.empty? %}
          if s = schema
            unless s.empty?
              raise SchemaError.new("Schema has #{s.size} fields, got 0 columns")
            end
            return new(s, [] of ColumnArray, physical_row_count: 0)
          end
          return new(Schema.new([] of Field), [] of ColumnArray, physical_row_count: 0)
        {% else %}
          if s = schema
            unless s.size == {{T.keys.size}}
              raise SchemaError.new("Schema has #{s.size} fields, got {{T.keys.size}} columns")
            end
            {% for key, idx in T.keys %}
              unless s[{{idx}}].name == {{key.stringify}}
                raise SchemaError.new("Schema field {{idx}} is #{s[{{idx}}].name.inspect}, got #{{{key.stringify}}.inspect}")
              end
            {% end %}
          end

          Handles.collect do |handles|
            cols = ::Array(ColumnArray).new({{T.keys.size}})
            fields = schema ? nil : ::Array(Field).new({{T.keys.size}})
            {% for key, idx in T.keys %}
              col_input_{{idx}} = columns[{{key.symbolize}}]
              col_dt_{{idx}} = schema.try(&.[{{idx}}].data_type)
              col_{{idx}} = handles.add(
                col_dt_{{idx}} ? ColumnArray.from(col_input_{{idx}}, col_dt_{{idx}}, pool: pool) : ColumnArray.from(col_input_{{idx}}, pool: pool)
              )
              cols << col_{{idx}}
              if f = fields
                f << Field.new({{key.stringify}}, col_{{idx}}.data_type, nullable: enumerable_nullable?(col_input_{{idx}}))
              end
            {% end %}
            resolved_schema = schema || Schema.new(fields.not_nil!)
            new(resolved_schema, cols)
          end
        {% end %}
      {% end %}
    end

    # Builds a `RecordBatch` from keyword-argument columns, converting each column via
    # `ColumnArray.from` and inferring the `Schema` unless `schema` is provided.
    #
    # Pass columns as a `NamedTuple` to `.from(columns, pool: ...)` if a column is named
    # `pool` or `schema`.
    #
    # ```
    # pool = Arrow::MemoryPool.new
    # batch = Arrow::RecordBatch.from(
    #   region: ["us-east", "eu-west", "us-east"],
    #   amount: [120.5, 85.0, 210.0],
    #   pool: pool,
    # )
    # batch.row_count # => 3
    # batch.release
    # ```
    def self.from(
      pool : MemoryPool = MemoryPool.default,
      schema : Schema? = nil,
      **columns,
    ) : RecordBatch
      from(columns, pool: pool, schema: schema)
    end

    # Scoped block form of `.from(columns : NamedTuple)`: builds the `RecordBatch`,
    # yields it to the block, and deterministically releases it when the block exits.
    def self.from(
      columns : NamedTuple,
      pool : MemoryPool = MemoryPool.default,
      schema : Schema? = nil,
      & : RecordBatch -> U
    ) : U forall U
      batch = from(columns, pool: pool, schema: schema)
      begin
        yield batch
      ensure
        batch.release
      end
    end

    # Scoped block form of `.from(**columns)`: builds the `RecordBatch`, yields it to
    # the block, and deterministically releases it when the block exits.
    def self.from(
      pool : MemoryPool = MemoryPool.default,
      schema : Schema? = nil,
      **columns,
      & : RecordBatch -> U
    ) : U forall U
      batch = from(columns, pool: pool, schema: schema)
      begin
        yield batch
      ensure
        batch.release
      end
    end

    # Returns `true` if `Nil` is included in the compile-time element type `E` of `items`.
    private def self.enumerable_nullable?(items : Enumerable(E)) : Bool forall E
      {% if E == Nil %}
        true
      {% elsif E.union? && E.union_types.any? { |u| u == Nil } %}
        true
      {% else %}
        false
      {% end %}
    end
  end
end
