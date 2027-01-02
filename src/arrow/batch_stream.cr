require "./record_batch"

module Arrow
  # Lightweight pull-based streaming interface for yielding `Arrow::RecordBatch`es.
  #
  # Ownership:
  # Each non-nil `RecordBatch` returned by `#next_batch` transfers ownership to the
  # caller, who is responsible for calling `#release` on it. Calling `#close`
  # releases any unconsumed buffered batches and underlying stream resources.
  #
  # ```
  # pool = Arrow::MemoryPool.new
  # schema = Arrow::Schema.new([Arrow::Field.new("v", Arrow::DataType.int64, nullable: false)])
  # batch = Arrow::RecordBatch.new(schema, [Arrow::Int64Array.from_values([1_i64, 2_i64], pool: pool)] of Arrow::ColumnArray)
  # stream = Arrow::SingleBatchStream.new(schema, batch)
  # stream.with_batches do |cursor|
  #   cursor.sum(&.row_count) # => 2
  # end
  # ```
  module BatchStream
    # Returns the `Schema` shared by every `RecordBatch` yielded by this stream.
    abstract def schema : Schema
    # Pulls the next owned `RecordBatch`, or returns `nil` at end-of-stream.
    abstract def next_batch : RecordBatch?

    # Releases any buffered batches and underlying resources held by this stream.
    def close : Nil
    end

    # Iterates through every `RecordBatch` in the stream until `nil`, always
    # calling `#close` in an `ensure` block.
    def each_batch(& : RecordBatch ->) : Nil
      while batch = next_batch
        yield batch
      end
    ensure
      close
    end

    # Drains all remaining batches into an `Array(RecordBatch)` and closes the
    # stream. On exception, releases all already-collected batches before re-raising.
    def collect_batches : Array(RecordBatch)
      batches = [] of RecordBatch
      begin
        each_batch { |b| batches << b }
        batches
      rescue ex
        batches.each(&.release)
        raise ex
      end
    end

    # Scoped block form of `#collect_batches`: collects all remaining batches, yields
    # them to the block, and deterministically releases every batch in an `ensure` block.
    def collect_batches(& : Array(RecordBatch) -> U) : U forall U
      batches = collect_batches
      begin
        yield batches
      ensure
        batches.each(&.release)
      end
    end

    # Iterates lazily over every batch as a scoped `LeasedBatch`, releasing each
    # batch back to its `MemoryPool` *before* pulling the next batch and closing
    # the stream on exit (normal, `break`, or exception).
    def each_leased_batch(& : LeasedBatch ->) : Nil
      with_batches do |cursor|
        cursor.each { |lease| yield lease }
      end
    end

    # Opens a scoped `BatchCursor` implementing `Iterator(LeasedBatch)`.
    #
    # Each yielded `LeasedBatch` is valid only until the cursor advances to the
    # next batch or the block exits. Advancing the cursor immediately releases
    # the previous batch's off-GC buffers back to the `MemoryPool` before
    # pulling the next batch, keeping peak memory bounded to a single batch.
    # Call `LeasedBatch#take` or `LeasedBatch#retain` to take ownership of a
    # `RecordBatch` that outlives the current iteration step.
    #
    # The underlying stream is guaranteed to be closed on normal exit, early
    # exit (`break`, `first`, `any?`, `find`), or exception.
    def with_batches(& : BatchCursor -> U) : U forall U
      cursor = BatchCursor.new(self)
      begin
        yield cursor
      ensure
        cursor.close
      end
    end
  end

  # Scoped, cursor-managed borrow of a `RecordBatch` yielded by `BatchCursor`.
  #
  # Valid only while the parent `BatchCursor` remains on the current batch and
  # before `BatchStream#with_batches` exits. Reading an expired or taken lease
  # raises `Arrow::Error`.
  #
  # Use `#take` to transfer ownership out without bumping refcounts (expiring
  # this lease), or `#retain` to obtain a new owned `RecordBatch` handle while
  # keeping this lease active until the cursor advances.
  class LeasedBatch
    @batch : RecordBatch?

    # Wraps `batch` in a cursor-managed lease.
    def initialize(batch : RecordBatch)
      @batch = batch
    end

    # Returns `true` if this lease still holds an active `RecordBatch`.
    def active? : Bool
      !@batch.nil?
    end

    # Returns the underlying `RecordBatch` or raises `Arrow::Error` if this
    # lease has expired or been taken.
    def batch : RecordBatch
      @batch || raise Error.new("LeasedBatch is no longer active (expired or taken)")
    end

    # Returns a new owned `RecordBatch` handle (incrementing refcounts).
    # This lease remains active until the cursor advances or closes.
    # Caller is responsible for calling `#release` on the returned batch.
    def retain : RecordBatch
      batch.retain
    end

    # Transfers ownership of the underlying `RecordBatch` to the caller with
    # zero extra refcount increments. Subsequent reads on this lease will raise
    # `Arrow::Error`. Caller is responsible for calling `#release` on the
    # returned batch.
    def take : RecordBatch
      b = batch
      @batch = nil
      b
    end

    # Returns the `Schema` of the leased batch.
    def schema : Schema
      batch.schema
    end

    # Returns the `ColumnArray`s of the leased batch.
    def columns : Array(ColumnArray)
      batch.columns
    end

    # Returns the logical row count of the leased batch.
    def row_count : Int32
      batch.row_count
    end

    # Returns the physical row count of the leased batch.
    def physical_row_count : Int32
      batch.physical_row_count
    end

    # Returns the number of columns in the leased batch.
    def column_count : Int32
      batch.column_count
    end

    # Returns the optional `SelectionVector` attached to the leased batch.
    def selection : SelectionVector?
      batch.selection
    end

    # Returns the optional changelog operation column attached to the leased batch.
    def ops : Int8Array?
      batch.ops
    end

    # Returns `true` if the leased batch has zero logical rows.
    def empty? : Bool
      batch.empty?
    end

    # Returns `true` if the leased batch has an attached `SelectionVector`.
    def filtered? : Bool
      batch.filtered?
    end

    # Returns `true` if the leased batch carries changelog operation tags.
    def changelog? : Bool
      batch.changelog?
    end

    # Returns the column array at zero-based position `index`.
    def [](index : Int32) : ColumnArray
      batch[index]
    end

    # Returns the column array named `name`, raising `SchemaError` if absent.
    def [](name : String) : ColumnArray
      batch[name]
    end

    # Zero-copy column projection returning a new owned `RecordBatch`.
    # Caller is responsible for calling `#release` on the returned batch.
    def project(indices : Array(Int32)) : RecordBatch
      batch.project(indices)
    end

    # Zero-copy logical row slice returning a new owned `RecordBatch`.
    # Caller is responsible for calling `#release` on the returned batch.
    def slice(offset : Int32, len : Int32) : RecordBatch
      batch.slice(offset, len)
    end

    # Expires this lease and releases the underlying `RecordBatch` if still active.
    protected def expire : Nil
      if b = @batch
        @batch = nil
        b.release
      end
    end
  end

  # Scoped `Iterator(LeasedBatch)` created by `BatchStream#with_batches`.
  #
  # Each call to `#next` expires and releases the previously yielded
  # `LeasedBatch` BEFORE pulling the next batch from the underlying stream,
  # enabling immediate slab recycling in `MemoryPool`.
  class BatchCursor
    include Iterator(LeasedBatch)

    @stream : BatchStream
    @current : LeasedBatch? = nil
    @closed : Bool = false

    # Creates a `BatchCursor` iterating over `stream`.
    def initialize(@stream : BatchStream)
    end

    # Returns the `Schema` shared by all batches in the underlying stream.
    def schema : Schema
      @stream.schema
    end

    # Expires the previously leased batch (if any), pulls the next batch from the
    # underlying stream, and yields it as a new `LeasedBatch`, or returns `stop`
    # and closes the stream at end-of-stream.
    def next : LeasedBatch | Iterator::Stop
      return stop if @closed
      if cur = @current
        @current = nil
        cur.expire
      end
      batch = @stream.next_batch
      unless batch
        close
        return stop
      end
      lease = LeasedBatch.new(batch)
      @current = lease
      lease
    end

    # Expires any currently leased batch and closes the underlying `BatchStream`.
    protected def close : Nil
      return if @closed
      @closed = true
      begin
        if cur = @current
          @current = nil
          cur.expire
        end
      ensure
        @stream.close
      end
    end
  end

  # Owns an ordered `Array(RecordBatch)` and yields batches sequentially,
  # deterministically releasing any unconsumed batches on `#close`.
  class ArrayBatchStream
    include BatchStream

    # Schema shared by every `RecordBatch` in this stream.
    getter schema : Schema

    @batches : Array(RecordBatch?)
    @index : Int32 = 0
    @closed : Bool = false

    # Creates an `ArrayBatchStream` taking ownership of `batches` conforming to `schema`.
    def initialize(@schema : Schema, batches : Array(RecordBatch) = [] of RecordBatch)
      @batches = Array(RecordBatch?).new(batches.size) { |i| batches[i] }
    end

    # Creates an `ArrayBatchStream` retaining handles to `batches` so the caller
    # keeps its own ownership of the input array.
    def self.from_retained(schema : Schema, batches : Array(RecordBatch)) : ArrayBatchStream
      retained = Array(RecordBatch).new(batches.size)
      begin
        batches.each { |b| retained << b.retain }
        new(schema, retained)
      rescue ex
        retained.each(&.release)
        raise ex
      end
    end

    # Returns the next owned `RecordBatch` from the backing array, or `nil` when exhausted.
    def next_batch : RecordBatch?
      return nil if @closed
      if @index < @batches.size
        b = @batches[@index]
        @batches[@index] = nil
        @index += 1
        return b
      end
      close
      nil
    end

    # Drains and returns all remaining unconsumed batches without releasing them.
    def collect_batches : Array(RecordBatch)
      drain_remaining_batches
    end

    # Transfers ownership of all unconsumed batches to the caller and closes the
    # stream without releasing the transferred batches.
    def drain_remaining_batches : Array(RecordBatch)
      return [] of RecordBatch if @closed
      @closed = true
      remaining = Array(RecordBatch).new(@batches.size - @index)
      while @index < @batches.size
        if b = @batches[@index]
          remaining << b
          @batches[@index] = nil
        end
        @index += 1
      end
      @batches.clear
      @index = 0
      remaining
    end

    # Releases all unconsumed batches and marks this stream as closed.
    def close : Nil
      return if @closed
      @closed = true
      while @index < @batches.size
        if b = @batches[@index]
          @batches[@index] = nil
          b.release
        end
        @index += 1
      end
      @batches.clear
    end
  end

  # Single-batch owning `BatchStream` that yields at most one `RecordBatch`
  # and releases it on `#close` if not consumed.
  class SingleBatchStream
    include BatchStream

    # Schema of the single `RecordBatch` yielded by this stream.
    getter schema : Schema

    @batch : RecordBatch?
    @closed : Bool = false

    # Creates a `SingleBatchStream` owning an optional single `batch` conforming to `schema`.
    def initialize(@schema : Schema, @batch : RecordBatch? = nil)
    end

    # Returns the owned `RecordBatch` on the first call, or `nil` thereafter.
    def next_batch : RecordBatch?
      return nil if @closed
      if b = @batch
        @batch = nil
        return b
      end
      @closed = true
      nil
    end

    # Releases the held `RecordBatch` if it has not yet been consumed.
    def close : Nil
      return if @closed
      @closed = true
      if b = @batch
        @batch = nil
        b.release
      end
    end
  end
end
