require "test_helper"

class ApplicationCable::ConnectionTest < ActionCable::Connection::TestCase

  def setup
    connect '/websocket', :headers => {"REMOTE_ADDR" => '127.0.0.42'}

    # TestCase.connect includes the TestCase::TestConnection module
    # which overrides the init method, but doesn't set the coder.
    connection.instance_variable_set(:@coder, ActiveSupport::JSON)
  end

  test 'connect' do
    assert_equal '127.0.0.42', connection.ip
  end

  test 'connect parses X-FORWARDED-FOR header' do
    connect '/websocket', :headers => {"HTTP_X_FORWARDED_FOR" => '1.1.1.1,2.2.2.2'}
    assert_equal '1.1.1.1', connection.ip
  end

  test 'encode returns blank for typed message' do
    assert_nil connection.encode({:type => 'welcome'})
  end

  test 'encode returns hermes compatible message' do
    cable_message = {
      :identifier => {
        :channel => HermesChannel.name,
        :topic   => 'topic',
      }.to_json,
      :message    => 'message',
    }

    expected = {
      :subscription => 'topic',
      :topic        => 'topic',
      :data         => 'message',
    }.to_json
    assert_equal expected, connection.encode(cable_message)
  end

  test 'encode returns cable compatible message' do
    cable_message = {
      :identifier => {
        :channel => 'DummyChannel',
        :topic   => 'topic',
      }.to_json,
      :message    => 'message',
    }

    expected = cable_message.to_json
    assert_equal expected, connection.encode(cable_message)
  end

  test 'decode handles hermes compatible message' do
    topic = "hermes:test"
    expected = {
      "command"    => "subscribe",
      "identifier" => {
        "channel"  => "HermesChannel",
        "topic"    => topic,
      }.to_json
    }
    assert_equal expected, connection.decode(topic)
  end

  test 'decode handles cable compatible message' do
    topic = "hermes:test"
    expected = {
      "command"    => "subscribe",
      "identifier" => {
        "channel"  => "HermesChannel",
        "topic"    => topic,
      }.to_json
    }
    assert_equal expected, connection.decode(expected.to_json)
  end

  # encode runs on ActionCable's event loop thread and decode on its worker pool, both
  # against the same connection, so neither may keep any mutable state of its own.
  test 'encode and decode are safe to call from many threads' do
    cable_message = {
      :identifier => {
        :channel => HermesChannel.name,
        :topic   => 'topic',
      }.to_json,
      :message    => 'message',
    }

    expected_encoded = {
      :subscription => 'topic',
      :topic        => 'topic',
      :data         => 'message',
    }.to_json
    expected_decoded = connection.decode('hermes:test')

    errors  = Queue.new
    threads = 4.times.map do
      Thread.new do
        200.times do
          raise 'encode returned the wrong message' unless connection.encode(cable_message) == expected_encoded
          raise 'decode returned the wrong message' unless connection.decode('hermes:test') == expected_decoded
        end
      rescue StandardError => error
        errors << error
      end
    end
    threads.each(&:join)

    failures = []
    failures << errors.pop until errors.empty?
    assert_empty failures, "concurrent encode/decode failed: #{failures.map(&:message).uniq.join('; ')}"
  end

end # class ApplicationCable::ConnectionTest
