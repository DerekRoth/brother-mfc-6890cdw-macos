// mfc6890d: makes a Brother MFC-6890CDW look like a driverless printer (IPP) and AirScan scanner
// to this Mac. Listens on loopback only and is advertised on this Mac only.
import Foundation

setvbuf(stdout, nil, _IOLBF, 0)
signal(SIGPIPE, SIG_IGN)
func log(_ s: String) { NSLog("%@", s) }

var port: UInt16 = 8289, scannerPort: UInt16 = 54921, fixedHost: String?, advertise = true, pollEvery = 30.0
/// Stable identity for this Mac's virtual device, derived from the hardware UUID (not the UUID itself).
let uuid: String = {
    var id = [UInt8](repeating: 0, count: 16), t = timespec(tv_sec: 5, tv_nsec: 0); gethostuuid(&id, &t)
    var h: (UInt64, UInt64) = (0xcbf29ce484222325, 0x84222325cbf29ce4)
    for b in id + Array("mfc6890d".utf8) { h.0 = (h.0 ^ UInt64(b)) &* 0x100000001b3; h.1 = (h.1 ^ h.0 >> 7 ^ UInt64(b)) &* 0x100000001b3 }
    var o = (0..<16).map { UInt8(truncatingIfNeeded: ($0 < 8 ? h.0 : h.1) >> UInt64(8 * ($0 % 8))) }
    o[6] = o[6] & 0x0f | 0x80; o[8] = o[8] & 0x3f | 0x80
    return UUID(uuid: (o[0],o[1],o[2],o[3],o[4],o[5],o[6],o[7],o[8],o[9],o[10],o[11],o[12],o[13],o[14],o[15])).uuidString.lowercased()
}()
var deviceName = "Brother MFC-6890CDW"
var args = Array(CommandLine.arguments.dropFirst())
while !args.isEmpty {
    let k = args.removeFirst()
    if k == "--no-advertise" { advertise = false; continue }
    if k == "--uri" {       // the address of the print queue, for the install script
        print("dnssd://\(deviceName.addingPercentEncoding(withAllowedCharacters: .alphanumerics.union(CharacterSet(charactersIn: "-"))) ?? "")._ipp._tcp.local./?uuid=\(uuid)"); exit(0)
    }
    guard !args.isEmpty else { print("usage: mfc6890d [--host printer] [--port n] [--printer-port n] [--scanner-port n] [--name s] [--poll seconds] [--no-advertise] [--uri]"); exit(2) }
    let v = args.removeFirst()
    switch k {
    case "--host": fixedHost = v
    case "--name": deviceName = v
    case "--poll": pollEvery = Double(v) ?? pollEvery
    case "--port": port = UInt16(v) ?? port
    case "--printer-port": printerPort = UInt16(v) ?? printerPort
    case "--scanner-port": scannerPort = UInt16(v) ?? scannerPort
    default: print("unknown option \(k)"); exit(2)
    }
}
if fixedHost == nil, let h = try? String(contentsOfFile: "/Library/Printers/MFC6890/host", encoding: .utf8) {
    let t = h.trimmingCharacters(in: .whitespacesAndNewlines); if !t.isEmpty { fixedHost = t }
}

var tmpl = Array("/tmp/mfc6890.XXXXXX".utf8CString)
guard mkdtemp(&tmpl) != nil else { log("cannot create spool folder"); exit(1) }
spool = String(cString: tmpl)
for sig in [SIGTERM, SIGINT] { signal(sig, SIG_IGN) }
let quits = [SIGTERM, SIGINT].map { s -> DispatchSourceSignal in
    let q = DispatchSource.makeSignalSource(signal: s, queue: .global())
    q.setEventHandler { try? FileManager.default.removeItem(atPath: spool); exit(0) }; q.resume(); return q
}

