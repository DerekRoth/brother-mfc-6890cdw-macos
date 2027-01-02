// Finds the printer on the network and reads its status and ink levels (SNMP v1).
import Foundation

final class Device {
    static let shared = Device()
    private let lock = NSLock()
    private var found: String?, fixed: String?
    var host: String? { lock.lock(); defer { lock.unlock() }; return fixed ?? found }

    /// Uses a fixed address if given, otherwise watches Bonjour for an MFC-6890CDW.
    func start(_ host: String?) {
        if let h = host { fixed = h; return }
        Thread.detachNewThread { while true { self.browse(); sleep(5) } }
    }
    private func pump(_ ref: DNSServiceRef, _ until: () -> Bool) -> Bool {
        while !until() {
            var pf = pollfd(fd: DNSServiceRefSockFD(ref), events: Int16(POLLIN), revents: 0)
            let n = poll(&pf, 1, 1000); if n < 0 && errno != EINTR { return false }
            if n > 0, DNSServiceProcessResult(ref) != kDNSServiceErr_NoError { return false }
        }
        return true
    }
    private final class Names { var list: [(String, String, UInt32)] = [] }
    private final class Target { var host: String?, match = false }
    private func browse() {
        let names = Names(); var ref: DNSServiceRef?
        guard DNSServiceBrowse(&ref, 0, 0, "_pdl-datastream._tcp", "local.", { _, flags, ifx, err, name, _, domain, ctx in
            guard err == 0, flags & kDNSServiceFlagsAdd != 0, let name, let domain, let ctx else { return }
            Unmanaged<Names>.fromOpaque(ctx).takeUnretainedValue().list.append((String(cString: name), String(cString: domain), ifx))
        }, Unmanaged.passUnretained(names).toOpaque()) == 0, let r = ref else { return }
        defer { DNSServiceRefDeallocate(r) }
        _ = pump(r) {
            while !names.list.isEmpty { let n = names.list.removeFirst(); self.resolve(n.0, n.1, n.2) }
            return false
        }
    }
    private func resolve(_ name: String, _ domain: String, _ ifx: UInt32) {
        let t = Target(); var ref: DNSServiceRef?
        guard DNSServiceResolve(&ref, 0, ifx, name, "_pdl-datastream._tcp", domain, { _, _, _, err, _, target, _, len, txt, ctx in
            guard err == 0, let target, let txt, let ctx else { return }
            let t = Unmanaged<Target>.fromOpaque(ctx).takeUnretainedValue()
            t.host = String(cString: target); t.match = Data(bytes: txt, count: Int(len)).range(of: Data("MFC-6890CDW".utf8)) != nil
        }, Unmanaged.passUnretained(t).toOpaque()) == 0, let r = ref else { return }
        defer { DNSServiceRefDeallocate(r) }
        let end = Date() + 5
        _ = pump(r) { t.host != nil || Date() > end }
        guard t.match, let h = t.host else { return }
        lock.lock(); if found != h { found = h; log("found printer at \(h)") }; lock.unlock()
    }

    // MARK: status
    struct Status { var online = false, busy = false, reasons: [String] = [], ink: [(name: String, level: Int)] = [], message = "" }
    private var cached = Status(), at = Date.distantPast
    private let slock = NSLock()
    func status(maxAge: Double = 5) -> Status {
        slock.lock(); defer { slock.unlock() }
        if Date().timeIntervalSince(at) > maxAge { cached = read(); at = Date() }
        return cached
    }
    /// Whether the printer is switched on. Falls back to its print port for networks that block SNMP.
    func reachable() -> Bool {
        guard let h = host else { return false }
        plock.lock(); let printing = !offline && printJobs.contains { $0.state == IPP_JSTATE_PROCESSING }; plock.unlock()
        return status().online || printing || Sock.connect(h, printerPort) != nil      // the port takes one connection at a time
    }
    private func read() -> Status {
        var s = Status()
        let oids = ["1.3.6.1.2.1.25.3.5.1.1.1", "1.3.6.1.2.1.25.3.5.1.2.1", "1.3.6.1.4.1.2435.2.3.9.4.2.1.5.5.8.0", "1.3.6.1.2.1.43.16.5.1.2.1.1"]
        guard let h = host, let v = SNMP.get(h, oids) else { return s }
        s.online = true
        s.busy = v[0].first == 4 || v[0].first == 5
        // hrPrinterDetectedErrorState bits
        let e = v[1].first.map(Int.init) ?? 0, e2 = v[1].count > 1 ? Int(v[1][v[1].startIndex + 1]) : 0
        for (bit, r) in [(0x40, "media-empty-error"), (0x20, "marker-supply-low-warning"), (0x10, "marker-supply-empty-error"), (0x08, "door-open-error"), (0x04, "media-jam-error"), (0x02, "paused"), (0x01, "other-error")] where e & bit != 0 { s.reasons.append(r) }
        if e2 & 0x20 != 0 { s.reasons.append("input-tray-missing-error") }
        // Brother: A1..A4 = black, cyan, magenta, yellow (checked against the printer's screen); each "tag 01 02 level full"
        let d = [UInt8](v[2]); var i = 0, l: [UInt8: Int] = [:]
        while i + 4 < d.count, d[i] != 0xff { if d[i+2] == 2, d[i+4] > 0 { l[d[i]] = min(100, Int(d[i+3]) * 100 / Int(d[i+4])) }; i += 3 + Int(d[i+2]) }
        for (t, n) in [(UInt8(0xa1), "black"), (0xa2, "cyan"), (0xa3, "magenta"), (0xa4, "yellow")] { if let q = l[t] { s.ink.append((n, q)) } }
        s.message = String(decoding: v[3].filter { $0 >= 32 && $0 < 127 }, as: UTF8.self).trimmingCharacters(in: .whitespaces)
        return s
    }
}

