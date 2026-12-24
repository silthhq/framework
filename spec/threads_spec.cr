require "./spec_helper"

# Runs *count* fibers in parallel on four threads, whatever the parallelism of
# the default context, and re-raises the first failure.
private def in_parallel(count : Int32 = 64, &block : Int32 -> _) : Nil
  context = Fiber::ExecutionContext::Parallel.new("threads-spec", 4)
  results = ::Channel(Exception?).new(count)
  count.times do |i|
    context.spawn do
      block.call(i)
      results.send(nil)
    rescue ex
      results.send(ex)
    end
  end
  failures = Array.new(count) { results.receive }.compact
  failures.first?.try { |ex| raise ex }
end

class ThreadsSpecEvent < Silth::Event
end

describe "several threads (server.threads)" do
  it "reads the setting" do
    Silth::App.thread_count("1").should eq(1)
    Silth::App.thread_count("6").should eq(6)
    Silth::App.thread_count("nope").should eq(1)
    Silth::App.thread_count("auto").should eq(System.cpu_count)
    Silth::App.thread_count("auto", workers: 10_000).should eq(1)
  end

  it "builds a lazy value once" do
    built = Atomic(Int32).new(0)
    lazy = Silth::Shared::Lazy(String).new { built.add(1); sleep 1.millisecond; "value" }
    lazy.get?.should be_nil
    in_parallel { lazy.get.should eq("value") }
    built.get.should eq(1)
    lazy.reset
    lazy.get
    built.get.should eq(2)
  end

  it "keeps every write of a registry and builds each entry once" do
    registry = Silth::Shared::Registry(Int32).new
    built = Atomic(Int32).new(0)
    in_parallel do |i|
      50.times { |j| registry["#{i}-#{j}"] = j }
      registry.fetch("shared") { built.add(1); 7 }.should eq(7)
    end
    registry.to_h.size.should eq(64 * 50 + 1)
    built.get.should eq(1)
  end

  it "counts exactly in the memory cache and in the metrics" do
    cache = Silth::MemoryCache.new
    counter = Silth::Telemetry::Counter.new("spec")
    histogram = Silth::Telemetry::Histogram.new("spec")
    in_parallel do
      200.times do
        cache.increment("hits")
        counter.add(1)
        histogram.record(0.2)
        counter.values
        histogram.series
      end
    end
    cache.read("hits").should eq("12800")
    counter.values.values.should eq([12800.0])
    histogram.series.values.first[1].should eq(12800)
  end

  it "never lends a connection to two fibers" do
    in_use = Atomic(Int32).new(0)
    pool = Silth::DB::Pool.new(3, 10.seconds) { Silth::DB.open_connection(Silth::DB.parse_url("sqlite3::memory:")) }
    in_parallel do
      50.times do
        conn = pool.checkout
        (in_use.add(1) < 3).should be_true
        conn.query("SELECT 1", [] of Silth::DB::Value).scalar.should eq(1)
        in_use.sub(1)
        pool.release(conn)
      end
    end
    pool.total.should be <= 3
    pool.idle_count.should eq(pool.total)
    pool.close
  end

  it "runs the after_commit callbacks of its own transaction only" do
    path = File.tempname("silth-threads", ".sqlite3")
    db = Silth::DB::Database.new("threads", "sqlite3://#{path}", 4, 20.seconds)
    db.exec_script("CREATE TABLE entries (n INTEGER)")
    called = Atomic(Int32).new(0)
    in_parallel(24) do |i|
      mine = [] of Int32
      begin
        db.transaction do
          db.exec("INSERT INTO entries (n) VALUES (?)", [i] of Silth::DB::Value)
          db.after_commit { mine << i; called.add(1) }
          db.transaction { db.after_commit { called.add(1) } } # a savepoint
          raise "rolled back" if i.odd?
        end
      rescue ex
        raise ex unless ex.message == "rolled back"
      end
      mine.should eq(i.odd? ? [] of Int32 : [i])
    end
    called.get.should eq(24)
    db.scalar("SELECT count(*) FROM entries").should eq(12)
  ensure
    db.try &.close
    Dir.glob("#{path}*").each { |file| File.delete?(file) } if path
  end

  it "delivers events and pub/sub messages while listeners come and go" do
    received = Atomic(Int32).new(0)
    Silth::Events.listen(ThreadsSpecEvent) { received.add(1) }
    in_parallel do |i|
      topic = "threads:#{i}"
      20.times do
        got = 0
        id = Silth::PubSub.subscribe(topic) { got += 1 }
        Silth::PubSub.publish(topic, "ping", "{}")
        Silth::PubSub.unsubscribe(topic, id)
        got.should eq(1)
        Silth::Events.dispatch(ThreadsSpecEvent.new)
      end
    end
    received.get.should eq(64 * 20)
  ensure
    Silth::Events.forget(ThreadsSpecEvent)
  end

  it "collects every error of Concurrency.map" do
    error = expect_raises(Silth::Concurrency::Failed) do
      Silth::Concurrency.map((1..200).to_a, workers: 16) { |i| i > 0 ? raise("task #{i}") : i }
    end
    error.errors.size.should eq(200)
  end
end
