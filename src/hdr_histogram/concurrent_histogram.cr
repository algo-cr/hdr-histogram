module HDRHistogram
  # Lock-free, thread-safe High Dynamic Range (HDR) histogram safe for concurrent
  # recording from any number of fibers and `-Dexecution_context` OS threads.
  #
  # Recording performs only monotonic atomic bucket increments (`atomicrmw :add`)
  # and atomic summary updates—zero mutexes and zero heap allocations on the hot path.
  # Call `#snapshot` for an immutable `Histogram` copy suitable for consistent
  # multi-percentile reporting, or query `#value_at_percentile` / `#count_at_or_below`
  # directly.
  class ConcurrentHistogram
    getter geometry : Geometry

    @counts : Slice(Int64)
    @total_count = Atomic(Int64).new(0_i64)
    @sum = Atomic(Int64).new(0_i64)
    @min_value = Atomic(Int64).new(Int64::MAX)
    @max_value = Atomic(Int64).new(0_i64)

    def initialize(
      lowest_discernible_value : Int64 = 1_i64,
      highest_trackable_value : Int64 = 3_600_000_000_i64,
      significant_digits : Int32 = 3,
    )
      @geometry = Geometry.new(lowest_discernible_value, highest_trackable_value, significant_digits)
      @counts = Slice(Int64).new(@geometry.counts_len, 0_i64)
    end

    delegate lowest_discernible_value, highest_trackable_value, significant_digits, counts_len, to: @geometry

    # Lock-free O(1) recording of *value* (*count* times).
    # Returns `false` if *value* is negative or exceeds `highest_trackable_value`.
    @[AlwaysInline]
    def record(value : Int64, count : Int64 = 1_i64) : Bool
      return false if value < 0_i64 || count <= 0_i64 || value > @geometry.highest_trackable_value
      idx = @geometry.counts_index(value)
      return false if idx < 0 || idx >= @counts.size

      Atomic::Ops.atomicrmw(:add, @counts.to_unsafe + idx, count, :monotonic, false)
      @total_count.add(count, :relaxed)
      @sum.add(value &* count, :relaxed)
      update_min(value)
      update_max(value)
      true
    end

    # Records *value*, raising `OutOfRangeError` if outside the trackable range.
    def record!(value : Int64, count : Int64 = 1_i64) : Nil
      unless record(value, count)
        raise OutOfRangeError.new("Value #{value} (count=#{count}) outside trackable range [0, #{@geometry.highest_trackable_value}]")
      end
    end

    # Lock-free recording of *value*, clamping to `[0, highest_trackable_value]`.
    @[AlwaysInline]
    def record_clamped(value : Int64, count : Int64 = 1_i64) : Nil
      clamped = value < 0_i64 ? 0_i64 : (value > @geometry.highest_trackable_value ? @geometry.highest_trackable_value : value)
      record(clamped, count)
    end

    # Total number of recorded samples across all threads.
    def total_count : Int64
      @total_count.get(:relaxed)
    end

    # Sum of all recorded sample values.
    def sum : Int64
      @sum.get(:relaxed)
    end

    def empty? : Bool
      total_count == 0_i64
    end

    def min : Int64
      v = @min_value.get(:relaxed)
      v == Int64::MAX ? 0_i64 : v
    end

    def max : Int64
      @max_value.get(:relaxed)
    end

    def mean : Float64
      tc = total_count
      tc == 0_i64 ? 0.0 : sum.to_f64 / tc.to_f64
    end

    # Returns the cumulative count of recorded samples `<= value` using monotonic atomic loads.
    def count_at_or_below(value : Int64) : Int64
      return 0_i64 if value < 0_i64
      stop_idx = if value >= @geometry.highest_trackable_value
                   @counts.size - 1
                 else
                   idx = @geometry.counts_index(value)
                   idx >= @counts.size ? @counts.size - 1 : idx
                 end

      total = 0_i64
      ptr = @counts.to_unsafe
      i = 0
      while i <= stop_idx
        total &+= Atomic::Ops.load(ptr + i, :monotonic, false)
        i &+= 1
      end
      total
    end

    # Convenience percentile query via `#snapshot`.
    def value_at_percentile(percentile : Float64) : Int64
      snapshot.value_at_percentile(percentile)
    end

    # Captures a point-in-time non-atomic `Histogram` copy for consistent
    # multi-percentile reporting, merging, or serialization.
    def snapshot : Histogram
      n = @counts.size
      copy = Slice(Int64).new(n, 0_i64)
      src = @counts.to_unsafe
      dst = copy.to_unsafe
      total = 0_i64
      i = 0
      while i < n
        c = Atomic::Ops.load(src + i, :monotonic, false)
        dst[i] = c
        total &+= c
        i &+= 1
      end
      Histogram.new(@geometry, copy, total, @sum.get(:relaxed), @min_value.get(:relaxed), @max_value.get(:relaxed))
    end

    # Resets all buckets and counters to zero atomically.
    def reset : Nil
      ptr = @counts.to_unsafe
      n = @counts.size
      i = 0
      while i < n
        Atomic::Ops.store(ptr + i, 0_i64, :monotonic, false)
        i &+= 1
      end
      @total_count.set(0_i64, :relaxed)
      @sum.set(0_i64, :relaxed)
      @min_value.set(Int64::MAX, :relaxed)
      @max_value.set(0_i64, :relaxed)
    end

    @[AlwaysInline]
    private def update_min(value : Int64) : Nil
      cur = @min_value.get(:relaxed)
      while value < cur
        prev, ok = @min_value.compare_and_set(cur, value)
        break if ok
        cur = prev
      end
    end

    @[AlwaysInline]
    private def update_max(value : Int64) : Nil
      cur = @max_value.get(:relaxed)
      while value > cur
        prev, ok = @max_value.compare_and_set(cur, value)
        break if ok
        cur = prev
      end
    end
  end
end
