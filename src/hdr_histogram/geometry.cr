module HDRHistogram
  # Immutable bucket geometry shared by `Histogram` and `ConcurrentHistogram`.
  #
  # Implements the logarithmic bucket + linear sub-bucket layout of HdrHistogram:
  # - Bucket 0 covers `[0 .. sub_bucket_count - 1]` in steps of `2^unit_magnitude`.
  # - Each subsequent bucket `b >= 1` covers `[sub_bucket_half_count .. sub_bucket_count - 1]`
  #   scaled by `2^(b + unit_magnitude)`, preserving relative precision better than
  #   `10^-significant_digits` across the entire dynamic range.
  struct Geometry
    MIN_SIGNIFICANT_DIGITS = 1
    MAX_SIGNIFICANT_DIGITS = 5

    getter lowest_discernible_value : Int64
    getter highest_trackable_value : Int64
    getter significant_digits : Int32
    getter unit_magnitude : Int32
    getter sub_bucket_half_count_magnitude : Int32
    getter sub_bucket_half_count : Int32
    getter sub_bucket_count : Int32
    getter sub_bucket_mask : Int64
    getter bucket_count : Int32
    getter counts_len : Int32

    def initialize(
      @lowest_discernible_value : Int64,
      @highest_trackable_value : Int64,
      @significant_digits : Int32 = 3,
    )
      if @lowest_discernible_value < 1_i64
        raise ArgumentError.new("lowest_discernible_value must be >= 1, got #{@lowest_discernible_value}")
      end
      if @highest_trackable_value < @lowest_discernible_value * 2_i64
        raise ArgumentError.new("highest_trackable_value must be >= 2 * lowest_discernible_value")
      end
      unless MIN_SIGNIFICANT_DIGITS <= @significant_digits <= MAX_SIGNIFICANT_DIGITS
        raise ArgumentError.new("significant_digits must be in #{MIN_SIGNIFICANT_DIGITS}..#{MAX_SIGNIFICANT_DIGITS}, got #{@significant_digits}")
      end

      largest_single_unit = 2.0 * (10.0 ** @significant_digits)
      sub_bucket_mag = Math.log2(largest_single_unit).ceil.to_i32
      sub_bucket_mag = 1 if sub_bucket_mag < 1

      @unit_magnitude = Math.log2(@lowest_discernible_value.to_f64).floor.to_i32
      @sub_bucket_half_count_magnitude = sub_bucket_mag - 1
      if @unit_magnitude + sub_bucket_mag > 62
        raise ArgumentError.new("lowest_discernible_value and significant_digits overflow 64-bit integer range")
      end

      @sub_bucket_count = 1 << sub_bucket_mag
      @sub_bucket_half_count = @sub_bucket_count >> 1
      @sub_bucket_mask = (@sub_bucket_count - 1).to_i64 << @unit_magnitude

      @bucket_count = compute_bucket_count(@highest_trackable_value)
      @counts_len = (@bucket_count + 1) * @sub_bucket_half_count
    end

    # Maps a non-negative *value* to its flat counts array index in `O(1)` using
    # a single `leading_zeros_count` instruction.
    @[AlwaysInline]
    def counts_index(value : Int64) : Int32
      bucket_idx = bucket_index(value)
      sub_idx = sub_bucket_index(value, bucket_idx)
      flat_index(bucket_idx, sub_idx)
    end

    @[AlwaysInline]
    def bucket_index(value : Int64) : Int32
      pow2_ceiling = 64 - (value | @sub_bucket_mask).leading_zeros_count
      pow2_ceiling - @unit_magnitude - (@sub_bucket_half_count_magnitude + 1)
    end

    @[AlwaysInline]
    def sub_bucket_index(value : Int64, bucket_idx : Int32) : Int32
      (value >> (bucket_idx + @unit_magnitude)).to_i32!
    end

    @[AlwaysInline]
    def flat_index(bucket_idx : Int32, sub_bucket_idx : Int32) : Int32
      ((bucket_idx + 1) << @sub_bucket_half_count_magnitude) + (sub_bucket_idx - @sub_bucket_half_count)
    end

    # Lowest integer value that maps into flat bucket *index*.
    @[AlwaysInline]
    def lowest_value_at_index(index : Int32) : Int64
      if index < @sub_bucket_count
        index.to_i64 << @unit_magnitude
      else
        bucket_idx = (index >> @sub_bucket_half_count_magnitude) - 1
        sub_idx = (index & (@sub_bucket_half_count - 1)) + @sub_bucket_half_count
        sub_idx.to_i64 << (bucket_idx + @unit_magnitude)
      end
    end

    # Width of the equivalent value range represented by flat bucket *index*.
    @[AlwaysInline]
    def range_size_at_index(index : Int32) : Int64
      if index < @sub_bucket_count
        1_i64 << @unit_magnitude
      else
        bucket_idx = (index >> @sub_bucket_half_count_magnitude) - 1
        1_i64 << (bucket_idx + @unit_magnitude)
      end
    end

    # Highest integer value that maps into flat bucket *index*.
    @[AlwaysInline]
    def highest_value_at_index(index : Int32) : Int64
      low = lowest_value_at_index(index)
      width = range_size_at_index(index)
      high = low &+ (width - 1_i64)
      high < low ? Int64::MAX : high
    end

    # Midpoint value representative of flat bucket *index* (used for mean/std_dev).
    @[AlwaysInline]
    def median_value_at_index(index : Int32) : Float64
      low = lowest_value_at_index(index).to_f64
      width = range_size_at_index(index).to_f64
      low + (width - 1.0) * 0.5
    end

    # Highest integer value equivalent to *value* within this histogram's precision.
    def highest_equivalent_value(value : Int64) : Int64
      return value if value < 0_i64
      idx = counts_index(value)
      return @highest_trackable_value if idx >= @counts_len
      highest_value_at_index(idx)
    end

    # Lowest integer value equivalent to *value* within this histogram's precision.
    def lowest_equivalent_value(value : Int64) : Int64
      return value if value < 0_i64
      idx = counts_index(value)
      return @highest_trackable_value if idx >= @counts_len
      lowest_value_at_index(idx)
    end

    def compatible?(other : Geometry) : Bool
      @lowest_discernible_value == other.lowest_discernible_value &&
        @highest_trackable_value == other.highest_trackable_value &&
        @significant_digits == other.significant_digits
    end

    private def compute_bucket_count(highest : Int64) : Int32
      smallest_untrackable = @sub_bucket_count.to_i64 << @unit_magnitude
      buckets = 1
      while smallest_untrackable <= highest && smallest_untrackable > 0_i64
        buckets += 1
        break if smallest_untrackable > (Int64::MAX >> 1)
        smallest_untrackable <<= 1
      end
      buckets
    end
  end
end
