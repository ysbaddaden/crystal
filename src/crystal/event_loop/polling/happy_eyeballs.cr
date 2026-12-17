# The generic SocketT and AddrinfosT are because we can't directly reference
# ::Socket and ::Socket::Addrinfos in instance variables because they are only
# defined after an optional require "socket".

class Crystal::EventLoop::Polling
  # :nodoc:
  class ConnectAttempt(SocketT)
    getter socket : SocketT

    def initialize(@socket : SocketT, fiber, cancelation_token)
      @event = Event.new(:io_write, fiber)
      @event.cancelation_token = cancelation_token
    end

    def fd
      @socket.fd
    end

    def ready?
      @event.ready?
    end

    def cancelation_token=(token)
      @event.cancelation_token = token
    end

    def register : Nil
      EventLoop.current.register(@socket, pointerof(@event)) do |waiting|
        @event.ready = true unless waiting
      end
    end

    def cancel : Nil
      EventLoop.current.unregister(@socket, pointerof(@event))
    end

    def close : Nil
      @socket.close rescue nil
    end
  end

  # :nodoc:
  struct HappyEyeballs(AddrinfosT, SocketT)
    @addrinfos : AddrinfosT
    @deadline : Time::Instant?
    @blocking : Bool
    @connected : SocketT?
    @os_error : Errno?
    @index = 0

    def self.connect(*args)
      new(*args).connect
    end

    def initialize(@addrinfos, timeout, @blocking)
      {% raise "ERROR: AddrinfosT must be ::Socket::Addrinfos" unless AddrinfosT == ::Socket::Addrinfos %}
      {% raise "ERROR: SocketT must inherit from ::Socket" unless SocketT < ::Socket %}
      @pending = Array(ConnectAttempt(SocketT)).new(@addrinfos.size)
      @deadline = Time.instant + timeout if timeout
    end

    def connect : SocketT | Errno
      fiber = Fiber.current

      while true
        cancelation_token = fiber.arm_cancelation

        if addrinfo = @addrinfos[@index]?
          if try_connect(addrinfo, cancelation_token)
            break
          end
          @index += 1
        end

        @pending.each do |attempt|
          attempt.cancelation_token = cancelation_token
        end

        # do not sleep if there are no pending attempts, or a pending attempt
        # has completed which may have happened after the previous wakeup
        # completion check, and before we updated the tokens
        if !@pending.empty? && @pending.none?(&.ready?)
          Fiber.timeout(delay, cancelation_token)
        else
          Fiber.suspend unless fiber.try_cancel?(cancelation_token)
        end

        handle_completed_attempts

        break if completed?
        return Errno::ETIMEDOUT if connect_timeout?
      end

      if socket = @connected
        set_blocking(socket) if @blocking
        socket
      else
        @os_error.not_nil!
      end
    ensure
      @pending.each(&.close)
    end

    private def try_connect(addrinfo, cancelation_token)
      socket = SocketT.new(family: addrinfo.family, type: addrinfo.type, protocol: addrinfo.protocol)

      if LibC.connect(socket.fd, addrinfo, addrinfo.size) == 0
        return @connected = socket
      end

      case errno = Errno.value
      when Errno::EINPROGRESS, Errno::EALREADY
        attempt = ConnectAttempt.new(socket, Fiber.current, cancelation_token)
        attempt.register
        @pending << attempt
      else
        @os_error ||= errno
        socket.close rescue nil
      end

      false
    end

    private def handle_completed_attempts
      @pending.reject! do |attempt|
        next false unless attempt.ready?

        if (errno = Crystal::System::Socket.system_error(attempt.fd)).none?
          if @connected
            attempt.close
          else
            @connected ||= attempt.socket
            attempt.cancel
          end
        else
          @os_error ||= errno
          attempt.close
        end

        true
      end
    end

    # Connected, or we failed to connect to all the addresses.
    private def completed?
      !@connected.nil? || (@pending.empty? && @index == @addrinfos.size)
    end

    private def connect_timeout?
      if deadline = @deadline
        (deadline - System::Time.instant).negative?
      else
        false
      end
    end

    # Delay until next attempt, clamped to the connect deadline.
    private def delay
      if (timeout = @deadline.try(&.duration_since(System::Time.instant))) && timeout < ::Socket::TCP_FAST_FALLBACK_DELAY
        timeout
      else
        ::Socket::TCP_FAST_FALLBACK_DELAY
      end
    end

    private def set_blocking(socket)
      ::Socket.set_blocking(socket.fd, true)
    rescue ex
      socket.close
      raise ex
    end
  end
end
