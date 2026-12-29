module HDRHistogram
  # High Dynamic Range (HDR) histogram for single-threaded or externally
  # synchronized recording.
  #
  # Records non-negative integer values in `O(1)` with guaranteed relative error
  # better than `10^-significant_digits` across `[lowest_discernible_value, highest_trackable_value]`.
  #
  # Wire format (`#serialize` / `.deserialize`):
  # `[magic:"HDR1"][lowest:i64 LE][highest:i64 LE][sigfigs:u8][mode:u8 (0=sparse, 1=dense)][total_count:i64 LE][sum:i64 LE][min:i64 LE][max:i64 LE]`
  # - Sparse (`mode = 0`): `[non_zero_count:u32 LE]` + records of `[index:u32 LE][count:i64 LE]`
  # - Dense (`mode = 1`): `[counts_len:u32 LE]` + `counts_len` `Int64` LE values
  class Histogram
    MAGIC       = "HDR1".to_slice
    HEADER_SIZE =   54 # 4 + 8 + 8 + 1 + 1 + 8 + 8 + 8 + 8
    MODE_SPARSE = 0_u8
    MODE_DENSE  = 1_u8

    getter geometry : Geometry
    getter counts : Slice(Int64)
    getter total_count : Int64 = 0_i64
    getter sum : Int64 = 0_i64

    @min_value : Int64 = Int64::MAX
    @max_value : Int64 = 0_i64

    # Creates a new `Histogram` tracking `[lowest_discernible_value, highest_trackable_value]`
    # with *significant_digits* decimal digits of precision (`1..5`, default `3`).
    def initialize(
      lowest_discernible_value : Int64 = 1_i64,
      highest_trackable_value : Int64 = 3_600_000_000_i64,
      significant_digits : Int32 = 3,
    )
      @geometry = Geometry.new(lowest_discernible_value, highest_trackable_value, significant_digits)
      @counts = Slice(Int64).new(@geometry.counts_len, 0_i64)
    end

    # :nodoc:
    protected def initialize(
      @geometry : Geometry,
      @counts : Slice(Int64),
      @total_count : Int64,
      @sum : Int64,
      @min_value : Int64,
      @max_value : Int64,
    )
    end

    delegate lowest_discernible_value, highest_trackable_value, significant_digits, counts_len, to: @geometry

    # Returns `true` if no samples have been recorded.
    def empty? : Bool
      @total_count == 0_i64
    end

    # Minimum recorded value, or `0` if empty.
    def min : Int64
      @total_count == 0_i64 ? 0_i64 : @min_value
    end

    # Maximum recorded value, or `0` if empty.
    def max : Int64
      @total_count == 0_i64 ? 0_i64 : @max_value
    end

    # Records *value* (*count* times). Returns `false` if *value* is negative or
    # exceeds `highest_trackable_value`.
    @[AlwaysInline]
    def record(value : Int64, count : Int64 = 1_i64) : Bool
      return false if value < 0_i64 || count <= 0_i64 || value > @geometry.highest_trackable_value
      idx = @geometry.counts_index(value)
      return false if idx < 0 || idx >= @counts.size

      @counts.to_unsafe[idx] &+= count
      @total_count &+= count
      @sum &+= value &* count
      @min_value = value if value < @min_value
      @max_value = value if value > @max_value
      true
    end

    # Records *value* (*count* times), raising `OutOfRangeError` if out of bounds.
    def record!(value : Int64, count : Int64 = 1_i64) : Nil
      unless record(value, count)
        raise OutOfRangeError.new("Value #{value} (count=#{count}) outside trackable range [0, #{@geometry.highest_trackable_value}]")
      end
    end

    # Records *value*, clamping negative values to `0` and values above
    # `highest_trackable_value` to `highest_trackable_value`.
    @[AlwaysInline]
    def record_clamped(value : Int64, count : Int64 = 1_i64) : Nil
      clamped = value < 0_i64 ? 0_i64 : (value > @geometry.highest_trackable_value ? @geometry.highest_trackable_value : value)
      record(clamped, count)
    end

    # Records *value* and compensates for coordinated omission by back-filling
    # omitted samples spaced by *expected_interval* when `value > expected_interval`.
    def record_corrected(value : Int64, expected_interval : Int64, count : Int64 = 1_i64) : Bool
      return false unless record(value, count)
      if expected_interval > 0_i64 && value > expected_interval
        missing = value - expected_interval
        while missing >= expected_interval
          record(missing, count)
          missing -= expected_interval
        end
      end
      true
    end

    # Returns the value at *percentile* (`0.0..100.0`), matching HdrHistogram's
    # upper-equivalent-value semantics. Returns `0` if empty.
    def value_at_percentile(percentile : Float64) : Int64
      return 0_i64 if @total_count == 0_i64
      pct = percentile.clamp(0.0, 100.0)
      return min if pct == 0.0

      target = ((pct / 100.0) * @total_count.to_f64).ceil.to_i64
      target = 1_i64 if target < 1_i64
      target = @total_count if target > @total_count

      running = 0_i64
      ptr = @counts.to_unsafe
      n = @counts.size
      i = 0
      while i < n
        c = ptr[i]
        if c > 0_i64
          running &+= c
          if running >= target
            return @geometry.highest_value_at_index(i)
          end
        end
        i &+= 1
      end
      max
    end

    # Returns the cumulative count of recorded samples `<= value`.
    def count_at_or_below(value : Int64) : Int64
      return 0_i64 if @total_count == 0_i64 || value < 0_i64
      return @total_count if value >= @geometry.highest_trackable_value

      stop_idx = @geometry.counts_index(value)
      stop_idx = @counts.size - 1 if stop_idx >= @counts.size

      total = 0_i64
      ptr = @counts.to_unsafe
      i = 0
      while i <= stop_idx
        total &+= ptr[i]
        i &+= 1
      end
      total
    end

    # Returns the percentage (`0.0..100.0`) of recorded samples `<= value`.
    def percentile_at_or_below(value : Int64) : Float64
      return 0.0 if @total_count == 0_i64
      (count_at_or_below(value).to_f64 / @total_count.to_f64) * 100.0
    end

    # Arithmetic mean of recorded samples, or `0.0` if empty.
    def mean : Float64
      return 0.0 if @total_count == 0_i64
      @sum.to_f64 / @total_count.to_f64
    end

    # Population standard deviation estimated from bucket midpoints, or `0.0` if empty.
    def std_dev : Float64
      return 0.0 if @total_count == 0_i64
      avg = mean
      variance_sum = 0.0
      ptr = @counts.to_unsafe
      n = @counts.size
      i = 0
      while i < n
        c = ptr[i]
        if c > 0_i64
          diff = @geometry.median_value_at_index(i) - avg
          variance_sum += diff * diff * c.to_f64
        end
        i &+= 1
      end
      Math.sqrt(variance_sum / @total_count.to_f64)
    end

    # Yields `{value, count, cumulative_count, percentile}` for every non-zero bucket.
    def each_recorded(& : Int64, Int64, Int64, Float64 ->) : Nil
      return if @total_count == 0_i64
      running = 0_i64
      ptr = @counts.to_unsafe
      n = @counts.size
      total_f = @total_count.to_f64
      i = 0
      while i < n
        c = ptr[i]
        if c > 0_i64
          running &+= c
          yield @geometry.highest_value_at_index(i), c, running, (running.to_f64 / total_f) * 100.0
        end
        i &+= 1
      end
    end

    # Merges *other* into `self` in-place. Uses fast bucket-wise addition when
    # geometries match, or re-records bucket midpoints otherwise.
    def merge(other : Histogram) : self
      return self if other.empty?

      if @geometry.compatible?(other.geometry)
        dst = @counts.to_unsafe
        src = other.counts.to_unsafe
        n = @counts.size
        i = 0
        while i < n
          dst[i] &+= src[i]
          i &+= 1
        end
        @total_count &+= other.total_count
        @sum &+= other.sum
        @min_value = other.min if other.min < @min_value
        @max_value = other.max if other.max > @max_value
      else
        other.each_recorded do |val, count, _, _|
          record_clamped(val, count)
        end
      end
      self
    end

    # Resets all buckets and counters to zero.
    def reset : Nil
      @counts.fill(0_i64)
      @total_count = 0_i64
      @sum = 0_i64
      @min_value = Int64::MAX
      @max_value = 0_i64
    end

    # Returns a deep copy of this histogram.
    def dup : Histogram
      Histogram.new(@geometry, @counts.dup, @total_count, @sum, @min_value, @max_value)
    end

    def ==(other : Histogram) : Bool
      @geometry == other.geometry &&
        @total_count == other.total_count &&
        @sum == other.sum &&
        min == other.min &&
        max == other.max &&
        @counts == other.counts
    end

    # Serializes the histogram in compact `"HDR1"` binary format (sparse when < 50%
    # of buckets are non-zero, dense otherwise).
    def serialize : Bytes
      non_zero = 0
      ptr = @counts.to_unsafe
      n = @counts.size
      i = 0
      while i < n
        non_zero &+= 1 if ptr[i] > 0_i64
        i &+= 1
      end

      use_sparse = (non_zero * 12) < (n * 8)
      mode = use_sparse ? MODE_SPARSE : MODE_DENSE
      payload_bytes = use_sparse ? (4 + non_zero * 12) : (4 + n * 8)

      buf = Bytes.new(HEADER_SIZE + payload_bytes)
      MAGIC.copy_to(buf)
      IO::ByteFormat::LittleEndian.encode(@geometry.lowest_discernible_value, buf[4, 8])
      IO::ByteFormat::LittleEndian.encode(@geometry.highest_trackable_value, buf[12, 8])
      buf[20] = @geometry.significant_digits.to_u8
      buf[21] = mode
      IO::ByteFormat::LittleEndian.encode(@total_count, buf[22, 8])
      IO::ByteFormat::LittleEndian.encode(@sum, buf[30, 8])
      IO::ByteFormat::LittleEndian.encode(@min_value, buf[38, 8])
      IO::ByteFormat::LittleEndian.encode(@max_value, buf[46, 8])

      pos = HEADER_SIZE
      if use_sparse
        IO::ByteFormat::LittleEndian.encode(non_zero.to_u32, buf[pos, 4])
        pos += 4
        i = 0
        while i < n
          c = ptr[i]
          if c > 0_i64
            IO::ByteFormat::LittleEndian.encode(i.to_u32, buf[pos, 4])
            IO::ByteFormat::LittleEndian.encode(c, buf[pos + 4, 8])
            pos += 12
          end
          i &+= 1
        end
      else
        IO::ByteFormat::LittleEndian.encode(n.to_u32, buf[pos, 4])
        pos += 4
        i = 0
        while i < n
          IO::ByteFormat::LittleEndian.encode(ptr[i], buf[pos, 8])
          pos += 8
          i &+= 1
        end
      end

      buf
    end

    # Deserializes a `Histogram` from bytes produced by `#serialize`.
    def self.deserialize(bytes : Bytes) : Histogram
      if bytes.size < HEADER_SIZE + 4
        raise CorruptionError.new("Truncated HDRHistogram payload: got #{bytes.size} bytes")
      end
      unless bytes[0, 4] == MAGIC
        raise CorruptionError.new("Invalid HDRHistogram magic header")
      end

      lowest = IO::ByteFormat::LittleEndian.decode(Int64, bytes[4, 8])
      highest = IO::ByteFormat::LittleEndian.decode(Int64, bytes[12, 8])
      sigfigs = bytes[20].to_i32
      mode = bytes[21]
      total_count = IO::ByteFormat::LittleEndian.decode(Int64, bytes[22, 8])
      sum = IO::ByteFormat::LittleEndian.decode(Int64, bytes[30, 8])
      min_val = IO::ByteFormat::LittleEndian.decode(Int64, bytes[38, 8])
      max_val = IO::ByteFormat::LittleEndian.decode(Int64, bytes[46, 8])

      begin
        geom = Geometry.new(lowest, highest, sigfigs)
      rescue ex : ArgumentError
        raise CorruptionError.new("Invalid HDRHistogram geometry: #{ex.message}")
      end

      counts = Slice(Int64).new(geom.counts_len, 0_i64)
      count_entries = IO::ByteFormat::LittleEndian.decode(UInt32, bytes[HEADER_SIZE, 4]).to_i32
      pos = HEADER_SIZE + 4

      case mode
      when MODE_SPARSE
        expected = pos + count_entries * 12
        unless bytes.size == expected
          raise CorruptionError.new("Invalid HDRHistogram sparse payload length: expected #{expected}, got #{bytes.size}")
        end
        count_entries.times do
          idx = IO::ByteFormat::LittleEndian.decode(UInt32, bytes[pos, 4]).to_i32
          cnt = IO::ByteFormat::LittleEndian.decode(Int64, bytes[pos + 4, 8])
          if idx < 0 || idx >= counts.size || cnt < 0_i64
            raise CorruptionError.new("Corrupted HDRHistogram sparse entry")
          end
          counts[idx] = cnt
          pos += 12
        end
      when MODE_DENSE
        unless count_entries == counts.size && bytes.size == pos + count_entries * 8
          raise CorruptionError.new("Invalid HDRHistogram dense payload length")
        end
        count_entries.times do |i|
          cnt = IO::ByteFormat::LittleEndian.decode(Int64, bytes[pos, 8])
          raise CorruptionError.new("Negative HDRHistogram bucket count") if cnt < 0_i64
          counts[i] = cnt
          pos += 8
        end
      else
        raise CorruptionError.new("Unknown HDRHistogram serialization mode: #{mode}")
      end

      new(geom, counts, total_count, sum, min_val, max_val)
    end
  end
end
