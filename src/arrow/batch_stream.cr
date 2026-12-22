require "./record_batch"

module Arrow
  # Lightweight pull-based streaming interface for yielding `Arrow::RecordBatch`es.
  #
  # Ownership:
  # Each non-nil `RecordBatch` returned by `#next_batch` transfers ownership to the
  # caller, who is responsible for calling `#release` on it. Calling `#close`
  # releases any unconsumed buffered batches and underlying stream resources.
  module BatchStream
    abstract def schema : Schema
    abstract def next_batch : RecordBatch?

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
  end

  # Owns an ordered `Array(RecordBatch)` and yields batches sequentially,
  # deterministically releasing any unconsumed batches on `#close`.
  class ArrayBatchStream
    include BatchStream

    getter schema : Schema

    @batches : Array(RecordBatch)
    @index : Int32 = 0
    @closed : Bool = false

    def initialize(@schema : Schema, batches : Array(RecordBatch) = [] of RecordBatch)
      @batches = batches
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

    def next_batch : RecordBatch?
      return nil if @closed
      if @index < @batches.size
        b = @batches[@index]
        @index += 1
        return b
      end
      close
      nil
    end

    def collect_batches : Array(RecordBatch)
      drain_remaining_batches
    end

    # Transfers ownership of all unconsumed batches to the caller and closes the
    # stream without releasing the transferred batches.
    def drain_remaining_batches : Array(RecordBatch)
      return [] of RecordBatch if @closed
      @closed = true
      remaining = if @index == 0
                    out = @batches
                    @batches = [] of RecordBatch
                    out
                  elsif @index < @batches.size
                    out = @batches[@index..]
                    @batches.clear
                    out
                  else
                    @batches.clear
                    [] of RecordBatch
                  end
      @index = 0
      remaining
    end

    def close : Nil
      return if @closed
      @closed = true
      while @index < @batches.size
        @batches[@index].release
        @index += 1
      end
      @batches.clear
    end
  end

  # Single-batch owning `BatchStream` that yields at most one `RecordBatch`
  # and releases it on `#close` if not consumed.
  class SingleBatchStream
    include BatchStream

    getter schema : Schema

    @batch : RecordBatch?
    @closed : Bool = false

    def initialize(@schema : Schema, @batch : RecordBatch? = nil)
    end

    def next_batch : RecordBatch?
      return nil if @closed
      if b = @batch
        @batch = nil
        return b
      end
      @closed = true
      nil
    end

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
