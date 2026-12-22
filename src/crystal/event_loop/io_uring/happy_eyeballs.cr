require "../happy_eyeballs"

class Crystal::EventLoop::IoUring
  # :nodoc:
  class ConnectAttempt(SocketT)
    getter socket : SocketT
    @ring : IoUring::Ring

    def initialize(@socket : SocketT, fiber, cancelation_token, addrinfo)
      @event = Event.new(:async)
      @ring = EventLoop.current.connect_nonblock(pointerof(@event), socket, addrinfo.to_unsafe, addrinfo.size)
    end

    def ready?
      @event.ready?
    end

    def res
      @event.res
    end

    def cancelation_token=(token)
      @event.cancelation_token = token
    end

    def close : Nil
      unless ready?
        # a connect operation is pending and submission depends on the lifetime
        # of the addrinfo (may be collected if we return), cancel the operation
        EventLoop.current.cancel(socket.fd, @ring)
      end

      # no pending operation, close without waiting
      EventLoop.current.close_nonblock(socket)
    end
  end

  # :nodoc:
  struct HappyEyeballs(AddrinfosT, SocketT) < EventLoop::HappyEyeballs(AddrinfosT, SocketT)
    def initialize(@addrinfos, timeout, @blocking)
      super
      @pending = Array(ConnectAttempt(SocketT)).new(@addrinfos.size)
    end

    private def try_connect(addrinfo, cancelation_token)
      socket = SocketT.new(family: addrinfo.family, type: addrinfo.type, protocol: addrinfo.protocol)
      @pending << ConnectAttempt.new(socket, Fiber.current, cancelation_token, addrinfo)
      nil
    end

    private def handle_completed(attempt) : Nil
      if @connected
        attempt.close
      elsif attempt.res == 0
        @connected = attempt.socket
      else
        attempt.close
        @os_error ||= ::Socket::ConnectError.from_os_error("connect", Errno.new(-attempt.res))
      end
    end
  end
end
