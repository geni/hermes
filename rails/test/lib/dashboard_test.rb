require 'test_helper'
require 'delegate'

# The dashboard is the only part of hermes that reads state shared across threads:
# ActionCable's subscriber hash is written by the event loop (subscribes) and by the
# worker pool and request threads (unsubscribes) while the dashboard reads it from a
# Puma request thread.  These tests pin that down.
class DashboardTest < ActiveSupport::TestCase

  # Raised when the subscriber hash is touched without ActionCable's mutex held
  class UnlockedRead < StandardError; end

  # Stands in for ActionCable's subscriber hash and refuses to be read or written
  # unless the mutex that guards it is held.
  class MutexGuardedHash < SimpleDelegator
    def initialize(hash, mutex)
      @mutex = mutex
      super(hash)
    end

    # Object#dup would not reach method_missing
    def dup
      guarded(:dup) { __getobj__.dup }
    end

    def method_missing(name, *args, &block)
      guarded(name) { super }
    end

  private

    def guarded(name)
      raise UnlockedRead, "#{name} called on the subscriber hash without holding the mutex" unless @mutex.locked?

      yield
    end
  end

  # Seconds to wait for ActionCable's event loop to acknowledge a subscribe
  SUBSCRIBE_TIMEOUT = 15

  # Topics that stay subscribed for the whole of the concurrency tests.  There are
  # enough of them that a snapshot takes long enough to overlap the churn below.
  STABLE_SUBSCRIBERS   = %w(action_cable/conn-1 action_cable/conn-2)
  STABLE_SUBSCRIPTIONS = (1..300).map { |ii| "topic-#{ii}" }

  READER_THREADS   = 3
  WRITER_THREADS   = 3
  CHURN_PER_WRITER = 20_000

  # Floor and ceiling on how much each reader thread reads
  MIN_READS   = 500
  READS_LIMIT = 1_000_000

  test 'counts action_cable subscribers separately from topic subscriptions' do
    with_subscriber_map(subscriber_map('action_cable/conn-1', 'action_cable/conn-2', 'topic-a')) do
      dashboard = Dashboard.new

      assert_equal 2, dashboard.total_subscribers
      assert_equal 1, dashboard.total_subscriptions
      assert_equal({:total_subscribers => 2, :total_subscriptions => 1}, dashboard.to_json)
    end
  end

  # The dashboard reaches into ActionCable's private state.  If these ivars are ever
  # renamed the dashboard has to be revisited, so pin the assumption here.
  test 'the ActionCable internals the dashboard depends on are still present' do
    subscriber_map = ActionCable.server.pubsub.send(:subscriber_map)

    assert_respond_to subscriber_map.instance_variable_get(:@sync), :synchronize
    assert_kind_of Hash, subscriber_map.instance_variable_get(:@subscribers)
  end

  test 'reports subscriptions held by the live ActionCable adapter' do
    topic  = 'dashboard-test/live'
    before = Dashboard.new.total_subscriptions

    callback = subscribe_and_wait(topic)
    begin
      assert_equal before + 1, Dashboard.new.total_subscriptions
    ensure
      ActionCable.server.pubsub.unsubscribe(topic, callback)
    end

    assert_equal before, Dashboard.new.total_subscriptions
  end

  test 'raises rather than reading subscribers unlocked when the pubsub internals change' do
    without_mutex = Class.new do
      def initialize
        @subscribers = {}
      end
    end.new

    with_subscriber_map(without_mutex) do
      assert_raises(Dashboard::UnsupportedPubSub) { Dashboard.new.subscriber_map }
    end
  end

  # This is what makes the concurrent reads below safe, and it is the one thing about
  # the dashboard that cannot be relaxed: reading a hash another thread is inserting
  # into can raise or hand back a torn copy.
  test 'the subscriber hash is never touched without holding the ActionCable mutex' do
    map = subscriber_map('action_cable/conn-1', 'topic-a')
    guard_subscriber_hash(map)

    dashboard = with_subscriber_map(map) { Dashboard.new.tap(&:to_json) }

    assert_equal({:total_subscribers => 1, :total_subscriptions => 1}, dashboard.to_json)
  end

  test 'dashboard reads are safe while subscriptions churn on other threads' do
    map      = subscriber_map(*STABLE_SUBSCRIBERS, *STABLE_SUBSCRIPTIONS)
    errors   = Queue.new
    churning = true

    snapshots = with_subscriber_map(map) do
      # The writers do a bounded amount of churn - that bounds how long the test runs -
      # and the readers read for as long as the churn lasts, so that every snapshot is
      # taken against a hash being mutated underneath it.
      writers = WRITER_THREADS.times.map { |writer| churn_thread(map, writer, errors) }
      readers = READER_THREADS.times.map { reader_thread(errors) { churning } }

      writers.each(&:join)
      churning = false
      readers.flat_map(&:value)
    end

    assert_no_errors errors
    assert_operator snapshots.size, :>=, READER_THREADS * MIN_READS

    # A torn or unlocked read would drop or duplicate keys, so the stable topics are
    # the invariant: the churned topics are never action_cable/ ones, and they only
    # ever add to the subscription count.
    subscriber_counts = snapshots.map { |snapshot| snapshot[:total_subscribers] }.uniq
    assert_equal [STABLE_SUBSCRIBERS.size], subscriber_counts

    low = snapshots.map { |snapshot| snapshot[:total_subscriptions] }.min
    assert_operator low, :>=, STABLE_SUBSCRIPTIONS.size

    assert_equal STABLE_SUBSCRIPTIONS.size, with_subscriber_map(map) { Dashboard.new.total_subscriptions },
                 'the churned subscriptions should all have been removed again'
  end

  # Nothing in the critical section blocks or yields, so a fiber can never be suspended
  # while holding ActionCable's mutex.  Interleave two fibers to keep it that way.
  test 'dashboard reads are safe from interleaved fibers' do
    with_subscriber_map(subscriber_map(*STABLE_SUBSCRIBERS, *STABLE_SUBSCRIPTIONS)) do
      expected = Dashboard.new.to_json

      fibers = 2.times.map do
        Fiber.new do
          dashboard = Dashboard.new
          Fiber.yield dashboard.total_subscribers
          Fiber.yield dashboard.total_subscriptions
          dashboard.to_json
        end
      end

      # Each fiber takes its snapshot before any of them finishes.
      assert_equal [expected[:total_subscribers]]   * fibers.size, fibers.map(&:resume)
      assert_equal [expected[:total_subscriptions]] * fibers.size, fibers.map(&:resume)
      assert_equal [expected]                       * fibers.size, fibers.map(&:resume)
    end
  end

