# The generic SocketT and AddrinfosT are because we can't directly reference
# ::Socket and ::Socket::Addrinfos in instance variables because they are only
# defined after an optional require "socket".

class Crystal::EventLoop
  # :nodoc:
  abstract struct HappyEyeballs(AddrinfosT, SocketT)
    @addrinfos : AddrinfosT
    @deadline : Time::Instant?
    @connected : SocketT?
    @os_error : ::Socket::Error?
    @index = 0
    @blocking : Bool

    def self.connect(*args)
      new(*args).connect
    end

    def initialize(@addrinfos, timeout, @blocking)
      {% raise "ERROR: AddrinfosT must be ::Socket::Addrinfos" unless AddrinfosT == ::Socket::Addrinfos %}
      {% raise "ERROR: SocketT must inherit from ::Socket" unless SocketT < ::Socket %}
      @deadline = Time.instant + timeout if timeout
    end

    private abstract def try_connect(addrinfo, cancelation_token)
    private abstract def handle_completed(attempt) : Nil

    def connect : SocketT | Errno | WinError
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
        return IO::TimeoutError.new("Connect timed out") if connect_timeout?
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

    private def handle_completed_attempts : Nil
      @pending.reject! do |attempt|
        if attempt.ready?
          handle_completed(attempt)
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
