import CryptoKit
import Foundation

public struct RemoteHTTPRequest: Sendable {
    public var method: String
    public var target: String
    public var path: String
    public var query: [String: String]
    public var headers: [String: String]
    public var body: Data

    public func header(_ name: String) -> String? {
        headers[name.lowercased()]
    }

    public func queryItem(_ name: String) -> String? {
        query[name]
    }
}

public enum RemoteHTTPCodec {
    public static let maxHeaderBytes = 32 * 1024
    public static let maxBodyBytes = 2 * 1024 * 1024
    private static let wsMagicGUID = "258EAFA5-E914-47DA-95CA-C5AB0DC85B11"

    public static func parse(_ data: Data) -> (request: RemoteHTTPRequest, consumed: Int)? {
        let sep = Data("\r\n\r\n".utf8)
        guard let range = data.range(of: sep) else {
            return nil
        }
        guard range.lowerBound <= maxHeaderBytes else { return nil }
        let headerData = data[..<range.lowerBound]
        guard let headerStr = String(data: headerData, encoding: .utf8) else { return nil }
        let lines = headerStr.components(separatedBy: "\r\n")
        guard let requestLine = lines.first else { return nil }
        let parts = requestLine.split(separator: " ", maxSplits: 2)
        guard parts.count >= 2 else { return nil }

        let method = String(parts[0]).uppercased()
        let target = String(parts[1])

        var path = target
        var query: [String: String] = [:]
        if let qIdx = target.firstIndex(of: "?") {
            path = String(target[..<qIdx])
            let rawQ = String(target[target.index(after: qIdx)...])
            for pair in rawQ.split(separator: "&") {
                let kv = pair.split(separator: "=", maxSplits: 1)
                let k = String(kv[0]).replacingOccurrences(of: "+", with: " ").removingPercentEncoding ?? String(kv[0])
                let v = kv.count > 1
                    ? (String(kv[1]).replacingOccurrences(of: "+", with: " ").removingPercentEncoding ?? String(kv[1]))
                    : ""
                query[k] = v
            }
        }

        var headers: [String: String] = [:]
        for line in lines.dropFirst() {
            guard let colon = line.firstIndex(of: ":") else { continue }
            let k = line[..<colon].trimmingCharacters(in: .whitespaces).lowercased()
            let v = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
            headers[k] = v
        }

        let contentLength = Int(headers["content-length"] ?? "0") ?? 0
        guard contentLength >= 0, contentLength <= maxBodyBytes else { return nil }
        let bodyStart = range.upperBound
        guard data.count >= bodyStart + contentLength else { return nil }
        let body = contentLength > 0 ? Data(data[bodyStart..<(bodyStart + contentLength)]) : Data()

        let req = RemoteHTTPRequest(method: method, target: target, path: path, query: query, headers: headers, body: body)
        return (req, bodyStart + contentLength)
    }

    public static func response(
        status: Int,
        statusText: String? = nil,
        contentType: String = "application/json; charset=utf-8",
        extraHeaders: [(String, String)] = [],
        body: Data = Data()
    ) -> Data {
        let reason = statusText ?? defaultReason(for: status)
        var head = "HTTP/1.1 \(status) \(reason)\r\n"
        head += "Content-Type: \(contentType)\r\n"
        head += "Content-Length: \(body.count)\r\n"
        head += "Cache-Control: no-store\r\n"
        head += "X-Content-Type-Options: nosniff\r\n"
        head += "X-Frame-Options: DENY\r\n"
        head += "Connection: close\r\n"
        for (k, v) in extraHeaders {
            head += "\(k): \(v)\r\n"
        }
        head += "\r\n"
        var out = Data(head.utf8)
        out.append(body)
        return out
    }

    public static func websocketAcceptKey(for clientKey: String) -> String {
        let digest = Insecure.SHA1.hash(data: Data((clientKey.trimmingCharacters(in: .whitespaces) + wsMagicGUID).utf8))
        return Data(digest).base64EncodedString()
    }

