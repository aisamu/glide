import Darwin
import Foundation

/// Sub-millisecond POSIX AF_UNIX stream socket server (owner-only 0600 permissions)
/// speaking newline-delimited JSON (NDJSON) between `GlideApp`, `glide` CLI, and `raycast-glide`.
public final class DaemonServer: @unchecked Sendable {
    public let socketPath: String
    public var uiKeyPath: String { UIKeyManager.keyPath(forSocket: socketPath) }
    private let dispatcher: DaemonDispatcher
    private var serverFD: Int32 = -1
    private var isRunning = false
    private let queue = DispatchQueue(label: "dev.glide.daemon.accept", qos: .userInteractive)

    public init(socketPath: String = GlideConfig.defaultSocketPath(), dispatcher: DaemonDispatcher) {
        self.socketPath = socketPath
        self.dispatcher = dispatcher
    }

    public func start() throws {
        guard !isRunning else { return }
        let dir = (socketPath as NSString).deletingLastPathComponent
        try FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: dir)
        unlink(socketPath)

        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else {
            throw NSError(domain: "GlideIPC", code: Int(errno), userInfo: [NSLocalizedDescriptionKey: "socket() failed"])
        }

        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        let maxLen = MemoryLayout.size(ofValue: addr.sun_path)
        _ = socketPath.withCString { cstr in
            strncpy(&addr.sun_path.0, cstr, maxLen - 1)
        }
        let addrLen = socklen_t(MemoryLayout<sockaddr_un>.size)
        let bindRes = withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockPtr in
                bind(fd, sockPtr, addrLen)
            }
        }
        guard bindRes == 0 else {
            let err = errno
            close(fd)
            throw NSError(domain: "GlideIPC", code: Int(err), userInfo: [NSLocalizedDescriptionKey: "bind(\(socketPath)) failed: \(err)"])
        }

        chmod(socketPath, 0o600)
        guard listen(fd, 16) == 0 else {
            let err = errno
            close(fd)
            throw NSError(domain: "GlideIPC", code: Int(err), userInfo: [NSLocalizedDescriptionKey: "listen() failed"])
        }

        let key = UIKeyManager.generateKey()
        try UIKeyManager.writeKey(key, to: uiKeyPath)
        dispatcher.setUIKey(key)

        serverFD = fd
        isRunning = true

        queue.async { [weak self] in
            self?.acceptLoop()
        }
    }

    public func stop() {
        isRunning = false
        if serverFD >= 0 {
            close(serverFD)
            serverFD = -1
        }
        unlink(socketPath)
        dispatcher.setUIKey(nil)
        UIKeyManager.removeKey(at: uiKeyPath)
    }

    private func acceptLoop() {
        while isRunning && serverFD >= 0 {
            let clientFD = accept(serverFD, nil, nil)
            if clientFD < 0 {
                if !isRunning { break }
                continue
            }
            var noSigPipe: Int32 = 1
            setsockopt(clientFD, SOL_SOCKET, SO_NOSIGPIPE, &noSigPipe, socklen_t(MemoryLayout<Int32>.size))
            DispatchQueue.global(qos: .userInteractive).async { [dispatcher] in
                Self.handleClient(fd: clientFD, dispatcher: dispatcher)
            }
        }
    }

    /// Persistent keep-alive NDJSON loop: one client connection can issue many RPCs with zero reconnect overhead.
    private static func handleClient(fd: Int32, dispatcher: DaemonDispatcher) {
        defer { close(fd) }
        var data = Data()
        var buf = [UInt8](repeating: 0, count: 8192)
        let decoder = JSONDecoder()
        let encoder = JSONEncoder()

        while true {
            while let nl = data.firstIndex(of: UInt8(ascii: "\n")) {
                let lineData = Data(data[..<nl])
                data = Data(data[data.index(after: nl)...])
                guard !lineData.isEmpty else { continue }

                let responseData: Data
                if let req = try? decoder.decode(DaemonRequest.self, from: lineData) {
                    let sem = DispatchSemaphore(value: 0)
                    final class Box: @unchecked Sendable { var resp: DaemonResponse? }
                    let box = Box()
                    Task {
                        box.resp = await dispatcher.handle(req)
                        sem.signal()
                    }
                    sem.wait()
                    let resp = box.resp ?? DaemonResponse(id: req.id, ok: false, error: "Empty response")
                    responseData = (try? encoder.encode(resp)) ?? Data("{\"id\":\"\(req.id)\",\"ok\":false}".utf8)
                } else {
                    responseData = Data("{\"id\":\"0\",\"ok\":false,\"error\":\"Invalid JSON request\"}".utf8)
                }

                var payload = responseData
                payload.append(UInt8(ascii: "\n"))
                let writeOK = payload.withUnsafeBytes { raw -> Bool in
                    guard let base = raw.baseAddress else { return false }
                    var sent = 0
                    while sent < payload.count {
                        let w = write(fd, base.advanced(by: sent), payload.count - sent)
                        if w <= 0 { return false }
                        sent += w
                    }
                    return true
                }
                if !writeOK { return }
            }

            if data.count > 4 * 1024 * 1024 { return }
            let n = read(fd, &buf, buf.count)
            if n <= 0 { break }
            data.append(contentsOf: buf[0..<n])
        }
    }
}

/// Fast synchronous Unix-socket client for CLI & health probes.
public enum DaemonClient {
    public static func send(_ request: DaemonRequest, socketPath: String = GlideConfig.defaultSocketPath(), timeoutSeconds: Int = 15) -> DaemonResponse? {
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { return nil }
        defer { close(fd) }
        var noSigPipe: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &noSigPipe, socklen_t(MemoryLayout<Int32>.size))
        var tv = timeval(tv_sec: max(1, timeoutSeconds), tv_usec: 0)
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
        setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))

        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        let maxLen = MemoryLayout.size(ofValue: addr.sun_path)
        _ = socketPath.withCString { strncpy(&addr.sun_path.0, $0, maxLen - 1) }

        let conn = withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                connect(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        guard conn == 0 else { return nil }

        guard var data = try? JSONEncoder().encode(request) else { return nil }
        data.append(UInt8(ascii: "\n"))
        data.withUnsafeBytes { raw in
            guard let base = raw.baseAddress else { return }
            _ = write(fd, base, data.count)
        }

        var out = Data()
        var buf = [UInt8](repeating: 0, count: 8192)
        while true {
            let n = read(fd, &buf, buf.count)
            if n <= 0 { break }
            out.append(contentsOf: buf[0..<n])
            if buf[0..<n].contains(UInt8(ascii: "\n")) { break }
        }
        return try? JSONDecoder().decode(DaemonResponse.self, from: out)
    }

    public static func isReachable(socketPath: String = GlideConfig.defaultSocketPath()) -> Bool {
        send(DaemonRequest(method: "ping"), socketPath: socketPath)?.ok == true
    }
}
