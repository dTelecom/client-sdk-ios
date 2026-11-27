import Darwin
import Foundation

// Apple's UNIX socket address can reach SOCK_MAXADDRLEN bytes, including the
// two-byte header. The fixed sockaddr_un.sun_path is shorter on Apple platforms.
package struct BroadcastSocketAddress {
    let path: String
    private let length: Int
    private static let header = MemoryLayout<sockaddr_un>.offset(of: \.sun_path)!

    package init(_ url: URL) throws {
        path = url.path
        guard url.isFileURL, path.hasPrefix("/"), !path.utf8.contains(0) else { throw POSIXError(.EINVAL) }
        length = Self.header + path.utf8.count
        guard length <= Int(SOCK_MAXADDRLEN) else { throw BroadcastError.pathTooLong }
    }

    func call(_ operation: (UnsafePointer<sockaddr>, socklen_t) -> Int32) throws {
        let memory = UnsafeMutableRawPointer.allocate(byteCount: length, alignment: MemoryLayout<sockaddr>.alignment)
        defer { memory.deallocate() }
        memory.storeBytes(of: UInt8(length), as: UInt8.self)
        memory.storeBytes(of: UInt8(AF_UNIX), toByteOffset: 1, as: UInt8.self)
        path.utf8CString.withUnsafeBytes { bytes in
            memory.advanced(by: Self.header).copyMemory(from: bytes.baseAddress!, byteCount: length - Self.header)
        }
        guard operation(UnsafePointer(memory.assumingMemoryBound(to: sockaddr.self)), socklen_t(length)) == 0 else {
            throw socketError()
        }
    }
}

private func socketError() -> POSIXError { POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }

private func prepareDescriptor(_ fd: Int32) throws {
    guard fd >= 0 else { throw socketError() }
    var yes: Int32 = 1
    guard fcntl(fd, F_SETFD, FD_CLOEXEC) != -1, fcntl(fd, F_SETFL, O_NONBLOCK) != -1,
          setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &yes, socklen_t(MemoryLayout.size(ofValue: yes))) == 0 else {
        throw socketError()
    }
}

/// All operations and callbacks for a stream execute on its owner's serial queue.
package final class BroadcastSocket {
    private let fd: Int32
    private let queue: DispatchQueue
    private let io: DispatchIO
    private var connecting: DispatchSourceWrite?
    private var closed = false

    fileprivate init(fd: Int32, queue: DispatchQueue) {
        self.fd = fd
        self.queue = queue
        io = DispatchIO(type: .stream, fileDescriptor: fd, queue: queue) { _ in Darwin.close(fd) }
        io.setLimit(lowWater: 1)
    }

    package static func connect(to url: URL, queue: DispatchQueue,
                                ready: @escaping (Result<BroadcastSocket, Error>) -> Void) throws -> BroadcastSocket {
        let address = try BroadcastSocketAddress(url)
        let fd = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
        do {
            try prepareDescriptor(fd)
            do {
                try address.call { Darwin.connect(fd, $0, $1) }
            } catch let error as POSIXError where error.code == .EINPROGRESS {
                let socket = BroadcastSocket(fd: fd, queue: queue)
                let source = DispatchSource.makeWriteSource(fileDescriptor: fd, queue: queue)
                socket.connecting = source
                source.setEventHandler { [weak socket] in
                    guard let socket, !socket.closed else { return }
                    socket.connecting?.cancel()
                    socket.connecting = nil
                    var error: Int32 = 0
                    var size = socklen_t(MemoryLayout.size(ofValue: error))
                    if getsockopt(fd, SOL_SOCKET, SO_ERROR, &error, &size) != 0 { error = errno }
                    if error == 0 { ready(.success(socket)) }
                    else { socket.close(); ready(.failure(POSIXError(POSIXErrorCode(rawValue: error) ?? .EIO))) }
                }
                source.resume()
                return socket
            }
            let socket = BroadcastSocket(fd: fd, queue: queue)
            queue.async { if !socket.closed { ready(.success(socket)) } }
            return socket
        } catch {
            if fd >= 0 { Darwin.close(fd) }
            throw error
        }
    }

    /// DispatchIO may deliver several regions, including a final empty EOF region.
    package func readExactly(_ count: Int, completion: @escaping (Data?) -> Void) {
        var result = Data()
        io.read(offset: 0, length: count, queue: queue) { done, chunk, error in
            if let chunk { result.append(contentsOf: chunk) }
            if done { completion(error == 0 && result.count == count ? result : nil) }
        }
    }

    package func write(_ data: Data, completion: @escaping (Error?) -> Void) {
        let payload = data.withUnsafeBytes { DispatchData(bytes: $0) }
        io.write(offset: 0, data: payload, queue: queue) { done, _, error in
            if done { completion(error == 0 ? nil : POSIXError(POSIXErrorCode(rawValue: error) ?? .EIO)) }
        }
    }

    package func close() {
        guard !closed else { return }
        closed = true
        connecting?.cancel()
        connecting = nil
        Darwin.shutdown(fd, SHUT_RDWR)
        io.close(flags: .stop)
    }

    deinit { connecting?.cancel(); io.close(flags: .stop) }
}

