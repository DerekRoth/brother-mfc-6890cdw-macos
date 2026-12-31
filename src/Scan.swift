// AirScan (eSCL) front end for Brother's scan protocol. See docs/PROTOCOL.md.
import Foundation
import ImageIO
import CoreGraphics

// MARK: scanner
func command(_ letter: String, _ lines: [String]) -> Data {
    var d = Data([0x1b]); d.append((([letter] + lines).joined(separator: "\n") + "\n").data(using: .ascii)!); d.append(0x80); return d
}
struct Limits { var source = 2, width = 3424, height = 5064 }   // source: 2 = flatbed

func openScanner() -> Sock? {
    guard let s = Device.shared.host.flatMap({ Sock.connect($0, scannerPort) }), let hi = s.read(5), hi.starts(with: "+OK 200".utf8) else { return nil }
    return s
}
func queryLimits(_ s: Sock, _ dpi: Int) -> Limits? {
    guard s.write(command("I", ["R=\(dpi),\(dpi)", "M=CGRAY"])) else { return nil }
    var d = Data(); let end = Date() + 5
    while Date() < end {                                        // reply: LE16 length, then comma-separated text
        guard let r = s.read(1) else { continue }
        if r.isEmpty { return nil }
        d.append(r)
        if d.count >= 2, d.count >= 2 + Int(d[0]) + (Int(d[1]) << 8) { break }
    }
    let f = String(decoding: d.dropFirst(2), as: UTF8.self).split(separator: ",").compactMap { Int($0.filter(\.isNumber)) }
    guard f.count >= 7 else { return nil }
    return Limits(source: f[2], width: f[4], height: f[6])
}

final class Job {
    let id = UUID().uuidString.lowercased(), created = Date()
    var dpi = 300, gray = false, feeder = false
    var x = 0, y = 0, w = 2480, h = 3508                       // 1/300 inch
    var sock: Sock?, buf = Data(), pages = 0, finished = false, cancelled = false, state = "Processing"
    let lock = NSLock()

    func start() -> Bool {
        guard let s = openScanner(), let lim = queryLimits(s, dpi) else { return false }
        func px(_ v: Int) -> Int { v * dpi / 300 }
        let x0 = min(px(x) & ~7, lim.width - 16), y0 = min(px(y), lim.height - 16)
        let x1 = min(x0 + (px(w) + 7) & ~7, lim.width & ~7), y1 = min(y0 + px(h), lim.height)
        guard x1 > x0, y1 > y0 else { return false }
        log("job \(id.prefix(8)): \(dpi) dpi \(gray ? "gray" : "colour") area \(x0),\(y0),\(x1),\(y1) source \(lim.source)")
        sock = s
        return s.write(command("X", ["R=\(dpi),\(dpi)", "M=CGRAY", "C=JPEG", "J=MID", "B=50", "N=50", "A=\(x0),\(y0),\(x1),\(y1)"]))
    }
    /// Delivers one page through `out`; false if there is no page left or the scan failed.
    func page(_ out: (Data) -> Bool) -> Bool {
        lock.lock(); defer { lock.unlock() }
        guard let s = sock, !finished else { return false }
        if pages > 0 { guard s.write(command("X", [])) else { finish("Aborted"); return false } }
        var got = 0, tail = Data(), idle = 0.0, ok = true
        while !cancelled {
            // Records: type byte < 0x80, LE16 length, payload. Bytes >= 0x80 are status codes.
            while let t = buf.first {
                if t >= 0x80 {
                    buf = Data(buf.dropFirst())
                    if got > 0 { pages += 1 }
                    switch t {
                    case 0x80: finish("Completed")
                    case 0x81, 0x84: break                      // another page is waiting
                    default: log(String(format: "scanner status 0x%02x", t)); finish(got > 0 ? "Completed" : "Aborted")
                    }
                    return got > 0 && ok
                }
                if t == 0 { buf = Data(buf.dropFirst()); continue }
                guard buf.count >= 3 else { break }
                let n = Int(buf[1]) | Int(buf[2]) << 8
                guard buf.count >= 3 + n else { break }
                let p = Data(buf[3..<(3 + n)]); buf = Data(buf.dropFirst(3 + n))
                got += n; tail = (tail + p).suffix(2)
                if ok { ok = out(p) }
                if !ok { cancel(); break }
            }
            if !ok { break }
            guard let r = s.read(0.5) else {
                idle += 0.5
                let done = got > 0 && tail.elementsEqual([0xff, 0xd9])
                if done && idle >= 5 { pages += 1; finish("Completed"); return true }
                if idle >= 60 { log("scanner timed out"); break }
                continue
            }
            if r.isEmpty { break }
            idle = 0; buf.append(r)
        }
        let whole = got > 0 && tail.elementsEqual([0xff, 0xd9])
        if whole { pages += 1 }
        finish(cancelled ? "Canceled" : whole ? "Completed" : "Aborted"); return whole && ok
    }
    func finish(_ s: String) { if !finished { finished = true; state = s; sock = nil; log("job \(id.prefix(8)): \(s), \(pages) page(s)") } }
    func cancel() { if !finished { cancelled = true; sock?.write(Data([0x1b, 0x52])) } }   // ESC R
}

