require 'rubygems'
require 'faraday'

# `faraday.request :json` below is FaradayMiddleware::EncodeJson on Faraday 0.x and 1.x -- without
# this require, building the connection raises ":json is not registered on Faraday::Request".
# Faraday 2 registers Faraday::Request::Json itself and the faraday_middleware gem is gone from the
# bundle, so requiring it there is a LoadError.  Geni runs both: faraday 0.8.7 in the Rails 2.3 app,
# faraday 2.x in the Rails 8 one, against this same file.
require 'faraday_middleware' if Faraday::VERSION.to_i < 2

class Hermes
  class NetworkException < StandardError
    attr_reader :cause
    def initialize(cause)
      super("#{cause.class.name}: #{cause.message}") if @cause = cause
    end
  end

  attr_reader :http

  def initialize(url='http://localhost:2960', opts=nil)
    opts ||= {}

    @http = Faraday.new(:url => url) do |faraday|
      # sets both open and read timeouts
      faraday.options[:timeout] = opts[:timeout] || 10 # seconds
      faraday.request :json
      faraday.adapter Hermes.adapter
    end

  rescue Exception => e
    raise NetworkException.new(e)
  end

  def escape_topic(topic)
    # Faraday does not like colons in your url.
    URI::DEFAULT_PARSER.escape(topic).gsub(':', '%3A')
  end

  def publish(topic, data = {}, &block)
    data = block.call if block
    topic = escape_topic(topic)
    begin
      http.put(topic, data)
    rescue Exception => e
      raise NetworkException.new(e)
    end
  end

  def self.adapter(adapter = nil)
    @adapter = adapter if adapter
    @adapter ||= :net_http
  end
end
