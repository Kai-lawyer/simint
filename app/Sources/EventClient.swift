import Foundation

final class EventClient: @unchecked Sendable {
    let host: String
    let port: UInt16
    private var fileHandle: FileHandle?
    private var buffer = Data()
    var onEvent: (([String: Any]) -> Void)?
    var onDisconnect: (() -> Void)?

    init(host: String, port: UInt16) {
        self.host = host
        self.port = port
    }

    func connectWithRetry(timeout: TimeInterval) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if connectOnce() { return true }
            Thread.sleep(forTimeInterval: 0.15)
        }
        return false
    }

    private func connectOnce() -> Bool {
        let s = NativeSocket()
        do {
            try s.connect(host: host, port: port)
            fileHandle = FileHandle(fileDescriptor: s.releaseDescriptor(), closeOnDealloc: true)
            fileHandle?.readabilityHandler = { [weak self] h in
                self?.consume(h)
            }
            return true
        } catch {
            return false
        }
    }

    private func consume(_ h: FileHandle) {
        let data = h.availableData
        if data.isEmpty {
            h.readabilityHandler = nil
            DispatchQueue.main.async { self.onDisconnect?() }
            return
        }
        buffer.append(data)
        while let range = buffer.range(of: Data([0x0A])) {
            let line = buffer.subdata(in: buffer.startIndex..<range.lowerBound)
            buffer.removeSubrange(buffer.startIndex...range.lowerBound)
            if line.isEmpty { continue }
            if let obj = try? JSONSerialization.jsonObject(with: line),
               let dict = obj as? [String: Any] {
                DispatchQueue.main.async { self.onEvent?(dict) }
            }
        }
    }

    func close() {
        fileHandle?.readabilityHandler = nil
        try? fileHandle?.close()
        fileHandle = nil
    }
}

/// Minimal POSIX TCP client (no extra packages).
final class NativeSocket {
    private var fd: Int32 = -1

    func connect(host: String, port: UInt16) throws {
        var hints = addrinfo(
            ai_flags: 0, ai_family: AF_INET, ai_socktype: SOCK_STREAM,
            ai_protocol: IPPROTO_TCP, ai_addrlen: 0, ai_canonname: nil,
            ai_addr: nil, ai_next: nil
        )
        var res: UnsafeMutablePointer<addrinfo>?
        let err = getaddrinfo(host, String(port), &hints, &res)
        guard err == 0, let info = res else {
            throw POSIXError(err)
        }
        defer { freeaddrinfo(res) }
        fd = socket(info.pointee.ai_family, info.pointee.ai_socktype, info.pointee.ai_protocol)
        guard fd >= 0 else { throw POSIXError(errno) }
        let c = Darwin.connect(fd, info.pointee.ai_addr, info.pointee.ai_addrlen)
        guard c == 0 else {
            Darwin.close(fd)
            fd = -1
            throw POSIXError(errno)
        }
        var nodelay: Int32 = 1
        setsockopt(fd, IPPROTO_TCP, TCP_NODELAY, &nodelay, socklen_t(MemoryLayout<Int32>.size))
    }

    func releaseDescriptor() -> Int32 {
        let out = fd
        fd = -1
        return out
    }

    deinit {
        if fd >= 0 { Darwin.close(fd) }
    }

    struct POSIXError: Error { let code: Int32; init(_ c: Int32) { code = c } }
}