    public static func websocketUpgradeResponse(acceptKey: String) -> Data {
        let head = [
            "HTTP/1.1 101 Switching Protocols",
            "Upgrade: websocket",
            "Connection: Upgrade",
            "Sec-WebSocket-Accept: \(acceptKey)",
            "",
            "",
        ].joined(separator: "\r\n")
        return Data(head.utf8)
    }

    private static func defaultReason(for status: Int) -> String {
        switch status {
        case 200: return "OK"
        case 204: return "No Content"
        case 400: return "Bad Request"
        case 401: return "Unauthorized"
        case 403: return "Forbidden"
        case 404: return "Not Found"
        case 405: return "Method Not Allowed"
        case 429: return "Too Many Requests"
        default: return "Error"
        }
    }
}

public enum RemoteWSOpcode: UInt8, Sendable {
    case continuation = 0x0
    case text = 0x1
    case binary = 0x2
    case close = 0x8
    case ping = 0x9
    case pong = 0xA
}

public struct RemoteWSFrame: Sendable, Equatable {
    public var fin: Bool
    public var opcode: RemoteWSOpcode
    public var payload: Data
}

public enum RemoteWSCodec {
    public static let maxFrameBytes = 8 * 1024 * 1024

    public enum DecodeResult: Sendable {
        case frame(RemoteWSFrame)
        case incomplete
        case invalid
    }

    /// Decodes a single RFC 6455 WebSocket frame from the start of `buffer`, removing consumed bytes on success.
    public static func decode(_ buffer: inout Data) -> DecodeResult {
        guard buffer.count >= 2 else { return .incomplete }
        let b0 = buffer[buffer.startIndex]
        let b1 = buffer[buffer.startIndex + 1]
        let fin = (b0 & 0x80) != 0
        guard let opcode = RemoteWSOpcode(rawValue: b0 & 0x0F) else { return .invalid }
        let masked = (b1 & 0x80) != 0
        var length = UInt64(b1 & 0x7F)
        var offset = 2

        if length == 126 {
            guard buffer.count >= 4 else { return .incomplete }
            length = (UInt64(buffer[buffer.startIndex + 2]) << 8) | UInt64(buffer[buffer.startIndex + 3])
            offset = 4
        } else if length == 127 {
            guard buffer.count >= 10 else { return .incomplete }
            var val: UInt64 = 0
            for i in 0..<8 {
                val = (val << 8) | UInt64(buffer[buffer.startIndex + 2 + i])
            }
            length = val
            offset = 10
        }

        guard length <= UInt64(maxFrameBytes) else { return .invalid }
        let maskLen = masked ? 4 : 0
        let total = offset + maskLen + Int(length)
        guard buffer.count >= total else { return .incomplete }

        var payload = Data(buffer[(buffer.startIndex + offset + maskLen)..<(buffer.startIndex + total)])
        if masked {
            let m0 = buffer[buffer.startIndex + offset]
            let m1 = buffer[buffer.startIndex + offset + 1]
            let m2 = buffer[buffer.startIndex + offset + 2]
            let m3 = buffer[buffer.startIndex + offset + 3]
            let mask = [m0, m1, m2, m3]
            let count = payload.count
            payload.withUnsafeMutableBytes { raw in
                guard let ptr = raw.bindMemory(to: UInt8.self).baseAddress else { return }
                for i in 0..<count {
                    ptr[i] ^= mask[i & 3]
                }
            }
        }
        buffer.removeSubrange(buffer.startIndex..<(buffer.startIndex + total))
        return .frame(RemoteWSFrame(fin: fin, opcode: opcode, payload: payload))
    }

    /// Encodes an unmasked server-to-client RFC 6455 frame.
    public static func encode(opcode: RemoteWSOpcode, payload: Data = Data()) -> Data {
        let len = payload.count
        var out = Data(capacity: len + 10)
        out.append(0x80 | opcode.rawValue)
        if len < 126 {
            out.append(UInt8(len))
        } else if len <= Int(UInt16.max) {
            out.append(126)
            out.appendBE(UInt16(len))
        } else {
            out.append(127)
            var be = UInt64(len).bigEndian
            Swift.withUnsafeBytes(of: &be) { out.append(contentsOf: $0) }
        }
        out.append(payload)
        return out
    }
}
