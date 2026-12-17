# TODO: fd should ideally be Crystal::System::Socket::Handle instead of Int32
# FIXME: ::Socket::Addrinfos is undefined until `require "socket"`

class Crystal::EventLoop::Polling
  # :nodoc:
  class TcpConnectAttempt
    getter fd : Int32
    getter? ready : Bool = false

    def initialize(@fd, @fiber, deadline, cancelation_token)
      @event = uninitialized Event
      @event.initialize(:timeout, fiber)
      @event.wake_at = deadline if deadline
      @event.cancelation_token = cancelation_token
    end

    def cancelation_token=(token)
      @event.cancelation_token = token
    end

    def try_cancel? : Fiber?
      @ready = true

      if @event.fiber.try_cancel?(@event.cancelation_token)
        @event.fiber
      end
    end

    def add_waiter : Nil
      event_loop = EventLoop.current
      event_loop.system_add(attempt, oneshot: true)
      event_loop.add_timer(pointerof(@event)) if @event.wake_at?
    end

    def close : Nil
      event_loop = EventLoop.current
      event_loop.system_del(self) { }
      event_loop.delete_timer(pointerof(@event)) if @event.wake_at?
    ensure
      LibC.close(@fd)
    end
  end

  # :nodoc:
  struct HappyEyeballs
    @addrinfos : ::Socket::Addrinfos
    @deadline : Time::Instant?
    @blocking : Bool
    @connected : Int32?
    @os_error : Errno | Nil
    @index = 0

    def initialize(@addrinfos, connect_timeout, @blocking)
      @pending = Array(TcpConnectAttempt).new(@addrinfos.size)
      @deadline = Time.instant + connect_timeout if connect_timeout
    end

    def connect : Int32 | Errno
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

        # do not sleep if a pending attempt has completed, it may have happened
        # after the previous wakeup completion check, and before we updated the
        # tokens, and we'd miss a notification
        if @pending.none?(&.ready?)
          event = Event.new(:timeout, fiber, timeout: delay)
          event.cancelation_token = cancelation_token
          timeout_impl(pointerof(event))
        else
          # but it may have happened after we set the new cancelation token,
          # so we must resolve the new cancelation token
          Fiber.suspend unless fiber.try_cancel?(cancelation_token)
        end

        handle_completed_attempts

        break if completed?
        return Errno::ETIMEDOUT if connect_timeout?
      end

      @connected || @os_error.not_nil!
    ensure
      @pending.each(&.close)
    end

    private def try_connect(addrinfo, cancelation_token)
      fd = System::Socket.socket(addrinfo.family, addrinfo.type, addrinfo.protocol, @blocking)

      if LibC.connect(fd, addrinfo, addrinfo.size) == 0
        @connected = fd
        return true
      end

      case errno = Errno.value
      when Errno::EINPROGRESS, Errno::EALREADY
        attempt = TcpConnectAttempt.new(fd, Fiber.current, @deadline, cancelation_token)
        attempt.add_waiter
        @pending << attempt
      else
        @os_error ||= errno
      end

      false
    end

    private def handle_completed_attempts
      @pending.reject! do |attempt|
        if attempt.ready?
          if (errno = Crystal::System::Socket.system_error(attempt.fd)).none?
            @connected ||= attempt.fd
          else
            @os_error ||= errno
            attempt.close
          end
          true
        else
          false
        end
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
      if (timeout = @deadline.try(&.duration_since(System::Time.instant))) < ::Socket::TCP_FAST_FALLBACK_DELAY
        timeout
      else
        ::Socket::TCP_FAST_FALLBACK_DELAY
      end
    end
  end
end
