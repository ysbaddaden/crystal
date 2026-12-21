class Crystal::EventLoop::IOCP
  # :nodoc:
  class ConnectAttempt(AddrinfosT, SocketT) < System::IOCP::WSASocketOperation
    getter socket : SocketT
    property? ready : Bool = false

    def initialize(@socket : SocketT, @fiber : Fiber, cancelation_token)
      super(EventLoop.current.iocp_handle, socket.fd, cancelation_token)
    end

    def cancelation_token=(@cancelation_token)
    end

    def complete : ::Fiber?
      @ready = true

      if @fiber.try_cancel?(@cancelation_token)
        @fiber
      end
    end

    def close : Nil
      @socket.close rescue nil
    end
  end

  # :nodoc:
  struct HappyEyeballs(AddrinfosT, SocketT) < EventLoop::HappyEyeballs(AddrinfosT, SocketT)
    @os_error : WinError?

    def initialize(addrinfos : AddrinfosT, timeout : Time::Span?, blocking : Bool?)
      super(addrinfos, timeout, blocking)
      @pending = Array(ConnectAttempt(AddrinfosT, SocketT)).new(@addrinfos.size)
    end

    private def try_connect(addrinfo) : Socket?
      socket = SocketT.new(family: addrinfo.family, type: addrinfo.type, protocol: addrinfo.protocol)
      operation = ConnectAttempt.new(socket, fiber)

      case error = EventLoop.current.connect_submit(socket, addrinfo, operation)
      when WinError::ERROR_SUCCESS
        EventLoop.current.update_connect_context(socket)
        return @connected = socket
      when WinError::WSA_IO_PENDING
        @pending << operation
      else
        @os_error ||= error
      end

      nil
    ensure
      if socket && socket != @connected
        socket.close rescue nil
      end
    end

    private def handle_completed(attempt) : Nil
      @pending.reject! do |attempt|
        next false unless attempt.ready?

        if @connected
          attempt.close
        else
          attempt.result do |error|
            @os_error ||= error
            attempt.close
            return
          end

          if LibC.setsockopt(socket.fd, LibC::SOL_SOCKET, LibC::SO_UPDATE_CONNECT_CONTEXT, nil, 0) == LibC::SOCKET_ERROR
            @os_error ||= error
            attempt.close
          else
            @connected = attempt.socket
          end
        end

        true
      end
    end
  end
end
