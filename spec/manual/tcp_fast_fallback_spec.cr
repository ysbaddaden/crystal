require "spec"
require "socket"

STDERR.puts "WARNING: Stalling connections is OS dependent and flaky. " \
            "Specs are supposed to pass on Linux (not guaranteed) and likely to fail on other targets.".colorize(:yellow)

private def fast_fallback_addresses(host)
  unless Crystal::EventLoop.current.responds_to?(:tcp_connect_fast_fallback)
    pending! "The event loop does not support TCP fast fallback"
  end

  addresses = Socket::Addrinfo.tcp(host, 0).map(&.ip_address).uniq!
  unless addresses.size == 2 && addresses.first.family != addresses.last.family
    pending! "#{host} must resolve to one IPv4 and one IPv6 address"
  end
  {addresses.first.address, addresses.last.address}
end

# Linux normally queues one completed connection with listen backlog 0.
# Hold that connection open without accepting it to stall subsequent handshakes.
# The numeric-address probe verifies that this setup works on the current host.
private def with_stalled_listener(address, port, &)
  TCPServer.open(address, port, backlog: 0) do |server|
    bound_port = server.local_address.port

    # open stalling connection
    filler = TCPSocket.new(address, bound_port, connect_timeout: 4.seconds)

    # test that another connection times out
    expect_raises(IO::TimeoutError) do
      timeout = Socket::TCP_FAST_FALLBACK_DELAY * 1.5
      TCPSocket.new(address, bound_port, connect_timeout: timeout).close
    end

    yield bound_port
  ensure
    filler.try &.close
  end
end

describe "TCPSocket fast fallback with a pending first connection" do
  it "connects to the other family after the fallback delay" do
    host = "localhost"
    addresses = fast_fallback_addresses(host)
    timeout = 4.seconds

    with_stalled_listener(addresses[0], 0) do |port|
      TCPServer.open(addresses[1], port) do |available|
        start = Time.instant
        client = TCPSocket.new(host, port, connect_timeout: timeout, fast_fallback: true)
        elapsed = Time.instant - start

        elapsed.should be >= Socket::TCP_FAST_FALLBACK_DELAY
        elapsed.should be < timeout
        client.remote_address.should eq(available.local_address)

        available.read_timeout = 1.second
        accepted = available.accept
        accepted.read_timeout = 1.second

        client.write_byte(42)
        client.flush
        accepted.read_byte.should eq(42)
      ensure
        accepted.try &.close
        client.try &.close
      end
    end
  end

  it "times out when both families remain pending after the fallback delay" do
    host = "localhost"
    addresses = fast_fallback_addresses(host)
    timeout = Socket::TCP_FAST_FALLBACK_DELAY * 3

    with_stalled_listener(addresses[0], 0) do |port|
      with_stalled_listener(addresses[1], port) do
        elapsed = Time.measure do
          expect_raises(IO::TimeoutError) do
            TCPSocket.new(host, port, connect_timeout: timeout, fast_fallback: true).close
          end
        end

        # Allow some scheduling latency while detecting a fresh timeout on fallback.
        elapsed.should be >= timeout
        elapsed.should be < timeout + Socket::TCP_FAST_FALLBACK_DELAY / 2
      end
    end
  end
end
