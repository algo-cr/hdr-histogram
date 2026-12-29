# hdr-histogram

Zero-dependency, pure-Crystal **High Dynamic Range (HDR) Histogram** (Gil Tene’s HdrHistogram algorithm) with configurable significant-figure precision (`1..5`) across wide dynamic value ranges.

## Types

- **`HDRHistogram::Histogram`** — Single-threaded / externally-synchronized histogram with `O(1)` recording (`#record`, `#record_clamped`, `#record_corrected`), exact percentile queries (`#value_at_percentile`, `#count_at_or_below`, `#percentile_at_or_below`), summary statistics (`#min`, `#max`, `#mean`, `#std_dev`), `#merge`, and compact `"HDR1"` binary serialization (`#serialize` / `.deserialize`).
- **`HDRHistogram::ConcurrentHistogram`** — Lock-free atomic histogram safe for concurrent recording across fibers and `-Dexecution_context` OS threads with zero mutexes and zero allocations on the hot path, plus `#snapshot` for consistent multi-percentile reporting.

## Installation

Add this to your application's `shard.yml`:

```yaml
dependencies:
  hdr-histogram:
    github: algo-cr/hdr-histogram
    version: ~> 1.0.0
```

Requires Crystal `>= 1.22.0` and has zero third-party dependencies.

## Usage

```crystal
require "hdr-histogram"

# Track latencies from 1 µs to 60 seconds with 3 significant digits (< 0.1% error)
hist = HDRHistogram::Histogram.new(1_i64, 60_000_000_i64, significant_digits: 3)
hist.record(120_i64)
hist.record(450_i64)
hist.record(18_500_i64)

puts hist.value_at_percentile(50.0)
puts hist.value_at_percentile(99.0)
puts hist.mean

# Lock-free multi-threaded recording under -Dexecution_context
live = HDRHistogram::ConcurrentHistogram.new(1_i64, 60_000_000_i64, significant_digits: 3)
live.record(85_i64)
snap = live.snapshot
puts snap.value_at_percentile(99.9)
```

## Development

```bash
crystal tool format --check src spec bench
crystal spec
crystal spec -Dexecution_context
crystal build --release --no-debug -Dexecution_context bench/benchmark.cr -o /tmp/hdr-histogram-bench
/tmp/hdr-histogram-bench
/tmp/hdr-histogram-bench --json
```

## License

MIT — see [LICENSE](LICENSE).
