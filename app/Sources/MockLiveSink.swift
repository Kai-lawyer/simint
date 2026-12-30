import Foundation
import Darwin

/// Localhost live-PCM counter. Parses the production frame format, records counts and flags only, never writes PCM.
final class MockLiveSink: @unchecked Sendable {
    private var listenFd: Int32 = -1
    private(set) var port: UInt16 = 0
    private var thread: Thread?
    private let lock = NSLock()
    private var stopFlag = false

    private(set) var frames: Int = 0
    private(set) var samples: Int = 0
    private(set) var samplesBySource: [String: Int] = [:]
    private(set) var endOfSession: Int = 0
    private(set) var endAll: Int = 0
    private(set) var connectionsAccepted: Int = 0
    private(set) var connectionsClosed: Int = 0
    private(set) var currentlyOpen: Int = 0
    private(set) var lastError: String = ""

    func start() throws {
        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = 0
        addr.sin_addr = in_addr(s_addr: inet_addr("127.0.0.1"))
        let fd = socket(AF_INET, SOCK_STREAM, IPPROTO_TCP)
        guard fd >= 0 else { throw CaptureRefused("mock sink socket failed") }
        var yes: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &yes, socklen_t(MemoryLayout<Int32>.size))
        let bindRc = withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) }
        }
        if bindRc != 0 {
            Darwin.close(fd)
            throw CaptureRefused("mock sink bind failed errno=\(errno)")
        }
        var got = sockaddr_in()
        var gotLen = socklen_t(MemoryLayout<sockaddr_in>.size)
        let gn = withUnsafeMutablePointer(to: &got) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { getsockname(fd, $0, &gotLen) }
        }
        if gn != 0 {
            Darwin.close(fd)
            throw CaptureRefused("mock sink getsockname failed")
        }
        if listen(fd, 8) != 0 {
            Darwin.close(fd)
            throw CaptureRefused("mock sink listen failed")
        }
        listenFd = fd
        port = UInt16(bigEndian: got.sin_port)
        stopFlag = false
        let t = Thread { [weak self] in self?.acceptLoop() }
        thread = t
        t.start()
    }

    func snapshot() -> [String: Any] {
        lock.lock()
        defer { lock.unlock() }
        return [
            "frames": frames,
            "samples_received": samples,
            "samples_by_source": samplesBySource,
            "end_of_session": endOfSession,
            "end_all": endAll,
            "connections_accepted": connectionsAccepted,
            "connections_closed": connectionsClosed,
            "currently_open": currentlyOpen,
            "port": Int(port),
            "last_error": lastError,
            "note": "Counts only. Payload bytes were discarded and not written."
        ]
    }

    func stop() {
        lock.lock(); stopFlag = true; lock.unlock()
        if listenFd >= 0 {
            shutdown(listenFd, SHUT_RDWR)
            Darwin.close(listenFd)
            listenFd = -1
        }
        thread?.cancel()
        thread = nil
    }

    private func acceptLoop() {
        while true {
            lock.lock(); let stop = stopFlag; let lfd = listenFd; lock.unlock()
            if stop || lfd < 0 { return }
            var addr = sockaddr_in()
            var len = socklen_t(MemoryLayout<sockaddr_in>.size)
            let cfd = withUnsafeMutablePointer(to: &addr) { ptr -> Int32 in
                ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { accept(lfd, $0, &len) }
            }
            if cfd < 0 {
                lock.lock(); let stop2 = stopFlag; lock.unlock()
                if stop2 { return }
                continue
            }
            lock.lock()
            connectionsAccepted += 1
            currentlyOpen += 1
            lock.unlock()
            self.handleClient(cfd)
            Darwin.close(cfd)
            lock.lock()
            connectionsClosed += 1
            currentlyOpen = max(0, currentlyOpen - 1)
            lock.unlock()
        }
    }

    private func handleClient(_ fd: Int32) {
        while true {
            lock.lock(); let stop = stopFlag; lock.unlock()
            if stop { return }
            guard let metaLen = readU32(fd) else { return }
            if metaLen > 4_000_000 { return }
            guard let metaData = readExact(fd, Int(metaLen)) else { return }
            guard let pcmLen = readU32(fd) else { return }
            if pcmLen > 20_000_000 { return }
            // Read and discard payload. Do not keep or write samples.
            if pcmLen > 0 {
                guard readExact(fd, Int(pcmLen)) != nil else { return }
            }
            var flags: UInt32 = 0
            var source = "unknown"
            var nMeta = 0
            if let obj = try? JSONSerialization.jsonObject(with: metaData) as? [String: Any] {
                flags = UInt32((obj["flags"] as? Int) ?? Int(obj["flags"] as? UInt32 ?? 0))
                source = String(describing: obj["source"] ?? "unknown")
                nMeta = (obj["n_samples"] as? Int) ?? 0
            }
            let n = nMeta > 0 ? nMeta : (Int(pcmLen) / 2)
            lock.lock()
            frames += 1
            if n > 0 {
                samples += n
                samplesBySource[source, default: 0] += n
            }
            if flags & LiveFlags.endOfSession != 0 { endOfSession += 1 }
            if flags & LiveFlags.endAll != 0 { endAll += 1 }
            lock.unlock()
        }
    }

    private func readU32(_ fd: Int32) -> UInt32? {
        guard let d = readExact(fd, 4), d.count == 4 else { return nil }
        return d.withUnsafeBytes { $0.load(as: UInt32.self).bigEndian }
    }

    private func readExact(_ fd: Int32, _ n: Int) -> Data? {
        if n == 0 { return Data() }
        var buf = [UInt8](repeating: 0, count: n)
        var got = 0
        while got < n {
            let r = buf.withUnsafeMutableBytes { raw -> Int in
                Darwin.recv(fd, raw.baseAddress! + got, n - got, 0)
            }
            if r <= 0 { return nil }
            got += r
        }
        return Data(buf)
    }
}