func listenLoopback(_ v6: Bool) -> Int32? {
    let fd = socket(v6 ? AF_INET6 : AF_INET, SOCK_STREAM, 0); var on: Int32 = 1
    setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &on, 4)
    var r: Int32
    if v6 {
        var a = sockaddr_in6(); a.sin6_family = UInt8(AF_INET6); a.sin6_len = UInt8(MemoryLayout<sockaddr_in6>.size); a.sin6_port = port.bigEndian; a.sin6_addr = in6addr_loopback
        r = withUnsafePointer(to: &a) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in6>.size)) } }
    } else {
        var a = sockaddr_in(); a.sin_family = UInt8(AF_INET); a.sin_len = UInt8(MemoryLayout<sockaddr_in>.size); a.sin_port = port.bigEndian; a.sin_addr.s_addr = UInt32(0x7f000001).bigEndian
        r = withUnsafePointer(to: &a) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) } }
    }
    guard r == 0, listen(fd, 32) == 0 else { close(fd); return nil }
    return fd
}
let fds = [false, true].compactMap(listenLoopback)
guard !fds.isEmpty else { log("cannot listen on port \(port)"); exit(1) }

var refs: [DNSServiceRef] = []
func register(_ type: String, _ kv: [String]) {
    var txt = Data(), ref: DNSServiceRef?
    for s in kv { txt.append(UInt8(s.utf8.count)); txt.append(contentsOf: s.utf8) }
    // Interface -1 is kDNSServiceInterfaceIndexLocalOnly: nothing is announced on the network.
    let e = txt.withUnsafeBytes { DNSServiceRegister(&ref, 0, UInt32.max, deviceName, type, nil, "localhost.", port.bigEndian, UInt16($0.count), $0.baseAddress, nil, nil) }
    if e == 0, let r = ref { refs.append(r) } else { log("Bonjour registration failed for \(type): \(e)") }
}
Device.shared.start(fixedHost)
Thread.detachNewThread(printWorker)
/// The printer and scanner are announced to this Mac only while the real device answers. macOS shows a Bonjour
/// printer as offline when its announcement is gone, so this is what makes the queue go offline and come back.
func followPresence() {
    var misses = 0
    while true {
        if Device.shared.reachable() {
            misses = 0
            if refs.isEmpty { announce(); log("printer is reachable") }
        } else {
            misses += 1
            if misses >= 2, !refs.isEmpty { refs.forEach { DNSServiceRefDeallocate($0) }; refs = []; log("printer is off or not reachable") }
        }
        Thread.sleep(forTimeInterval: misses == 0 ? pollEvery : min(pollEvery, 5))
    }
}
func announce() {
    register("_ipp._tcp,_universal", ["txtvers=1", "qtotal=1", "rp=ipp/print", "ty=\(deviceName)", "product=(\(deviceName))", "note=", "usb_MFG=Brother", "usb_MDL=MFC-6890CDW", "pdl=\(formats.joined(separator: ","))", "URF=\(urf.joined(separator: ","))", "Color=T", "Duplex=T", "Scan=T", "PaperMax=tabloid-A3", "kind=document,envelope,photo", "UUID=\(uuid)"])
    register("_uscan._tcp", ["txtvers=1", "ty=\(deviceName)", "note=", "rs=eSCL", "vers=2.63", "pdl=image/jpeg", "cs=color,grayscale", "is=platen,adf", "duplex=F", "UUID=\(uuid)", "mdl=MFC-6890CDW", "mfg=Brother"])
}
if advertise { Thread.detachNewThread(followPresence) }
log("ready on localhost:\(port)" + (fixedHost.map { ", printer at \($0)" } ?? ", looking for the printer"))
for fd in fds {
    Thread.detachNewThread {
        while true {
            let c = accept(fd, nil, nil); guard c >= 0 else { usleep(100_000); continue }
            let s = Sock(c)
            Thread.detachNewThread {
                guard let r = Request(s) else { return }
                guard r.isLocal else { return r.reply("403 Forbidden") }
                if r.path.hasPrefix("/ipp/print") { servePrint(r) } else if r.path.hasPrefix("/eSCL/") { serveScan(r) } else if let n = [48, 128, 512].first(where: { r.path == "/icon-\($0).png" }), let d = icon(n) { r.reply("200 OK", "image/png", d) } else { r.reply("404 Not Found") }
            }
        }
    }
}
while true { sleep(3600) }
