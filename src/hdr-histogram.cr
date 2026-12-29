require "math"

# Zero-dependency, pure-Crystal High Dynamic Range (HDR) Histogram (Gil Tene's
# HdrHistogram algorithm) with configurable significant-figure precision (`1..5`)
# across wide dynamic value ranges:
#
# - `HDRHistogram::Histogram` — single-threaded / externally-synchronized
#   histogram with `O(1)` recording, exact percentile queries, coordinated-omission
#   correction, merging, and `"HDR1"` binary serialization.
# - `HDRHistogram::ConcurrentHistogram` — lock-free atomic histogram safe for
#   concurrent recording across fibers and `-Dexecution_context` OS threads with
#   zero mutexes on the hot path.
#
# ```
# require "hdr-histogram"
#
# hist = HDRHistogram::Histogram.new(1_i64, 60_000_000_i64, significant_digits: 3)
# hist.record(120_i64)
# hist.record(450_i64)
# hist.value_at_percentile(99.0) # => 450
#
# concurrent = HDRHistogram::ConcurrentHistogram.new(1_i64, 60_000_000_i64, significant_digits: 3)
# concurrent.record(85_i64) # lock-free atomic increment
# snap = concurrent.snapshot
# snap.value_at_percentile(99.0)
# ```
module HDRHistogram
  # Current shard version.
  VERSION = "1.0.0"

  # Base exception for HDRHistogram errors.
  class Error < Exception
  end

  # Raised when a recorded value falls outside the configured trackable range.
  class OutOfRangeError < Error
  end

  # Raised when deserializing an invalid or truncated `"HDR1"` binary payload.
  class CorruptionError < Error
  end
end

require "./hdr_histogram/geometry"
require "./hdr_histogram/histogram"
require "./hdr_histogram/concurrent_histogram"
