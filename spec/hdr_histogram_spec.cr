require "./spec_helper"

describe HDRHistogram::Histogram do
  it "records values accurately across a wide dynamic range with 3 significant digits" do
    hist = HDRHistogram::Histogram.new(1_i64, 3_600_000_000_i64, significant_digits: 3)
    hist.empty?.should be_true
    hist.value_at_percentile(99.0).should eq 0_i64

    # 10,000 samples from 1..10_000 plus a 1% tail at 500_000
    9_900.times { |i| hist.record!((i + 1).to_i64) }
    100.times { hist.record!(500_000_i64) }

    hist.total_count.should eq 10_000_i64
    hist.min.should eq 1_i64
    hist.max.should eq 500_000_i64

    p50 = hist.value_at_percentile(50.0)
    p95 = hist.value_at_percentile(95.0)
    p99 = hist.value_at_percentile(99.0)
    p999 = hist.value_at_percentile(99.9)

    (p50 - 5_000).abs.should be <= 5
    (p95 - 9_500).abs.should be <= 10
    (p99 - 9_900).abs.should be <= 10
    (p999 - 500_000).abs.should be <= 500

    hist.count_at_or_below(5_000_i64).should be >= 5_000_i64
    hist.count_at_or_below(10_000_i64).should eq 9_900_i64
    hist.count_at_or_below(600_000_i64).should eq 10_000_i64
    hist.percentile_at_or_below(10_000_i64).should be_close(99.0, 0.01)
  end

  it "maintains relative precision guarantee (< 10^-sigfigs) across powers of 10" do
    [1, 2, 3].each do |sigfigs|
      hist = HDRHistogram::Histogram.new(1_i64, 1_000_000_000_i64, significant_digits: sigfigs)
      max_rel_error = 1.0 / (10.0 ** sigfigs)
      [1_i64, 10_i64, 123_i64, 1_234_i64, 54_321_i64, 987_654_i64, 123_456_789_i64].each do |v|
        hist.reset
        hist.record!(v)
        got = hist.value_at_percentile(50.0)
        got.should be >= v
        rel_err = (got - v).to_f64 / v.to_f64
        rel_err.should be <= max_rel_error
      end
    end
  end

  it "supports coordinated omission correction, clamping, mean, std_dev, merge, and serialization" do
    hist = HDRHistogram::Histogram.new(1_i64, 1_000_000_i64, significant_digits: 3)
    hist.record_corrected(1_000_i64, expected_interval: 200_i64).should be_true
    # Records 1000, 800, 600, 400, 200
    hist.total_count.should eq 5_i64
    hist.mean.should be_close(600.0, 1.0)
    hist.std_dev.should be_close(282.84, 2.0)

    other = HDRHistogram::Histogram.new(1_i64, 1_000_000_i64, significant_digits: 3)
    other.record_clamped(-5_i64)
    other.record_clamped(9_999_999_i64)
    other.min.should eq 0_i64
    other.max.should eq 1_000_000_i64

    merged = hist.dup.merge(other)
    merged.total_count.should eq 7_i64
    merged.min.should eq 0_i64
    merged.max.should eq 1_000_000_i64

    # Sparse serialization round-trip
    raw = merged.serialize
    HDRHistogram::Histogram.deserialize(raw).should eq merged

    # Dense serialization round-trip (small histogram filled densely)
    small = HDRHistogram::Histogram.new(1_i64, 100_i64, significant_digits: 1)
    100.times { |i| small.record!(i.to_i64) }
    HDRHistogram::Histogram.deserialize(small.serialize).should eq small

    expect_raises(HDRHistogram::CorruptionError) { HDRHistogram::Histogram.deserialize(Bytes[1, 2, 3]) }
    expect_raises(HDRHistogram::OutOfRangeError) { hist.record!(-1_i64) }
    expect_raises(HDRHistogram::OutOfRangeError) { hist.record!(2_000_000_i64) }
  end
end

describe HDRHistogram::ConcurrentHistogram do
  it "records accurately under concurrent multi-fiber contention" do
    ch = HDRHistogram::ConcurrentHistogram.new(1_i64, 1_000_000_i64, significant_digits: 3)
    workers = 8
    per_worker = 5_000
    done = Channel(Nil).new(workers)

    workers.times do |w|
      spawn do
        per_worker.times do |i|
          val = (w * per_worker + i + 1).to_i64
          ch.record(val)
        end
        done.send(nil)
      end
    end

    workers.times { done.receive }

    total = (workers * per_worker).to_i64
    ch.total_count.should eq total
    ch.min.should eq 1_i64
    ch.max.should eq total
    ch.count_at_or_below(total).should eq total

    snap = ch.snapshot
    snap.total_count.should eq total
    (snap.value_at_percentile(50.0) - 20_000).abs.should be <= 25
    (snap.value_at_percentile(99.0) - 39_600).abs.should be <= 50

    ch.reset
    ch.empty?.should be_true
    ch.min.should eq 0_i64
    ch.max.should eq 0_i64
  end
end