/// Minimal SNMP v1 GET.
enum SNMP {
    private static func tlv(_ t: UInt8, _ b: [UInt8]) -> [UInt8] { b.count < 128 ? [t, UInt8(b.count)] + b : [t, 0x82, UInt8(b.count >> 8), UInt8(b.count & 255)] + b }
    private static func oid(_ s: String) -> [UInt8] {
        let n = s.split(separator: ".").compactMap { Int($0) }; var o = [UInt8(n[0] * 40 + n[1])]
        for v in n.dropFirst(2) { var p = [UInt8(v & 127)], x = v >> 7; while x > 0 { p.insert(UInt8(x & 127 | 128), at: 0); x >>= 7 }; o += p }
        return tlv(6, o)
    }
    private static func item(_ d: [UInt8], _ i: inout Int) -> (UInt8, [UInt8])? {
        guard i + 1 < d.count else { return nil }
        let t = d[i]; var n = Int(d[i+1]); i += 2
        if n >= 128 { let k = n & 127; guard k <= 2, i + k <= d.count else { return nil }; n = 0; for _ in 0..<k { n = n << 8 | Int(d[i]); i += 1 } }
        guard i + n <= d.count else { return nil }
        defer { i += n }; return (t, Array(d[i..<(i + n)]))
    }
    static func parse(_ d: [UInt8], _ id: [UInt8], _ count: Int) -> [Data]? {
        var i = 0; guard let m = item(d, &i), m.0 == 0x30 else { return nil }
        i = 0; guard item(m.1, &i) != nil, item(m.1, &i) != nil, let p = item(m.1, &i), p.0 == 0xa2 else { return nil }
        i = 0; guard let rid = item(p.1, &i), rid.1 == id, let e = item(p.1, &i), e.1.allSatisfy({ $0 == 0 }), item(p.1, &i) != nil, let l = item(p.1, &i) else { return nil }
        i = 0; var out: [Data] = []
        while let vb = item(l.1, &i) { var k = 0; guard item(vb.1, &k) != nil, let v = item(vb.1, &k) else { return nil }; out.append(Data(v.1)) }
        return out.count == count ? out : nil
    }
    static func get(_ host: String, _ oids: [String]) -> [Data]? {
        var hints = addrinfo(), res: UnsafeMutablePointer<addrinfo>?; hints.ai_socktype = SOCK_DGRAM; hints.ai_family = AF_INET
        guard getaddrinfo(host, "161", &hints, &res) == 0, let ai = res?.pointee else { return nil }
        defer { freeaddrinfo(res) }
        let fd = socket(ai.ai_family, SOCK_DGRAM, 0); guard fd >= 0 else { return nil }; defer { close(fd) }
        guard connect(fd, ai.ai_addr, ai.ai_addrlen) == 0 else { return nil }
        let id: [UInt8] = [UInt8.random(in: 1...127), UInt8.random(in: 0...255)]
        let pdu = tlv(0xa0, tlv(2, id) + tlv(2, [0]) + tlv(2, [0]) + tlv(0x30, oids.flatMap { tlv(0x30, oid($0) + [5, 0]) }))
        let msg = tlv(0x30, tlv(2, [0]) + tlv(4, Array("public".utf8)) + pdu)
        for _ in 0..<2 {
            guard send(fd, msg, msg.count, 0) == msg.count else { return nil }
            var pf = pollfd(fd: fd, events: Int16(POLLIN), revents: 0), b = [UInt8](repeating: 0, count: 2048)
            if poll(&pf, 1, 1500) > 0 { let n = recv(fd, &b, b.count, 0); if n > 0, let r = parse(Array(b[0..<n]), id, oids.count) { return r } }
        }
        return nil
    }
}
