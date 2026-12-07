class Dashboard

  # Raised when the ActionCable internals the dashboard reaches into have changed shape.
  UnsupportedPubSub = Class.new(StandardError)

  def total_subscribers
    subscriber_map.keys.count { |topic| topic.starts_with?('action_cable/') }.to_i
  end

  def total_subscriptions
    subscriber_map.keys.count { |topic| !topic.starts_with?('action_cable/') }.to_i
  end

  def to_json
    {
      :total_subscribers   => total_subscribers,
      :total_subscriptions => total_subscriptions,
    }
  end

  # Brittle - dependendent on ActionCable internals
  #
  # Takes a private snapshot of ActionCable's subscriber hash.  The snapshot MUST be
  # taken while holding ActionCable's own mutex: the hash is mutated concurrently by
  # the event loop thread (subscribes) and by the worker pool and request threads
  # (unsubscribes), and copying a hash another thread is inserting into can raise or
  # return a torn copy.  Do not "simplify" the locking away.
  #
  # Nothing inside the critical section can block or yield, which is what keeps this
  # safe for fibers as well as threads.
  #
  # Every call takes that lock, which ActionCable also needs for every subscribe, so
  # /dashboard is for occasional polling - hammering it will slow the event loop down.
  def subscriber_map
    return @subscriber_map if defined?(@subscriber_map)

    subscriber_map = ActionCable.server.pubsub.send(:subscriber_map)
    mutex          = subscriber_map.instance_variable_get(:@sync)

    # Fail loudly rather than silently reading the hash unlocked if ActionCable
    # ever renames the ivars we reach for here.
    unless mutex.respond_to?(:synchronize)
      raise UnsupportedPubSub, "#{subscriber_map.class} does not guard its subscribers with a mutex"
    end

    mutex.synchronize do
      return @subscriber_map = subscriber_map.instance_variable_get(:@subscribers).dup
    end
  end

end # class Dashboard
