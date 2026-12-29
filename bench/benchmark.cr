require "json"
require "../src/hdr-histogram"

module BenchHarness
  record Result,
    name : String,
    iterations : Int32,
    min_ms : Float64,
    median_ms : Float64,
    p95_ms : Float64,
    ops_per_sec : Float64,
    throughput : Float64,
    unit : String

  def self.run(
    name : String,
    units_per_iter : Float64,
    unit : String,
    warmup : Int32 = 3,
    iterations : Int32 = 15,
    reps : Int32 = 1,
    &block : -> UInt64
  ) : Result
    sink = 0_u64
    warmup.times { reps.times { sink &+= yield } }

    samples = Array(Float64).new(iterations)
    iterations.times do
      t0 = Time.instant
      reps.times { sink &+= yield }
      samples << (Time.instant - t0).total_milliseconds / reps.to_f64
    end

    raise "unreachable" if sink == 0xDEAD_BEEF_CAFE_BABE_u64 && samples.empty?

    sorted = samples.sort
    n = sorted.size
    min_ms = sorted.first
    median_ms = n.odd? ? sorted[n // 2] : (sorted[n // 2 - 1] + sorted[n // 2]) / 2.0
    p95_idx = Math.min(n - 1, ((0.95 * n).ceil.to_i - 1).clamp(0, n - 1))
    p95_ms = sorted[p95_idx]
    ops_per_sec = median_ms > 0.0 ? 1000.0 / median_ms : 0.0
    throughput = units_per_iter * ops_per_sec

    Result.new(name, iterations, min_ms, median_ms, p95_ms, ops_per_sec, throughput, unit)
  end

  private def self.round_ms(v : Float64) : Float64
    v < 0.1 ? v.round(6) : v.round(4)
  end

  def self.emit(shard : String, results : Array(Result), json_mode : Bool) : Nil
    if json_mode
      JSON.build(STDOUT) do |json|
        json.object do
          json.field "shard", shard
          json.field "benchmarks" do
            json.array do
              results.each do |r|
                json.object do
                  json.field "name", r.name
                  json.field "iterations", r.iterations
                  json.field "min_ms", round_ms(r.min_ms)
                  json.field "median_ms", round_ms(r.median_ms)
                  json.field "p95_ms", round_ms(r.p95_ms)
                  json.field "ops_per_sec", r.ops_per_sec.round(2)
                  json.field "throughput", r.throughput.round(3)
                  json.field "unit", r.unit
                end
              end
            end
          end
        end
      end
      STDOUT.puts
    else
      puts "=== #{shard} ==="
      printf "%-30s %5s %10s %10s %10s %12s %18s\n",
        "Benchmark", "Iters", "Min (ms)", "Med (ms)", "P95 (ms)", "Ops/s", "Throughput"
      puts "-" * 101
      results.each do |r|
        printf "%-30s %5d %10.4f %10.4f %10.4f %12.1f %12.2f %s\n",
          r.name, r.iterations, r.min_ms, r.median_ms, r.p95_ms, r.ops_per_sec, r.throughput, r.unit
      end
    end
  end
end

json_mode = ARGV.includes?("--json")
results = [] of BenchHarness::Result

n = 1_000_000
values = Array(Int64).new(1024) { |i| ((i * 7919) % 500_000 + 1).to_i64 }

hist = HDRHistogram::Histogram.new(1_i64, 60_000_000_i64, significant_digits: 3)
results << BenchHarness.run("record_1m_sig3", n.to_f64 / 1_000_000.0, "M ops/s") do
  hist.reset
  n.times { |i| hist.record(values.unsafe_fetch(i & 1023)) }
  hist.total_count.to_u64
end

ch = HDRHistogram::ConcurrentHistogram.new(1_i64, 60_000_000_i64, significant_digits: 3)
results << BenchHarness.run("concurrent_record_1m_sig3", n.to_f64 / 1_000_000.0, "M ops/s") do
  ch.reset
  n.times { |i| ch.record(values.unsafe_fetch(i & 1023)) }
  ch.total_count.to_u64
end

results << BenchHarness.run("percentile_p99_10k", 10_000.0 / 1_000.0, "K ops/s") do
  sum = 0_u64
  10_000.times { sum &+= hist.value_at_percentile(99.0).to_u64 }
  sum
end

results << BenchHarness.run("concurrent_snapshot_10k", 10_000.0 / 1_000.0, "K ops/s") do
  sum = 0_u64
  10_000.times { sum &+= ch.snapshot.total_count.to_u64 }
  sum
end

BenchHarness.emit("hdr-histogram", results, json_mode)
