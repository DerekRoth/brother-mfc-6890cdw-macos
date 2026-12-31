// Small blocking socket and HTTP helpers.
import Foundation

// MARK: sockets
final class Sock {
    let fd: Int32
    init(_ fd: Int32) { self.fd = fd; var on: Int32 = 1; setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &on, 4) }
    deinit { close(fd) }
    static func connect(_ host: String, _ port: UInt16) -> Sock? {
        var hints = addrinfo(), res: UnsafeMutablePointer<addrinfo>?
        hints.ai_socktype = SOCK_STREAM
        guard getaddrinfo(host, String(port), &hints, &res) == 0 else { return nil }
        defer { freeaddrinfo(res) }
        var p = res
        while let ai = p?.pointee {
            let fd = socket(ai.ai_family, ai.ai_socktype, ai.ai_protocol)
            if fd >= 0 {
                let s = Sock(fd)
                _ = fcntl(fd, F_SETFL, O_NONBLOCK)
                let r = Darwin.connect(fd, ai.ai_addr, ai.ai_addrlen)
                if r == 0 || errno == EINPROGRESS {
                    var pf = pollfd(fd: fd, events: Int16(POLLOUT), revents: 0), e: Int32 = 0, l = socklen_t(4)
                    if poll(&pf, 1, 5000) == 1, getsockopt(fd, SOL_SOCKET, SO_ERROR, &e, &l) == 0, e == 0 {
                        _ = fcntl(fd, F_SETFL, 0); return s
                    }
                }
            }
            p = ai.ai_next
        }
        return nil
    }
    /// nil = timed out, empty = closed
    func read(_ timeout: Double) -> Data? {
        var pf = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
        guard poll(&pf, 1, Int32(timeout * 1000)) > 0 else { return nil }
        var b = [UInt8](repeating: 0, count: 65536)
        let n = recv(fd, &b, b.count, 0)
        return n > 0 ? Data(b[0..<n]) : Data()
    }
    @discardableResult func write(_ d: Data) -> Bool {
        d.withUnsafeBytes { p in
            var o = 0
            while o < p.count { let n = send(fd, p.baseAddress! + o, p.count - o, 0); if n <= 0 { return false }; o += n }
            return true
        }
    }
}


/// Buffered HTTP request reader.
final class Request {
    let sock: Sock; private var buf = Data()
    var method = "", path = "", headers: [String: String] = [:]
    init?(_ s: Sock) {
        sock = s; let sep = Data("\r\n\r\n".utf8)
        while buf.range(of: sep) == nil { guard buf.count < 65536, let r = s.read(15), !r.isEmpty else { return nil }; buf.append(r) }
        let cut = buf.range(of: sep)!, lines = String(decoding: buf[..<cut.lowerBound], as: UTF8.self).components(separatedBy: "\r\n")
        buf = Data(buf[cut.upperBound...])
        let f = lines[0].split(separator: " ").map(String.init); guard f.count >= 2 else { return nil }
        method = f[0]; path = URLComponents(string: f[1])?.path ?? f[1]
        for l in lines.dropFirst() { if let i = l.firstIndex(of: ":") { headers[l[..<i].lowercased()] = l[l.index(after: i)...].trimmingCharacters(in: .whitespaces) } }
    }
    /// Only programs on this Mac that address us as localhost: keeps web pages from reaching the service.
    var isLocal: Bool {
        let h = (headers["host"] ?? "").lowercased(), name = h.hasPrefix("[") ? String(h.prefix { $0 != "]" }) + "]" : String(h.prefix { $0 != ":" })
        return ["localhost", "localhost.", "127.0.0.1", "[::1]"].contains(name) && headers["origin"] == nil
    }
    private func fill() -> Bool { guard let r = sock.read(60), !r.isEmpty else { return false }; buf.append(r); return true }
    private func line() -> String? {
        while true {
            if let i = buf.firstIndex(of: 10) { let l = String(decoding: buf[buf.startIndex..<i], as: UTF8.self); buf = Data(buf[(i + 1)...]); return l.trimmingCharacters(in: .whitespacesAndNewlines) }
            guard buf.count < 4096, fill() else { return nil }
        }
    }
    private func take(_ n: Int, _ out: (Data) -> Bool) -> Bool {
        var n = n
        while n > 0 {
            if buf.isEmpty, !fill() { return false }
            let k = min(n, buf.count); guard out(Data(buf.prefix(k))) else { return false }
            buf = Data(buf.dropFirst(k)); n -= k
        }
        return true
    }
    /// Streams the body; false if it was cut short.
    func body(_ out: (Data) -> Bool) -> Bool {
        if headers["expect"]?.lowercased() == "100-continue" { sock.write(Data("HTTP/1.1 100 Continue\r\n\r\n".utf8)) }
        if headers["transfer-encoding"]?.lowercased() == "chunked" {
            while true {
                guard let l = line(), let n = Int(l.prefix { $0 != ";" }, radix: 16), n >= 0 else { return false }
                if n == 0 { while let t = line() { if t.isEmpty { return true } }; return false }
                guard take(n, out), line() != nil else { return false }
            }
        }
        guard let n = Int(headers["content-length"] ?? "0"), n >= 0 else { return false }
        return take(n, out)
    }
    func smallBody(_ limit: Int = 1 << 20) -> Data? { var d = Data(); return body { d.append($0); return d.count <= limit } ? d : nil }
    func reply(_ code: String, _ type: String = "text/xml", _ body: Data = Data(), _ extra: String = "") {
        sock.write(Data("HTTP/1.1 \(code)\r\nServer: mfc6890d\r\nContent-Type: \(type)\r\nContent-Length: \(body.count)\r\nConnection: close\r\n\(extra)\r\n".utf8) + body)
    }
    func reply(_ code: String, xml: String) { reply(code, "text/xml", Data(xml.utf8)) }
}
