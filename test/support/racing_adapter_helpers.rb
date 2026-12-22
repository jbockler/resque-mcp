# frozen_string_literal: true

# Simulates another client acting in a race window: runs the block right
# before the nth call (or each call in a range) of a Redis command made
# through the returned adapter.
module RacingAdapterHelpers
  def racing_adapter(before:, nth: 1, &interleaved)
    redis = Resque.redis
    calls = 0
    proxy = Object.new
    proxy.define_singleton_method(:method_missing) do |name, *args, &block|
      interleaved.call if name == before && nth === (calls += 1)
      redis.public_send(name, *args, &block)
    end
    proxy.define_singleton_method(:respond_to_missing?) { |*| true }
    shim = Module.new
    shim.define_singleton_method(:redis) { proxy }
    %i[decode encode].each do |name|
      shim.define_singleton_method(name) { |*args| Resque.public_send(name, *args) }
    end
    shim.const_set(:Failure, Resque::Failure)
    shim.const_set(:Job, Resque::Job)
    Resque::Mcp::Adapter.new(resque: shim)
  end
end
