import Common
import Darwin
import Foundation

/// Blocking AF_UNIX client of the AeroSpace.app server socket.
///
/// The CLI process is spawned for every key binding callback and for every status bar query, so its startup time matters.
/// NWConnection (Network.framework) and the Swift Concurrency hops that it requires cost more CPU time than all other
/// parts of the client together. That's why the client talks to the socket directly.
/// The wire protocol is the same, the server keeps using Network.framework.
struct ServerSocket {
    private let fd: Int32

    enum InitConnectionError {
        case socketError(SocketError)
        case customError(String)
    }

    enum ConnectResult {
        case success(ServerSocket)
        case failure(InitConnectionError)
    }

    enum ReadResult<T> {
        case success(T)
        case failure(SocketError)
    }

    static func connect(path: String) -> ConnectResult {
        var fd = socket(AF_UNIX, SOCK_STREAM, 0)
        if fd < 0 { return .failure(.socketError(SocketError(code: errno))) }
        // If the CLI is started with closed stdin/stdout/stderr then the socket takes their file descriptor,
        // and the regular reading of stdin and printing of the output would go to the socket
        if fd <= STDERR_FILENO {
            let lowFd = fd
            fd = fcntl(lowFd, F_DUPFD, STDERR_FILENO + 1)
            let dupErrno = errno
            close(lowFd)
            if fd < 0 { return .failure(.socketError(SocketError(code: dupErrno))) }
        }
        // Report EPIPE as an error instead of killing the process by SIGPIPE (NWConnection did the same)
        var on: Int32 = 1
        _ = unsafe setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout<Int32>.size))

        var addr = sockaddr_un()
        let pathLen = path.utf8.count
        if pathLen > MemoryLayout.size(ofValue: addr.sun_path) {
            return .failure(.socketError(SocketError(code: ENAMETOOLONG)))
        }
        addr.sun_family = sa_family_t(AF_UNIX)
        withUnsafeMutableBytes(of: &addr.sun_path) { unsafe $0.copyBytes(from: path.utf8) }
        let addrLen = socklen_t(MemoryLayout<sockaddr_un>.offset(of: \.sun_path).orDie() + pathLen)
        addr.sun_len = UInt8(addrLen)
        // No EINTR handling: connect(2) to AF_UNIX socket never sleeps on macOS (full backlog is immediate ECONNREFUSED)
        let rc = withUnsafePointer(to: &addr) { addr in
            unsafe addr.withMemoryRebound(to: sockaddr.self, capacity: 1) { addr in
                unsafe Darwin.connect(fd, addr, addrLen)
            }
        }
        if rc < 0 { return .failure(.socketError(SocketError(code: errno))) }
        let socket = ServerSocket(fd: fd)

        if let e = withUnsafeBytes(of: SOCKET_PROTOCOL_VERSION, { unsafe socket.write($0) }) {
            return .failure(.socketError(e))
        }
        switch socket.readUInt32() {
            case .success(let serverVersion) where serverVersion != SOCKET_PROTOCOL_VERSION:
                let msg = """
                    Client SOCKET_PROTOCOL_VERSION: \(SOCKET_PROTOCOL_VERSION)
                    Server SOCKET_PROTOCOL_VERSION: \(serverVersion)

                    The client and server versions are incompatible. (Potential fix: restart AeroSpace)
                    """
                return .failure(.customError(msg))
            case .success: return .success(socket)
            case .failure(let e): return .failure(.socketError(e))
        }
    }

    func writeAtomic(_ msg: Codable, _ encoder: JSONEncoder = JSONEncoder()) -> SocketError? {
        let payload = Result { try encoder.encode(msg) }.getOrDie()
        var data = withUnsafeBytes(of: UInt32(payload.count)) { pointer in unsafe Data.init(pointer) }
        check(data.count == 4)
        data.append(payload)
        return unsafe data.withUnsafeBytes { unsafe write($0) }
    }

    func readNonAtomic() -> ReadResult<Data> {
        switch readUInt32() {
            case .success(let count): read(bytes: Int(count))
            case .failure(let e): .failure(e)
        }
    }

    private func write(_ buffer: UnsafeRawBufferPointer) -> SocketError? {
        var written = 0
        while written < buffer.count {
            let n = retryOnEintr { unsafe Darwin.write(fd, buffer.baseAddress.orDie() + written, min(buffer.count - written, maxIoSize)) }
            // NWConnection reported ENOTCONN (not EPIPE) for a write to the connection that the server already closed.
            // Keep the user-visible error the same
            if n < 0 { return SocketError(code: errno == EPIPE ? ENOTCONN : errno) }
            written += n
        }
        return nil
    }

    private func readUInt32() -> ReadResult<UInt32> {
        var result: UInt32 = 0
        return switch withUnsafeMutableBytes(of: &result, { unsafe read(into: $0) }) {
            case nil: .success(result)
            case let e?: .failure(e)
        }
    }

    private func read(bytes size: Int) -> ReadResult<Data> {
        if size == 0 { return .success(Data()) }
        // The buffer is not zeroed in advance, since the size comes from the wire, and it can be big
        let buffer = unsafe malloc(size).orDie()
        if let e = unsafe read(into: UnsafeMutableRawBufferPointer(start: buffer, count: size)) {
            unsafe free(buffer)
            return .failure(e)
        }
        return unsafe .success(Data(bytesNoCopy: buffer, count: size, deallocator: .free))
    }

    private func read(into buffer: UnsafeMutableRawBufferPointer) -> SocketError? {
        var read = 0
        while read < buffer.count {
            let n = retryOnEintr { unsafe Darwin.read(fd, buffer.baseAddress.orDie() + read, min(buffer.count - read, maxIoSize)) }
            // NWConnection reported ENOTCONN when the server closed the connection. Keep the user-visible error the same
            if n == 0 { return SocketError(code: ENOTCONN) }
            if n < 0 { return SocketError(code: errno) }
            read += n
        }
        return nil
    }
}

/// The errors are printed to the users. The texts are the same as NWError.posix (Network.framework) used to produce
struct SocketError: CustomStringConvertible {
    let code: Int32

    private var message: String { unsafe String(cString: strerror(code)) }

    var description: String { "POSIXErrorCode(rawValue: \(code)): \(message)" }

    /// NSError keeps the localization of the text the same as it was for NWError
    var localizedDescription: String {
        NSError(domain: "Network.NWError", code: Int(code), userInfo: ["NSDescription": message]).localizedDescription
    }
}

/// read(2) and write(2) fail with EINVAL if the size is bigger than INT_MAX.
/// The size of the answer comes from the wire as UInt32, so it can be bigger
private let maxIoSize = Int(Int32.max)

private func retryOnEintr<T: SignedInteger>(_ syscall: () -> T) -> T {
    while true {
        let result = syscall()
        if result >= 0 || errno != EINTR { return result }
    }
}
