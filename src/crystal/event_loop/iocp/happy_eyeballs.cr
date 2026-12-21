require "../happy_eyeballs"

class Crystal::EventLoop::IOCP
  # :nodoc:
  class ConnectAttempt(AddrinfosT, SocketT) < System::IOCP::WSASocketOperation
    getter socket : SocketT
    setter cancelation_token
    @ready : Atomic(Bool) = false

    def initialize(@socket : SocketT, @fiber : Fiber, cancelation_token)
      super(EventLoop.current.iocp_handle, socket.fd, cancelation_token)
    end

    def complete : ::Fiber?
      @ready.set(true)
      @fiber if @fiber.try_cancel?(@cancelation_token)
    end

    def ready?
      @ready.get(:relaxed)
    end

    def close : Nil
      @socket.close rescue nil
    end
  end

  # :nodoc:
  struct HappyEyeballs(AddrinfosT, SocketT) < EventLoop::HappyEyeballs(AddrinfosT, SocketT)
    def initialize(addrinfos : AddrinfosT, timeout : Time::Span?, blocking : Bool)
      super
      @pending = Array(ConnectAttempt(AddrinfosT, SocketT)).new(@addrinfos.size)
    end

    private def try_connect(addrinfo, cancelation_token) : SocketT?
      socket = SocketT.new(family: addrinfo.family, type: addrinfo.type, protocol: addrinfo.protocol)
      attempt = ConnectAttempt(AddrinfosT, SocketT).new(socket, Fiber.current, cancelation_token)

      if error = socket.system_connect_stream(addrinfo, timeout, operation: attempt)
        @os_error ||= error
        attempt.close
      else
        @connected = socket
      end
    end

    private def handle_completed(attempt) : Nil
      if @connected
        attempt.close
        return
      end

      attempt.result do |error|
        @os_error ||= error
        attempt.close
        return
      end

      if error = socket.system_update_connect_context
        @os_error ||= error
        attempt.close
        return
      end

      @connected = attempt.socket
    end
  end
end
