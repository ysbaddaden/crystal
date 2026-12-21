require "../happy_eyeballs"

class Crystal::EventLoop::Polling
  # :nodoc:
  class ConnectAttempt(SocketT)
    getter socket : SocketT

    def initialize(@socket : SocketT, fiber, cancelation_token)
      @event = Event.new(:io_write, fiber)
      @event.cancelation_token = cancelation_token

      EventLoop.current.register(@socket, pointerof(@event)) do |waiting|
        @event.ready = true unless waiting
      end
    end

    def ready?
      @event.ready?
    end

    def cancelation_token=(token)
      @event.cancelation_token = token
    end

    def cancel : Nil
      EventLoop.current.unregister(@socket, pointerof(@event))
    end

    def close : Nil
      @socket.close rescue nil
    end
  end

  # :nodoc:
  struct HappyEyeballs(AddrinfosT, SocketT) < EventLoop::HappyEyeballs(AddrinfosT, SocketT)
    @os_error : Errno?

    def initialize(@addrinfos, timeout, @blocking)
      super(addrinfos, timeout, blocking)
      @pending = Array(ConnectAttempt(SocketT)).new(@addrinfos.size)
    end

    private def try_connect(addrinfo, cancelation_token)
      socket = SocketT.new(family: addrinfo.family, type: addrinfo.type, protocol: addrinfo.protocol)

      if LibC.connect(socket.fd, addrinfo, addrinfo.size) == 0
        return @connected = socket
      end

      case errno = Errno.value
      when Errno::EINPROGRESS, Errno::EALREADY
        @pending << ConnectAttempt.new(socket, Fiber.current, cancelation_token)
      else
        @os_error ||= errno
        socket.close rescue nil
      end

      false
    end

    private def handle_completed(attempt) : Nil
      if (errno = Crystal::System::Socket.system_error(attempt.socket.fd)).none?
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
    end
  end
end
