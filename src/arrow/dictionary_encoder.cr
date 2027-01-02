require "./array"
require "./primitive_array"
require "./utf8_view_array"

module Arrow
  # Owned result of off-GC dictionary encoding produced by `Arrow::DictionaryEncoder`.
  #
  # - `dictionary`: deduplicated non-null dictionary values (`Utf8ViewArray` or `PrimitiveArray(T)`)
  # - `codes`: off-GC `UInt32` code buffer of length `code_count` (`input.length` when
  #   `dense_non_null == false`, or `non_null_count` when `dense_non_null == true`)
  # - `unique_count`: number of unique dictionary entries (`dictionary.length`)
  # - `code_count`: number of `UInt32` codes stored in `codes`
  struct DictionaryEncodingResult
    # Deduplicated non-null dictionary values (`Utf8ViewArray` or `PrimitiveArray(T)`).
    getter dictionary : ColumnArray
    # Off-GC `UInt32` code buffer of length `#code_count`.
    getter codes : AlignedBuffer
    # Number of unique dictionary entries (`dictionary.length`).
    getter unique_count : Int32
    # Number of `UInt32` codes stored in `#codes`.
    getter code_count : Int32

    # Wraps an owned `dictionary` array and `codes` buffer produced by `DictionaryEncoder`.
    def initialize(
      @dictionary : ColumnArray,
      @codes : AlignedBuffer,
      @unique_count : Int32,
      @code_count : Int32,
    )
    end

    # Returns a raw typed pointer to the `UInt32` code buffer.
    @[AlwaysInline]
    def codes_ptr : Pointer(UInt32)
      @codes.as_ptr(UInt32)
    end

    # Deterministically releases both `#dictionary` and `#codes` back to their `MemoryPool`.
    def release : Nil
      @dictionary.release
      @codes.release
    end
  end

  # Off-GC, zero-leak dictionary encoder for `Utf8ViewArray` and `PrimitiveArray(T)`.
  #
  # Combines a stack-allocated 1024-slot pre-probe (for instant zero-allocation
  # rejection of high-cardinality columns) with pool-backed open-addressed flat
  # hash tables.
  #
  # ```
  # pool = Arrow::MemoryPool.new
  # col = Arrow::Utf8ViewArray.from_values(["us", "eu", "us", "eu", "us"], pool: pool)
  # if res = Arrow::DictionaryEncoder.encode_utf8_view?(col, pool: pool)
  #   res.unique_count # => 2
  #   res.release
  # end
  # col.release
  # ```
  module DictionaryEncoder
    extend self

    # 64-bit Fibonacci hashing multiplier (`floor(2^64 / phi)`).
    private FIB_HASH_MULT = 11400714819323198485_u64
    @@seed : UInt64 = Random::Secure.rand(UInt64) | 1_u64

    # Seeded SplitMix64 finalizer for hashing 64-bit primitive keys.
    @[AlwaysInline]
    private def mix64(k : UInt64) : UInt64
      x = k ^ @@seed
      x = (x ^ (x >> 30)) &* 0xbf58476d1ce4e5b9_u64
      x = (x ^ (x >> 27)) &* 0x94d049bb133111eb_u64
      x ^ (x >> 31)
    end

    # Open-addressed hash table slot for UTF-8 dictionary encoding.
    private struct DictUtf8Slot
      # Seeded 64-bit hash of the string entry.
      property hash : UInt64
      # 1-based dictionary code (`0` indicates an empty slot).
      property code_plus_1 : UInt32
      # Byte length of the string entry for fast rejection before byte comparison.
      property slen : Int32

      # Creates a `DictUtf8Slot` with the given hash, 1-based code, and byte length.
      def initialize(@hash : UInt64 = 0_u64, @code_plus_1 : UInt32 = 0_u32, @slen : Int32 = 0)
      end
    end

    # Open-addressed hash table slot for primitive dictionary encoding.
    private struct DictPrimSlot
      # Raw bitwise `UInt64` representation of the primitive key.
      property key : UInt64
      # 1-based dictionary code (`0` indicates an empty slot).
      property code_plus_1 : UInt32
      # Explicit 4-byte padding for 16-byte slot alignment.
      property _pad : UInt32

      # Creates a `DictPrimSlot` with the given bitwise key and 1-based code.
      def initialize(@key : UInt64 = 0_u64, @code_plus_1 : UInt32 = 0_u32, @_pad : UInt32 = 0_u32)
      end
    end

    # Returns the smallest power-of-two exponent (>= 4, i.e. 16 slots) whose capacity >= `min_cap`.
    @[AlwaysInline]
    private def next_pow2_log2(min_cap : Int32) : Int32
      log2 = 4 # minimum 16 slots
      while (1 << log2) < min_cap
        log2 += 1
      end
      log2
    end

    # Computes a seeded 64-bit hash for the `StringView` at `v_ptr`.
    @[AlwaysInline]
    private def hash_string_view(v_ptr : Pointer(StringView), data_bufs : Array(AlignedBuffer)) : UInt64
      if v_ptr.value.length.to_u32! <= StringView::INLINE_MAX_LEN
        words = v_ptr.as(Pointer(UInt64))
        mix_step(mix_step(@@seed ^ words[0]) ^ words[1])
      else
        # Checks the view, so that later uses of it need not.
        bytes = StringView.bytes_at(v_ptr, data_bufs)
        hash_seeded_bytes(bytes.to_unsafe, bytes.size)
      end
    end

    # Computes a seeded 64-bit hash over `size` bytes starting at `ptr`.
    @[AlwaysInline]
    private def hash_seeded_bytes(ptr : Pointer(UInt8), size : Int32) : UInt64
      hash = @@seed ^ size.to_u64!
      while size > 8
        word = 0_u64
        ptr.copy_to(pointerof(word).as(Pointer(UInt8)), 8)
        hash = mix_step(hash ^ word)
        ptr += 8
        size &-= 8
      end
      word = 0_u64
      ptr.copy_to(pointerof(word).as(Pointer(UInt8)), size) if size > 0
      mix_step(hash ^ word)
    end

    # Single 128-bit multiply-xorshift mixing step for string hashing.
    @[AlwaysInline]
    private def mix_step(word : UInt64) : UInt64
      product = word.to_u128! &* 0x9E37_79B9_7F4A_7C15_u64
      (product >> 64).to_u64! ^ product.to_u64! ^ (word >> 32)
    end

    # Extracts the raw bitwise `UInt64` representation of primitive value `v`.
    @[AlwaysInline]
    private def prim_key_bits(v : T) : UInt64 forall T
      {% if T == Int8 %}
        v.to_u8!.to_u64
      {% elsif T == Int16 %}
        v.to_u16!.to_u64
      {% elsif T == Int32 %}
        v.to_u32!.to_u64
      {% elsif T == Int64 %}
        v.to_u64!
      {% elsif T == UInt8 %}
        v.to_u64
      {% elsif T == UInt16 %}
        v.to_u64
      {% elsif T == UInt32 %}
        v.to_u64
      {% elsif T == UInt64 %}
        v
      {% elsif T == Float16 %}
        v.bits.to_u64
      {% elsif T == Float32 %}
        v.unsafe_as(UInt32).to_u64
      {% elsif T == Float64 %}
        v.unsafe_as(UInt64)
      {% else %}
        {% raise "Unsupported primitive dictionary key type: #{T}" %}
      {% end %}
    end

    # Distinct fraction of a probe sample above which the whole column is judged too
    # high-cardinality. `n` draws from `m` equally likely values contain about
    # `n * n / 2m` repeats, so a column right at the allowed `m = max_unique` still
    # shows a distinct fraction of `1 - n / 2m`; half that many repeats is the cutoff.
    private def probe_distinct_ratio(len : Int32, sample_n : Int32, max_unique : Int32, max_unique_ratio : Float64) : Float64
      return max_unique_ratio if sample_n == len
      Math.max(Math.max(max_unique_ratio, 0.85), 1.0 - sample_n / (4.0 * max_unique))
    end

    # Stack-allocated 1024-slot pre-probe that quickly rejects high-cardinality UTF-8 columns.
    private def high_cardinality_utf8_probe?(
      col : Utf8ViewArray,
      effective_max_unique : Int32,
      max_unique_ratio : Float64,
      max_dict_bytes : Int64,
    ) : Bool
      len = col.length
      return false if len < 128

      probe_slots = StaticArray(UInt64, 1024).new(0_u64)
      pptr = probe_slots.to_unsafe
      views_ptr = col.views_ptr
      data_bufs = col.data_buffers
      validity = col.null_count > 0 ? col.validity : nil

      sample_n = Math.min(len, 512)
      step = Math.max(1, len // sample_n)
      sampled = 0
      distinct = 0
      sampled_bytes = 0_i64
      idx = 0

      while idx < len && sampled < sample_n
        if validity.nil? || validity.valid?(idx)
          sampled &+= 1
          v_ptr = views_ptr + idx
          h = hash_string_view(v_ptr, data_bufs)
          h = 1_u64 if h == 0_u64 # zero marks an empty probe slot
          slot = (h & 1023_u64).to_i32
          loop do
            cur = pptr[slot]
            if cur == 0_u64
              pptr[slot] = h
              distinct &+= 1
              sampled_bytes &+= v_ptr.value.length.to_i64
              return true if distinct > effective_max_unique || sampled_bytes > max_dict_bytes
              break
            elsif cur == h
              break
            end
            slot = (slot + 1) & 1023
          end
        end
        idx &+= step
      end

      return false if max_unique_ratio >= 1.0
      sampled >= 64 && distinct.to_f64 > sampled.to_f64 * probe_distinct_ratio(len, sample_n, effective_max_unique, max_unique_ratio)
    ensure
      Arrow.keep_alive(col)
    end

    # Stack-allocated 1024-slot pre-probe that quickly rejects high-cardinality primitive columns.
    private def high_cardinality_prim_probe?(
      col : PrimitiveArray(T),
      effective_max_unique : Int32,
      max_unique_ratio : Float64,
    ) : Bool forall T
      len = col.length
      return false if len < 128

      probe_slots = StaticArray(UInt64, 1024).new(0_u64)
      pptr = probe_slots.to_unsafe
      ptr = col.values_ptr
      validity = col.null_count > 0 ? col.validity : nil

      sample_n = Math.min(len, 512)
      step = Math.max(1, len // sample_n)
      sampled = 0
      distinct = 0
      idx = 0

      while idx < len && sampled < sample_n
        if validity.nil? || validity.valid?(idx)
          sampled &+= 1
          k = prim_key_bits(ptr[idx])
          h = k &* FIB_HASH_MULT
          slot = (h >> 54).to_i32
          h = 1_u64 if h == 0_u64
          loop do
            cur = pptr[slot]
            if cur == 0_u64
              pptr[slot] = h
              distinct &+= 1
              return true if distinct > effective_max_unique
              break
            elsif cur == h
              break
            end
            slot = (slot + 1) & 1023
          end
        end
        idx &+= step
      end

      return false if max_unique_ratio >= 1.0
      sampled >= 64 && distinct.to_f64 > sampled.to_f64 * probe_distinct_ratio(len, sample_n, effective_max_unique, max_unique_ratio)
    ensure
      Arrow.keep_alive(col)
    end

    # Attempts off-GC dictionary encoding of `col : Utf8ViewArray`.
    # Returns `nil` (with zero `MemoryPool` leaks) if `col` is empty, all-null,
    # or exceeds `max_unique_ratio`, `max_unique_count`, or `max_dict_bytes`.
    def encode_utf8_view?(
      col : Utf8ViewArray,
      pool : MemoryPool = MemoryPool.default,
      max_unique_ratio : Float64 = 0.5,
      max_unique_count : Int32 = 65_536,
      max_dict_bytes : Int64 = 1_048_576_i64,
      dense_non_null : Bool = false,
    ) : DictionaryEncodingResult?
      len = col.length
      return nil if len == 0 || max_unique_count <= 0 || max_unique_ratio <= 0.0 || max_dict_bytes < 0_i64

      null_count = col.null_count
      non_null = len - null_count
      return nil if non_null <= 0

      ratio_limit = (non_null.to_f64 * max_unique_ratio).floor.to_i64
      effective_max_unique = Math.min(max_unique_count.to_i64, ratio_limit).to_i32
      return nil if effective_max_unique < 1

      return nil if high_cardinality_utf8_probe?(col, effective_max_unique, max_unique_ratio, max_dict_bytes)

      init_log2 = next_pow2_log2(Math.min(effective_max_unique.to_i64 * 2_i64, 256_i64).to_i32)
      cap = 1_i64 << init_log2
      mask = cap - 1
      grow_at = (cap * 7) // 10
      uviews_cap = Math.max(16, Math.min(effective_max_unique, 256))

      has_nulls = null_count > 0
      code_count = dense_non_null ? non_null : len
      zero_codes = !dense_non_null && has_nulls

      codes_buf : AlignedBuffer? = AlignedBuffer.allocate(code_count.to_i64 * 4_i64, pool: pool, zero: zero_codes)
      slots_buf : AlignedBuffer? = nil
      uviews_buf : AlignedBuffer? = nil
      vb : Utf8ViewArrayBuilder? = nil
      vals_col : Utf8ViewArray? = nil

      begin
        slots_buf = AlignedBuffer.allocate(cap.to_i64 * sizeof(DictUtf8Slot).to_i64, pool: pool, zero: true)
        uviews_buf = AlignedBuffer.allocate(uviews_cap.to_i64 * sizeof(StringView).to_i64, pool: pool, zero: false)

        codes_ptr = codes_buf.not_nil!.as_ptr(UInt32)
        slots_ptr = slots_buf.not_nil!.as_ptr(DictUtf8Slot)
        uviews_ptr = uviews_buf.not_nil!.as_ptr(StringView)

        views_ptr = col.views_ptr
        data_bufs = col.data_buffers
        data_bufs_ptr = data_bufs.to_unsafe
        validity = has_nulls ? col.validity : nil
        v_aligned = !validity.nil? && (validity.bit_offset & 7) == 0
        v_bytes = v_aligned ? (validity.not_nil!.buffer.data_ptr + (validity.not_nil!.bit_offset >> 3)) : Pointer(UInt8).null

        unique_count = 0
        dict_bytes = 0_i64
        out_idx = 0
        aborted = false

        i = 0
        while i < len
          if validity
            is_valid = v_aligned ? (((v_bytes[i >> 3] >> (i & 7)) & 1_u8) != 0_u8) : validity.valid?(i)
            unless is_valid
              i &+= 1
              next
            end
          end

          v_ptr = views_ptr + i
          slen = v_ptr.value.length
          h = hash_string_view(v_ptr, data_bufs)

          slot = (h & mask.to_u64).to_i64!
          code = 0_u32
          loop do
            entry = slots_ptr[slot]
            cp1 = entry.code_plus_1
            if cp1 == 0_u32
              if unique_count >= effective_max_unique || dict_bytes + slen.to_i64 > max_dict_bytes
                aborted = true
                break
              end

              if unique_count >= grow_at
                new_cap = cap << 1
                new_mask = new_cap - 1
                new_slots_buf = AlignedBuffer.allocate(new_cap.to_i64 * sizeof(DictUtf8Slot).to_i64, pool: pool, zero: true)
                new_slots_ptr = new_slots_buf.as_ptr(DictUtf8Slot)
                old_i = 0_i64
                while old_i < cap
                  oe = slots_ptr[old_i]
                  if oe.code_plus_1 != 0_u32
                    ns = (oe.hash & new_mask.to_u64).to_i64!
                    while new_slots_ptr[ns].code_plus_1 != 0_u32
                      ns = (ns + 1) & new_mask
                    end
                    new_slots_ptr[ns] = oe
                  end
                  old_i &+= 1
                end
                slots_buf.not_nil!.release
                slots_buf = new_slots_buf
                slots_ptr = new_slots_ptr
                cap = new_cap
                mask = new_mask
                grow_at = (cap * 7) // 10

                slot = (h & mask.to_u64).to_i64!
                while slots_ptr[slot].code_plus_1 != 0_u32
                  slot = (slot + 1) & mask
                end
              end

              if unique_count >= uviews_cap
                new_ucap = Math.min(effective_max_unique.to_i64, uviews_cap.to_i64 * 2_i64).to_i32
                new_uviews_buf = AlignedBuffer.allocate(new_ucap.to_i64 * sizeof(StringView).to_i64, pool: pool, zero: false)
                AlignedLibC.memcpy(
                  new_uviews_buf.data_ptr.as(Void*),
                  uviews_ptr.as(Void*),
                  (unique_count.to_i64 * sizeof(StringView).to_i64).to_u64
                )
                uviews_buf.not_nil!.release
                uviews_buf = new_uviews_buf
                uviews_ptr = new_uviews_buf.as_ptr(StringView)
                uviews_cap = new_ucap
              end

              code = unique_count.to_u32
              slots_ptr[slot] = DictUtf8Slot.new(h, code + 1_u32, slen)
              uviews_ptr[unique_count] = v_ptr.value
              unique_count &+= 1
              dict_bytes &+= slen.to_i64
              break
            elsif entry.hash == h && entry.slen == slen
              cand = cp1 - 1_u32
              ev_ptr = uviews_ptr + cand
              matched = if slen == 0
                          true
                        elsif slen <= StringView::INLINE_MAX_LEN
                          v_ptr.as(Pointer(UInt64))[0] == ev_ptr.as(Pointer(UInt64))[0] &&
                            v_ptr.as(Pointer(UInt64))[1] == ev_ptr.as(Pointer(UInt64))[1]
                        else
                          ev_ptr.value.prefix == v_ptr.value.prefix &&
                            begin
                              sptr_o = data_bufs_ptr[v_ptr.value.buffer_index].data_ptr + v_ptr.value.buffer_offset
                              eptr = data_bufs_ptr[ev_ptr.value.buffer_index].data_ptr + ev_ptr.value.buffer_offset
                              BytesUtil.bytes_equal_fast?(sptr_o, eptr, slen)
                            end
                        end
              if matched
                code = cand
                break
              end
            end
            slot = (slot + 1) & mask
          end

          break if aborted
          if dense_non_null
            codes_ptr[out_idx] = code
            out_idx &+= 1
          else
            codes_ptr[i] = code
          end
          i &+= 1
        end

        slots_buf.try(&.release)
        slots_buf = nil

        return nil if aborted || unique_count == 0

        builder = Utf8ViewArrayBuilder.new(unique_count, pool: pool)
        vb = builder
        c = 0
        while c < unique_count
          uv_ptr = uviews_ptr + c
          ulen = uv_ptr.value.length
          uptr = if ulen <= StringView::INLINE_MAX_LEN
                   uv_ptr.as(Pointer(UInt8)) + 4
                 else
                   data_bufs_ptr[uv_ptr.value.buffer_index].data_ptr + uv_ptr.value.buffer_offset
                 end
          builder.append_bytes(Bytes.new(uptr, ulen))
          c &+= 1
        end
        vals_col = builder.finish
        vb = nil

        uviews_buf.try(&.release)
        uviews_buf = nil

        owned_dict = vals_col.not_nil!
        owned_codes = codes_buf.not_nil!
        vals_col = nil
        codes_buf = nil

        DictionaryEncodingResult.new(owned_dict, owned_codes, unique_count, code_count)
      ensure
        vb.try(&.release)
        vals_col.try(&.release)
        slots_buf.try(&.release)
        uviews_buf.try(&.release)
        codes_buf.try(&.release)
      end
    ensure
      Arrow.keep_alive(col, slots_buf, uviews_buf, codes_buf)
    end

    # Attempts off-GC dictionary encoding of any `PrimitiveArray(T)` whose elements
    # are at most eight bytes wide (integers and floats, under any logical type).
    # Uses bitwise `UInt64` keys so `-0.0` and `+0.0` remain distinct and `NaN` bit patterns
    # deduplicate cleanly without violating floating-point equality semantics.
    # Returns `nil` (with zero `MemoryPool` leaks) if `col` is empty, all-null, or exceeds
    # `max_unique_ratio` / `max_unique_count`.
    def encode_primitive?(
      col : PrimitiveArray(T),
      pool : MemoryPool = MemoryPool.default,
      max_unique_ratio : Float64 = 0.5,
      max_unique_count : Int32 = 65_536,
      dense_non_null : Bool = false,
    ) : DictionaryEncodingResult? forall T
      len = col.length
      return nil if len == 0 || max_unique_count <= 0 || max_unique_ratio <= 0.0

      null_count = col.null_count
      non_null = len - null_count
      return nil if non_null <= 0

      ratio_limit = (non_null.to_f64 * max_unique_ratio).floor.to_i64
      effective_max_unique = Math.min(max_unique_count.to_i64, ratio_limit).to_i32
      return nil if effective_max_unique < 1

      return nil if high_cardinality_prim_probe?(col, effective_max_unique, max_unique_ratio)

      log2_cap = next_pow2_log2(Math.min(effective_max_unique.to_i64 * 2_i64, 256_i64).to_i32)
      cap = 1_i64 << log2_cap
      mask = cap - 1
      shift = 64 - log2_cap
      grow_at = (cap * 7) // 10
      vals_cap = Math.max(16, Math.min(effective_max_unique, 256))

      has_nulls = null_count > 0
      code_count = dense_non_null ? non_null : len
      zero_codes = !dense_non_null && has_nulls

      codes_buf : AlignedBuffer? = AlignedBuffer.allocate(code_count.to_i64 * 4_i64, pool: pool, zero: zero_codes)
      slots_buf : AlignedBuffer? = nil
      vals_buf : AlignedBuffer? = nil
      dict_buf : AlignedBuffer? = nil
      vals_col : PrimitiveArray(T)? = nil

      begin
        slots_buf = AlignedBuffer.allocate(cap.to_i64 * sizeof(DictPrimSlot).to_i64, pool: pool, zero: true)
        vals_buf = AlignedBuffer.allocate(vals_cap.to_i64 * sizeof(T).to_i64, pool: pool, zero: false)

        codes_ptr = codes_buf.not_nil!.as_ptr(UInt32)
        slots_ptr = slots_buf.not_nil!.as_ptr(DictPrimSlot)
        vals_ptr = vals_buf.not_nil!.as_ptr(T)

        ptr = col.values_ptr
        validity = has_nulls ? col.validity : nil
        v_aligned = !validity.nil? && (validity.bit_offset & 7) == 0
        v_bytes = v_aligned ? (validity.not_nil!.buffer.data_ptr + (validity.not_nil!.bit_offset >> 3)) : Pointer(UInt8).null

        unique_count = 0
        out_idx = 0
        aborted = false

        i = 0
        while i < len
          if validity
            is_valid = v_aligned ? (((v_bytes[i >> 3] >> (i & 7)) & 1_u8) != 0_u8) : validity.valid?(i)
            unless is_valid
              i &+= 1
              next
            end
          end

          v = ptr[i]
          k = prim_key_bits(v)
          slot = (mix64(k) >> shift).to_i64!
          code = 0_u32

          loop do
            entry = slots_ptr[slot]
            cp1 = entry.code_plus_1
            if cp1 == 0_u32
              if unique_count >= effective_max_unique
                aborted = true
                break
              end

              if unique_count >= grow_at
                new_log2 = log2_cap + 1
                new_cap = 1_i64 << new_log2
                new_mask = new_cap - 1
                new_shift = 64 - new_log2
                new_slots_buf = AlignedBuffer.allocate(new_cap.to_i64 * sizeof(DictPrimSlot).to_i64, pool: pool, zero: true)
                new_slots_ptr = new_slots_buf.as_ptr(DictPrimSlot)
                old_i = 0_i64
                while old_i < cap
                  oe = slots_ptr[old_i]
                  if oe.code_plus_1 != 0_u32
                    ns = (mix64(oe.key) >> new_shift).to_i64!
                    while new_slots_ptr[ns].code_plus_1 != 0_u32
                      ns = (ns + 1) & new_mask
                    end
                    new_slots_ptr[ns] = oe
                  end
                  old_i &+= 1
                end
                slots_buf.not_nil!.release
                slots_buf = new_slots_buf
                slots_ptr = new_slots_ptr
                log2_cap = new_log2
                cap = new_cap
                mask = new_mask
                shift = new_shift
                grow_at = (cap * 7) // 10

                slot = (mix64(k) >> shift).to_i64!
                while slots_ptr[slot].code_plus_1 != 0_u32
                  slot = (slot + 1) & mask
                end
              end

              if unique_count >= vals_cap
                new_vcap = Math.min(effective_max_unique.to_i64, vals_cap.to_i64 * 2_i64).to_i32
                new_vals_buf = AlignedBuffer.allocate(new_vcap.to_i64 * sizeof(T).to_i64, pool: pool, zero: false)
                AlignedLibC.memcpy(
                  new_vals_buf.data_ptr.as(Void*),
                  vals_ptr.as(Void*),
                  (unique_count.to_i64 * sizeof(T).to_i64).to_u64
                )
                vals_buf.not_nil!.release
                vals_buf = new_vals_buf
                vals_ptr = new_vals_buf.as_ptr(T)
                vals_cap = new_vcap
              end

              code = unique_count.to_u32
              slots_ptr[slot] = DictPrimSlot.new(k, code + 1_u32)
              vals_ptr[unique_count] = v
              unique_count &+= 1
              break
            elsif entry.key == k
              code = cp1 - 1_u32
              break
            end
            slot = (slot + 1) & mask
          end

          break if aborted
          if dense_non_null
            codes_ptr[out_idx] = code
            out_idx &+= 1
          else
            codes_ptr[i] = code
          end
          i &+= 1
        end

        slots_buf.try(&.release)
        slots_buf = nil

        return nil if aborted || unique_count == 0

        exact_bytes = unique_count.to_i64 * sizeof(T).to_i64
        vb_owned = vals_buf.not_nil!
        if vb_owned.byte_length == exact_bytes
          dict_buf = vb_owned
          vals_buf = nil
        else
          dict_buf = vb_owned.slice(0_i64, exact_bytes)
          vb_owned.release
          vals_buf = nil
        end

        vals_col = PrimitiveArray(T).new(dict_buf.not_nil!, unique_count, nil, col.data_type)
        dict_buf = nil

        owned_dict = vals_col.not_nil!
        owned_codes = codes_buf.not_nil!
        vals_col = nil
        codes_buf = nil

        DictionaryEncodingResult.new(owned_dict, owned_codes, unique_count, code_count)
      ensure
        vals_col.try(&.release)
        dict_buf.try(&.release)
        vals_buf.try(&.release)
        slots_buf.try(&.release)
        codes_buf.try(&.release)
      end
    ensure
      Arrow.keep_alive(col, slots_buf, vals_buf, codes_buf)
    end
  end
end