func toGray(_ jpeg: Data, _ dpi: Int) -> Data? {
    guard let src = CGImageSourceCreateWithData(jpeg as CFData, nil), let img = CGImageSourceCreateImageAtIndex(src, 0, nil),
          let ctx = CGContext(data: nil, width: img.width, height: img.height, bitsPerComponent: 8, bytesPerRow: img.width,
                              space: CGColorSpace(name: CGColorSpace.genericGrayGamma2_2)!, bitmapInfo: 0) else { return nil }
    ctx.draw(img, in: CGRect(x: 0, y: 0, width: img.width, height: img.height))
    let out = NSMutableData()
    guard let px = ctx.data, let j = jpg_begin(Int32(img.width), Int32(img.height), Int32(dpi), 1, 90, { c, p, n in
        Unmanaged<NSMutableData>.fromOpaque(c!).takeUnretainedValue().append(p!, length: n)
    }, Unmanaged.passUnretained(out).toOpaque()) else { return nil }
    for y in 0..<img.height { jpg_row(j, px.assumingMemoryBound(to: UInt8.self) + y * ctx.bytesPerRow) }
    jpg_end(j)
    return out as Data
}

// MARK: eSCL
let ns = "xmlns:scan=\"http://schemas.hp.com/imaging/escl/2011/05/03\" xmlns:pwg=\"http://www.pwg.org/schemas/2010/12/sm\""
let head = "<?xml version=\"1.0\" encoding=\"UTF-8\"?>\n"
let resolutions = [100, 150, 200, 300, 400, 600, 1200]
func inputCaps(_ tag: String, _ w: Int, _ h: Int) -> String {
    let r = resolutions.map { "<scan:DiscreteResolution><scan:XResolution>\($0)</scan:XResolution><scan:YResolution>\($0)</scan:YResolution></scan:DiscreteResolution>" }.joined()
    return "<scan:\(tag)><scan:MinWidth>48</scan:MinWidth><scan:MaxWidth>\(w)</scan:MaxWidth><scan:MinHeight>48</scan:MinHeight><scan:MaxHeight>\(h)</scan:MaxHeight><scan:MaxScanRegions>1</scan:MaxScanRegions><scan:SettingProfiles><scan:SettingProfile><scan:ColorModes><scan:ColorMode>RGB24</scan:ColorMode><scan:ColorMode>Grayscale8</scan:ColorMode></scan:ColorModes><scan:DocumentFormats><pwg:DocumentFormat>image/jpeg</pwg:DocumentFormat><scan:DocumentFormatExt>image/jpeg</scan:DocumentFormatExt></scan:DocumentFormats><scan:SupportedResolutions><scan:DiscreteResolutions>\(r)</scan:DiscreteResolutions></scan:SupportedResolutions><scan:ColorSpaces><scan:ColorSpace>sRGB</scan:ColorSpace></scan:ColorSpaces></scan:SettingProfile></scan:SettingProfiles><scan:SupportedIntents><scan:Intent>Document</scan:Intent><scan:Intent>Photo</scan:Intent><scan:Intent>Preview</scan:Intent><scan:Intent>TextAndGraphic</scan:Intent></scan:SupportedIntents><scan:MaxOpticalXResolution>1200</scan:MaxOpticalXResolution><scan:MaxOpticalYResolution>1200</scan:MaxOpticalYResolution></scan:\(tag)>"
}
let capabilities = head + "<scan:ScannerCapabilities \(ns)><pwg:Version>2.63</pwg:Version><pwg:MakeAndModel>\(deviceName)</pwg:MakeAndModel><pwg:SerialNumber>\(uuid.suffix(12).uppercased())</pwg:SerialNumber><scan:UUID>\(uuid)</scan:UUID><scan:Platen>\(inputCaps("PlatenInputCaps", 3424, 5064))</scan:Platen><scan:Adf>\(inputCaps("AdfSimplexInputCaps", 3424, 5064))<scan:FeederCapacity>50</scan:FeederCapacity><scan:AdfOptions><scan:AdfOption>DetectPaperLoaded</scan:AdfOption></scan:AdfOptions></scan:Adf></scan:ScannerCapabilities>"

let glock = NSLock()
var jobs: [Job] = [], cachedSource = 2, cachedAt = Date.distantPast
func active() -> Job? { jobs.last { !$0.finished } }