/// The persistent lock file stays in the protected group. Holding its exclusive
/// advisory lock lets a new host remove a socket left by a terminated host.
package final class BroadcastSocketListener {
    private let address: BroadcastSocketAddress
    private let queue: DispatchQueue
    private var source: DispatchSourceRead?
    private var lockFD: Int32 = -1

    package init(url: URL, queue: DispatchQueue) throws {
        address = try BroadcastSocketAddress(url)
        self.queue = queue
    }

    package func start(accepted: @escaping (BroadcastSocket) -> Void, failed: @escaping () -> Void) throws {
        guard lockFD < 0 else { throw POSIXError(.EALREADY) }
        let lock = open(address.path + ".lock", O_CREAT | O_RDWR | O_CLOEXEC | O_NOFOLLOW, 0o600)
        guard lock >= 0 else { throw socketError() }
        guard flock(lock, LOCK_EX | LOCK_NB) == 0 else { let error = socketError(); Darwin.close(lock); throw error }
        let fd = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
        var bound = false
        do {
            try prepareDescriptor(fd)
            var old = stat()
            if lstat(address.path, &old) == 0 {
                guard old.st_mode & S_IFMT == S_IFSOCK else { throw POSIXError(.EEXIST) }
                guard unlink(address.path) == 0 else { throw socketError() }
            } else if errno != ENOENT { throw socketError() }
            try address.call { Darwin.bind(fd, $0, $1) }
            bound = true
            guard Darwin.listen(fd, 1) == 0 else { throw socketError() }
            let reader = DispatchSource.makeReadSource(fileDescriptor: fd, queue: queue)
            reader.setEventHandler { [weak self] in
                guard let self, self.source != nil else { return }
                let peer = Darwin.accept(fd, nil, nil)
                if peer < 0 {
                    if errno != EAGAIN && errno != EINTR && errno != ECONNABORTED { failed() }
                    return
                }
                do { try prepareDescriptor(peer); accepted(BroadcastSocket(fd: peer, queue: self.queue)) }
                catch { Darwin.close(peer) }
            }
            reader.setCancelHandler { Darwin.close(fd) }
            lockFD = lock
            source = reader
            reader.resume()
        } catch {
            if bound { unlink(address.path) }
            if fd >= 0 { Darwin.close(fd) }
            Darwin.close(lock)
            throw error
        }
    }

    package func stop() {
        guard lockFD >= 0 else { return }
        source?.cancel()
        source = nil
        unlink(address.path)
        Darwin.close(lockFD)
        lockFD = -1
    }

    deinit { stop() }
}