private

  # A real, synchronous ActionCable subscriber map - the same object the dashboard reads
  # in production, without the async adapter's event loop in the way.
  def subscriber_map(*topics)
    map = ActionCable::SubscriptionAdapter::SubscriberMap.new
    topics.each { |topic| map.add_subscriber(topic, lambda { |message| }, nil) }
    map
  end

  # Swaps the map's subscriber hash for one that raises unless the map's mutex is held.
  def guard_subscriber_hash(map)
    mutex       = map.instance_variable_get(:@sync)
    subscribers = map.instance_variable_get(:@subscribers)

    map.instance_variable_set(:@subscribers, MutexGuardedHash.new(subscribers, mutex))
  end

  def with_subscriber_map(subscriber_map)
    adapter = ActionCable.server.pubsub
    adapter.singleton_class.send(:define_method, :subscriber_map) { subscriber_map }
    yield
  ensure
    adapter.singleton_class.send(:remove_method, :subscriber_map)
  end

  # ActionCable's async adapter posts subscribes to its event loop, so wait for the
  # success callback before asserting anything about the subscriber map.
  def subscribe_and_wait(topic)
    acknowledged = Queue.new
    callback     = lambda { |message| }
    ActionCable.server.pubsub.subscribe(topic, callback, lambda { acknowledged << true })

    raise "timed out subscribing to #{topic}" unless acknowledged.pop(:timeout => SUBSCRIBE_TIMEOUT)

    callback
  end

  def churn_thread(map, writer, errors)
    Thread.new do
      CHURN_PER_WRITER.times do |iteration|
        topic    = "churn-#{writer}-#{iteration}"
        callback = lambda { |message| }
        map.add_subscriber(topic, callback, nil)
        map.remove_subscriber(topic, callback)
      end
    rescue StandardError => error
      errors << error
    end
  end

  # Reads for as long as the churn lasts, but never fewer than MIN_READS times, so the
  # test neither runs away nor passes without having read anything.
  def reader_thread(errors, &churning)
    Thread.new do
      snapshots = []
      while (churning.call || snapshots.size < MIN_READS) && snapshots.size < READS_LIMIT
        snapshots << Dashboard.new.to_json
      end
      snapshots
    rescue StandardError => error
      errors << error
      []
    end
  end

  def assert_no_errors(queue)
    errors = []
    errors << queue.pop until queue.empty?

    assert_empty errors, "concurrent dashboard access raised: #{errors.map(&:message).uniq.join('; ')}"
  end

end # class DashboardTest