func statusXML() -> String {
    glock.lock(); defer { glock.unlock() }
    if active() == nil, Date().timeIntervalSince(cachedAt) > 3 {
        if let s = openScanner(), let l = queryLimits(s, 300) {
            if l.source != cachedSource { log("scanner source code now \(l.source)") }
            cachedSource = l.source
        }
        cachedAt = Date()
    }
    let j = jobs.suffix(5).reversed().map { "<scan:JobInfo><pwg:JobUri>/eSCL/ScanJobs/\($0.id)</pwg:JobUri><pwg:JobUuid>\($0.id)</pwg:JobUuid><scan:Age>\(Int(Date().timeIntervalSince($0.created)))</scan:Age><pwg:ImagesCompleted>\($0.pages)</pwg:ImagesCompleted><pwg:ImagesToTransfer>\($0.finished ? 0 : 1)</pwg:ImagesToTransfer><pwg:JobState>\($0.state)</pwg:JobState></scan:JobInfo>" }.joined()
    return head + "<scan:ScannerStatus \(ns)><pwg:Version>2.63</pwg:Version><pwg:State>\(active() == nil ? "Idle" : "Processing")</pwg:State><scan:AdfState>\(cachedSource == 1 ? "ScannerAdfLoaded" : "ScannerAdfEmpty")</scan:AdfState><scan:Jobs>\(j)</scan:Jobs></scan:ScannerStatus>"
}
func field(_ xml: String, _ tag: String) -> String? {
    guard let r = xml.range(of: "<(?:[A-Za-z0-9]+:)?\(tag)(?:\\s[^>]*)?>\\s*([^<]*?)\\s*<", options: .regularExpression) else { return nil }
    let s = xml[r]; return s[s.index(after: s.firstIndex(of: ">")!)...].dropLast().trimmingCharacters(in: .whitespacesAndNewlines)
}
func makeJob(_ xml: String) -> Job? {
    let j = Job()
    func n(_ t: String) -> Int? { field(xml, t).flatMap { Int($0) } }
    let want = n("XResolution") ?? 300
    j.dpi = resolutions.min { abs($0 - want) < abs($1 - want) }!
    j.gray = field(xml, "ColorMode").map { $0 != "RGB24" && $0 != "RGB48" } ?? false
    j.feeder = field(xml, "InputSource") == "Feeder"
    j.x = max(0, min(3400, n("XOffset") ?? 0)); j.y = max(0, min(5000, n("YOffset") ?? 0))
    j.w = max(16, min(3424, n("Width") ?? 2480)); j.h = max(16, min(5064, n("Height") ?? 3508))
    return j
}

func serveScan(_ r: Request) {
    let path = r.path, parts = path.split(separator: "/").map(String.init)
    switch (r.method, parts.count > 1 ? parts[1] : "") {
    case ("GET", "ScannerCapabilities"): r.reply("200 OK", xml: capabilities)
    case ("GET", "ScannerStatus"): r.reply("200 OK", xml: statusXML())
    case ("POST", "ScanJobs"):
        guard let j = r.smallBody().flatMap({ makeJob(String(decoding: $0, as: UTF8.self)) }) else { return r.reply("400 Bad Request") }
        glock.lock(); defer { glock.unlock() }
        if let a = active() {
            guard Date().timeIntervalSince(a.created) > 5, a.lock.try() else { return r.reply("503 Service Unavailable", "text/xml", Data(), "Retry-After: 5\r\n") }
            a.cancel(); a.finish("Aborted"); a.lock.unlock()   // abandoned by its client
        }
        guard j.start() else { log("cannot start scan"); return r.reply("503 Service Unavailable", "text/xml", Data(), "Retry-After: 5\r\n") }
        jobs.append(j); if jobs.count > 20 { jobs.removeFirst() }
        r.reply("201 Created", "text/xml", Data(), "Location: http://\(r.headers["host"] ?? "localhost:\(port)")/eSCL/ScanJobs/\(j.id)\r\n")
    case ("GET", "ScanJobs") where parts.count == 4 && parts[3] == "NextDocument":
        glock.lock(); let j = jobs.first { $0.id == parts[2] }; glock.unlock()
        guard let j else { return r.reply("404 Not Found") }
        var started = false, whole = Data()
        func chunk(_ p: Data) -> Bool {
            if !started {
                started = true
                r.sock.write(Data("HTTP/1.1 200 OK\r\nServer: mfc6890d\r\nContent-Type: image/jpeg\r\nContent-Location: \(path)\r\nTransfer-Encoding: chunked\r\nConnection: close\r\n\r\n".utf8))
            }
            return p.isEmpty || r.sock.write(Data((String(p.count, radix: 16) + "\r\n").utf8) + p + Data("\r\n".utf8))
        }
        let ok = j.page { p in if j.gray { whole.append(p); return true }; return chunk(p) }
        if ok, j.gray { if let g = toGray(whole, j.dpi) { _ = chunk(g) } else { return r.reply("500 Internal Server Error") } }
        if ok { r.sock.write(Data("0\r\n\r\n".utf8)) } else if !started { r.reply("404 Not Found") }   // a cut-off stream signals failure
    case ("DELETE", "ScanJobs") where parts.count == 3:
        glock.lock(); let j = jobs.first { $0.id == parts[2] }; glock.unlock()
        guard let j else { return r.reply("404 Not Found") }
        j.cancel(); if j.lock.try() { j.finish("Canceled"); j.lock.unlock() }
        r.reply("200 OK")
    default: r.reply("404 Not Found")
    }
}
