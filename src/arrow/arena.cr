require "./array"
require "./record_batch"
require "./selection_vector"
require "./from"

module Arrow
  # Explicit lexical lifetime scope for off-GC Arrow resources (`ColumnArray`,
  # `RecordBatch`, `AlignedBuffer`, `ValidityBitmap`, `SelectionVector`, and any
  # other object responding to `#release`).
  #
  # All handles created through or tracked by an `Arena` are deterministically
  # released in reverse (LIFO) order when `Arena.open` exits—whether normally or
  # via an exception—immediately recycling their off-GC buffers into `#pool`.
  #
  # ```
  # Arrow::Arena.open do |arena|
  #   prices = arena.array([10.0, 25.0, 15.0])
  #   batch = arena.batch(region: ["east", "west", "east"], price: prices.to_a)
  #   batch.row_count # => 3
  # end
  # ```
  class Arena
    # Union of built-in off-GC Arrow handle types tracked without closure allocation.
    private alias NativeHandle = AlignedBuffer | ValidityBitmap | ColumnArray | RecordBatch | SelectionVector

    # Backing `MemoryPool` used for allocations made via this arena.
    getter pool : MemoryPool

    @handles = [] of NativeHandle
    @custom : Array({UInt64, Proc(Nil)})? = nil
    @closed = false

    # Creates an `Arena` backed by `pool`. Prefer `Arena.open` so cleanup is guaranteed.
    def initialize(@pool : MemoryPool = MemoryPool.default)
    end

    # Opens a scoped `Arena` backed by `pool`, yields it to the block, and
    # deterministically releases all tracked resources in reverse order when the
    # block exits.
    def self.open(pool : MemoryPool = MemoryPool.default, & : Arena -> U) : U forall U
      arena = new(pool)
      begin
        yield arena
      ensure
        arena.close
      end
    end

    # Returns `true` if this arena has already been closed.
    def closed? : Bool
      @closed
    end

    # Registers `handle` to be released when this arena closes and returns `handle`
    # with its exact static type preserved.
    def track(handle : T) : T forall T
      raise Error.new("Cannot track a handle in a closed Arrow::Arena") if @closed
      {% if T < AlignedBuffer || T < ValidityBitmap || T < ColumnArray || T < RecordBatch || T < SelectionVector %}
        @handles << handle
      {% elsif T == Nil %}
        # no-op
      {% else %}
        custom = (@custom ||= [] of {UInt64, Proc(Nil)})
        id = handle.is_a?(Reference) ? handle.object_id : 0_u64
        custom << {id, -> { handle.release; nil }}
      {% end %}
      handle
    end

    # Detaches `handle` from this arena so it will NOT be released on `#close`,
    # returning `handle` so ownership can safely escape to an outer scope.
    def keep(handle : T) : T forall T
      {% if T < AlignedBuffer || T < ValidityBitmap || T < ColumnArray || T < RecordBatch || T < SelectionVector %}
        idx = @handles.rindex { |h| h.same?(handle) }
        @handles.delete_at(idx) if idx
      {% else %}
        if (custom = @custom) && handle.is_a?(Reference)
          target_id = handle.object_id
          idx = custom.rindex { |(id, _)| id == target_id }
          custom.delete_at(idx) if idx
        end
      {% end %}
      handle
    end

    # Retains `handle` (creating an independent owned handle, e.g. from a
    # `LeasedBatch` or inner `Arena`), tracks the new handle in this arena,
    # and returns it.
    def adopt(handle)
      raise Error.new("Cannot adopt a handle into a closed Arrow::Arena") if @closed
      track(handle.retain)
    end

    # Builds a `ColumnArray` from `items` using `#pool`, tracks it in this arena,
    # and returns the concrete `ColumnArray` subclass.
    def array(items : Enumerable(T)) forall T
      raise Error.new("Cannot allocate in a closed Arrow::Arena") if @closed
      track(ColumnArray.from(items, pool: @pool))
    end

    # Builds a `ColumnArray` from `items` with an explicit `data_type` using `#pool`,
    # tracks it in this arena, and returns it.
    def array(items : Enumerable(T), data_type : DataType) forall T
      raise Error.new("Cannot allocate in a closed Arrow::Arena") if @closed
      track(ColumnArray.from(items, data_type, pool: @pool))
    end

    # Builds a `RecordBatch` from a `NamedTuple` of column arrays using `#pool`,
    # tracks it in this arena, and returns it.
    def batch(columns : NamedTuple, schema : Schema? = nil) : RecordBatch
      raise Error.new("Cannot allocate in a closed Arrow::Arena") if @closed
      track(RecordBatch.from(columns, pool: @pool, schema: schema))
    end

    # Builds a `RecordBatch` from keyword-argument columns using `#pool`,
    # tracks it in this arena, and returns it.
    def batch(schema : Schema? = nil, **columns) : RecordBatch
      raise Error.new("Cannot allocate in a closed Arrow::Arena") if @closed
      track(RecordBatch.from(columns, pool: @pool, schema: schema))
    end

    # Releases all tracked resources in reverse (LIFO) order. Idempotent.
    def close : Nil
      return if @closed
      @closed = true

      first_error : Exception? = nil

      if custom = @custom
        while entry = custom.pop?
          begin
            entry[1].call
          rescue ex
            first_error ||= ex
          end
        end
      end

      while handle = @handles.pop?
        begin
          handle.release
        rescue ex
          first_error ||= ex
        end
      end

      raise first_error if first_error
    end
  end
end
