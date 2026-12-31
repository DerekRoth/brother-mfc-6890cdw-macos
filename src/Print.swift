// Driverless (IPP Everywhere / AirPrint-style) printer in front of Brother's page format.
import Foundation
import ImageIO
import CoreGraphics

var printerPort: UInt16 = 9100

// MARK: jobs
final class PrintJob {
    let id: Int32, uuid = UUID().uuidString.lowercased(), name: String, user: String, created = Date()
    var format: String
    var processing: Date?, completed: Date?, state = IPP_JSTATE_PENDING, reason = "none"
    var file: String?, sheets: Int32 = 0, cancelled = false, open: Bool, bytes = 0
    var paper = papers[0], borderless = false, copies = 1
    var opt = hbp_options()
    init(_ id: Int32, _ name: String, _ user: String, _ format: String, open: Bool) { self.id = id; self.name = name; self.user = user; self.format = format; self.open = open }
    var done: Bool { state.rawValue >= IPP_JSTATE_CANCELED.rawValue }
}
let plock = NSCondition()                       // guards everything below
var printJobs: [PrintJob] = [], nextJob: Int32 = 1, spool = ""

func setState(_ j: PrintJob, _ s: ipp_jstate_t, _ r: String) {
    j.state = s; j.reason = r
    if j.done { j.completed = Date(); if let f = j.file { unlink(f); j.file = nil }; log("print job \(j.id): \(r), \(j.sheets) page(s)") }
}

/// Connection to the printer that waits as long as the printer needs (paper out, drying, ...) but can be stopped.
final class PrinterLink {
    let s: Sock, job: PrintJob; var ok = true
    init(_ s: Sock, _ j: PrintJob) { self.s = s; job = j; _ = fcntl(s.fd, F_SETFL, O_NONBLOCK) }
    func send(_ p: UnsafePointer<UInt8>, _ n: Int) {
        var o = 0, stopAt: Date?
        while o < n, ok {
            let k = Darwin.send(s.fd, p + o, n - o, 0)
            if k > 0 { o += k; continue }
            guard k < 0, errno == EAGAIN || errno == EINTR else { ok = false; return }
            var pf = pollfd(fd: s.fd, events: Int16(POLLOUT), revents: 0); _ = poll(&pf, 1, 1000)
            // After a cancel, give the page being printed time to finish so the printer is not left waiting for data.
            if job.cancelled { if stopAt == nil { stopAt = Date() + 120 }; if Date() > stopAt! { ok = false } }
        }
    }
}

enum PrintError: Error { case unsupported(String), offline, lost }

/// One page of 8-bit gray or RGB rows, read in order.
typealias PageSource = (width: Int, height: Int, channels: Int, row: (UnsafeMutablePointer<UInt8>) -> Bool)

func printPage(_ h: OpaquePointer, _ j: PrintJob, _ src: PageSource) throws {
    let p = j.paper, dw = j.borderless ? p.bw : p.pw, dh = j.borderless ? p.bh : p.ph
    guard hbp_page(h, Int32(dw), Int32(dh)) == 0 else { throw PrintError.unsupported("page size") }
    let sw = src.width, sh = src.height, ch = src.channels
    let line = UnsafeMutablePointer<UInt8>.allocate(capacity: sw * ch + 8), out = UnsafeMutablePointer<UInt8>.allocate(capacity: dw * 3)
    var prev = [UInt8](repeating: 255, count: dw * 3), cur = prev
    defer { line.deallocate(); out.deallocate() }
    memset(out, 255, dw * 3)
    var have = -1, good = true
    func advance(to y: Int) { while have < y, good { good = src.row(line) && !j.cancelled; have += 1 } }
    if j.borderless {
        // Enlarge slightly past the paper edge, bilinear in both directions.
        let xs = (0..<dw).map { x -> (Int, Int) in let f = max(0, (Double(x) + 0.5) * Double(sw) / Double(dw) - 0.5), i = min(Int(f), sw - 1); return (i, Int((f - Double(i)) * 256)) }
        func load(_ y: Int) {
            advance(to: y); guard good else { return }
            swap(&prev, &cur)
            for x in 0..<dw { let (i, f) = xs[x], k = min(i + 1, sw - 1); for c in 0..<3 { let q = ch == 3 ? c : 0; cur[x*3+c] = UInt8((Int(line[i*ch+q]) * (256 - f) + Int(line[k*ch+q]) * f) >> 8) } }
        }
        load(0); prev = cur; var top = 0
        for y in 0..<dh where good {
            let f = max(0, (Double(y) + 0.5) * Double(sh) / Double(dh) - 0.5), i = min(Int(f), sh - 1), w = Int((f - Double(i)) * 256), need = min(i + 1, sh - 1)
            while top < need, good { top += 1; load(top) }
            guard good else { break }
            let a = top == i ? cur : prev; for x in 0..<(dw * 3) { out[x] = UInt8((Int(a[x]) * (256 - w) + Int(cur[x]) * w) >> 8) }
            hbp_row(h, out)
        }
    } else {
        // The incoming page is the whole sheet; the printer wants the printable part.
        let left = (sw - dw) / 2, top = p.key.hasPrefix("Env") ? 283 : (sh - dh) / 2
        let a = max(0, -left), b = min(dw, sw - left)
        for y in 0..<dh where good {
            let sy = y + top
            if sy < 0 || sy >= sh { memset(out, 255, dw * 3) } else {
                advance(to: sy); guard good else { break }
                if b > a { if ch == 3 { memcpy(out + a*3, line + (a + left)*3, (b - a)*3) } else { for x in a..<b { memset(out + x*3, Int32(line[x + left]), 3) } } }
            }
            hbp_row(h, out)
        }
    }
    if !good { memset(out, 255, dw * 3); for _ in 0..<dh { hbp_row(h, out) } }   // finish the page blank; extra rows are ignored
    else if have < sh - 1 { advance(to: sh - 1) }
    guard hbp_end_page(h) == 0 else { throw PrintError.unsupported("page") }
    if !good && !j.cancelled { throw PrintError.unsupported("damaged page data") }
}

func jpegPage(_ file: String, _ j: PrintJob) -> PageSource? {
    guard let s = CGImageSourceCreateWithURL(URL(fileURLWithPath: file) as CFURL, nil),
          let im = CGImageSourceCreateThumbnailAtIndex(s, 0, [kCGImageSourceCreateThumbnailFromImageAlways: true, kCGImageSourceCreateThumbnailWithTransform: true, kCGImageSourceThumbnailMaxPixelSize: 10000] as CFDictionary) else { return nil }
    let W = j.paper.w * 600 / 2540, H = j.paper.h * 600 / 2540
    guard let c = CGContext(data: nil, width: W, height: H, bitsPerComponent: 8, bytesPerRow: W * 4, space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else { return nil }
    c.setFillColor(gray: 1, alpha: 1); c.fill(CGRect(x: 0, y: 0, width: W, height: H)); c.interpolationQuality = .high
    let turn = (im.width > im.height) != (W > H), iw = Double(turn ? im.height : im.width), ih = Double(turn ? im.width : im.height)
    let m = j.borderless ? 0.0 : 80, fx = (Double(W) - 2*m) / iw, fy = (Double(H) - 2*m) / ih, f = j.borderless ? max(fx, fy) : min(fx, fy)
    c.translateBy(x: Double(W) / 2, y: Double(H) / 2); if turn { c.rotate(by: .pi / 2) }
    let w = Double(im.width) * f, h = Double(im.height) * f
    c.draw(im, in: CGRect(x: -w/2, y: -h/2, width: w, height: h))
    guard let d = c.data?.assumingMemoryBound(to: UInt8.self) else { return nil }
    var y = 0
    return (W, H, 3, { out in _ = c; guard y < H else { return false }; let r = d + y * W * 4; for x in 0..<W { out[x*3] = r[x*4]; out[x*3+1] = r[x*4+1]; out[x*3+2] = r[x*4+2] }; y += 1; return true })
}

func runJob(_ j: PrintJob) throws {
    guard let file = j.file else { throw PrintError.unsupported("document") }
    var s: Sock?
    while s == nil {                             // wait for the printer to be switched on
        if j.cancelled { return }
        s = Device.shared.host.flatMap { Sock.connect($0, printerPort) }
        if s == nil { plock.lock(); j.reason = "job-printing"; offline = true; plock.unlock(); sleep(3) }
    }
    plock.lock(); offline = false; plock.unlock()
    let link = PrinterLink(s!, j); var h: OpaquePointer?
    defer { withExtendedLifetime(link) {} }
    func begin(_ single: Bool) throws {
        guard h == nil else { return }
        var o = j.opt; o.borderless = j.borderless ? 1 : 0; if single { o.duplex = 0 }
        h = j.paper.key.withCString { k in o.size = k; return hbp_open(&o, { ctx, p, n in Unmanaged<PrinterLink>.fromOpaque(ctx!).takeUnretainedValue().send(p!, n) }, Unmanaged.passUnretained(link).toOpaque()) }
        if h == nil { throw PrintError.unsupported("option combination") }
        duplex = o.duplex != 0
    }
    var duplex = false, n = 0
    func page(_ p: PageSource) throws {
        try printPage(h!, j, p); n += 1
        guard link.ok else { throw PrintError.lost }
        if !j.cancelled { plock.lock(); j.sheets += 1; plock.unlock() }
    }
    func pad() throws { if duplex, n % 2 == 1 { let c = j.cancelled; j.cancelled = false; defer { j.cancelled = c || j.cancelled }; try printPage(h!, j, (16, 16, 1, { $0.update(repeating: 255, count: 16); return true })); n += 1 } }
    defer { if let h { hbp_close(h) }; shutdown(link.s.fd, SHUT_WR) }
    for _ in 0..<j.copies where !j.cancelled {
        if j.format == "image/jpeg" {
            guard let p = jpegPage(file, j) else { throw PrintError.unsupported("JPEG file") }
            try begin(j.copies == 1); try page(p)
        } else {
            let fd = open(file, O_RDONLY); guard fd >= 0 else { throw PrintError.unsupported("document") }; defer { close(fd) }
            guard let r = cupsRasterOpen(fd, CUPS_RASTER_READ) else { throw PrintError.unsupported("raster data") }; defer { cupsRasterClose(r) }
            var hd = cups_page_header2_t(), any = false
            while !j.cancelled, cupsRasterReadHeader2(r, &hd) != 0 {
                any = true
                let ch = Int(hd.cupsBitsPerPixel) / 8, w = Int(hd.cupsWidth), ht = Int(hd.cupsHeight), bpl = Int(hd.cupsBytesPerLine)
                guard hd.cupsBitsPerColor == 8, ch == 1 || ch == 3, hd.HWResolution.0 == 600, hd.HWResolution.1 == 600, w > 0, w <= 9000, ht > 0, ht <= 13000, bpl == w * ch else { throw PrintError.unsupported("raster format \(w)x\(ht), \(hd.cupsBitsPerPixel) bits, \(hd.HWResolution.0) dpi") }
                let black = ch == 1 && hd.cupsColorSpace == CUPS_CSPACE_K
                try begin(hd.cupsInteger.0 == 1 && j.copies == 1)
                try page((w, ht, ch, { p in guard cupsRasterReadPixels(r, p, UInt32(bpl)) == UInt32(bpl) else { return false }; if black { for x in 0..<w { p[x] = 255 - p[x] } }; return true }))
            }
            if !any, !j.cancelled { throw PrintError.unsupported("empty or damaged raster data") }
        }
        try pad()
    }
    if h != nil { try pad() }
    if let q = h { hbp_close(q); h = nil }
    guard link.ok else { throw PrintError.lost }
    shutdown(link.s.fd, SHUT_WR)
    // Closing with undelivered data can cut the page off, so wait until the printer has taken everything.
    // It can pause for minutes, for example while the first side of a sheet dries.
    var stopAt: Date?, junk = [UInt8](repeating: 0, count: 4096)
    while true {
        var left: Int32 = 0, size = socklen_t(4), err: Int32 = 0, size2 = socklen_t(4)
        guard getsockopt(link.s.fd, SOL_SOCKET, SO_NWRITE, &left, &size) == 0, left > 0 else { break }
        if getsockopt(link.s.fd, SOL_SOCKET, SO_ERROR, &err, &size2) != 0 || err != 0 { throw PrintError.lost }
        while recv(link.s.fd, &junk, junk.count, 0) > 0 {}
        if j.cancelled { if stopAt == nil { stopAt = Date() + 120 }; if Date() > stopAt! { break } }
        usleep(200_000)
    }
    // Stay "processing" until the printer has put the pages out.
    let end = Date() + 600; var quiet = 0; sleep(2)
    while quiet < 2, Date() < end, !j.cancelled { let st = Device.shared.status(maxAge: 1); if !st.online { break }; quiet = st.busy || !st.reasons.filter({ $0.hasSuffix("error") }).isEmpty ? 0 : quiet + 1; sleep(2) }
}
var offline = false

func printWorker() {
    while true {
        plock.lock()
        var next: PrintJob?
        while true { next = printJobs.first { $0.state == IPP_JSTATE_PENDING && !$0.open }; if next != nil { break }; plock.wait() }
        let j = next!; setState(j, IPP_JSTATE_PROCESSING, "job-printing"); j.processing = Date(); plock.unlock()
        var end = (IPP_JSTATE_COMPLETED, "job-completed-successfully")
        do { try runJob(j) } catch PrintError.unsupported(let m) { log("print job \(j.id): \(m)"); end = (IPP_JSTATE_ABORTED, "document-format-error") } catch { log("print job \(j.id): connection to the printer was lost"); end = (IPP_JSTATE_ABORTED, "aborted-by-system") }
        plock.lock(); setState(j, j.cancelled ? IPP_JSTATE_CANCELED : end.0, j.cancelled ? "job-canceled-by-user" : end.1); plock.broadcast(); plock.unlock()
    }
}

// MARK: IPP helpers
typealias IPP = OpaquePointer
let PRN = IPP_TAG_PRINTER, OPG = IPP_TAG_OPERATION, JOB = IPP_TAG_JOB
func strs(_ m: IPP, _ g: ipp_tag_t, _ t: ipp_tag_t, _ n: String, _ v: [String]) {
    guard let f = v.first else { return }
    var a = ippAddString(m, g, t, n, nil, f); for (i, s) in v.enumerated().dropFirst() { ippSetString(m, &a, Int32(i), s) }
}
func kw(_ m: IPP, _ n: String, _ v: String..., g: ipp_tag_t = PRN) { strs(m, g, IPP_TAG_KEYWORD, n, v) }
func ints(_ m: IPP, _ n: String, _ v: [Int], _ t: ipp_tag_t = IPP_TAG_INTEGER, g: ipp_tag_t = PRN) {
    var a = ippAddInteger(m, g, t, n, Int32(v[0])); for (i, x) in v.enumerated().dropFirst() { ippSetInteger(m, &a, Int32(i), Int32(x)) }
}
func text(_ m: IPP, _ n: String, _ v: String) { ippAddString(m, PRN, IPP_TAG_TEXT, n, nil, v) }
func cols(_ m: IPP, _ n: String, _ v: [IPP]) {
    guard !v.isEmpty else { return }
    var a = ippAddCollection(m, PRN, n, v[0]); for (i, c) in v.enumerated().dropFirst() { ippSetCollection(m, &a, Int32(i), c) }; v.forEach { ippDelete($0) }
}
func values(_ a: OpaquePointer?) -> [String] { guard let a else { return [] }; return (0..<ippGetCount(a)).compactMap { ippGetString(a, $0, nil).map { String(cString: $0) } } }
func str(_ m: IPP, _ n: String) -> String? { values(ippFindAttribute(m, n, IPP_TAG_ZERO)).first }
func int(_ m: IPP, _ n: String) -> Int? { ippFindAttribute(m, n, IPP_TAG_ZERO).flatMap { a in [IPP_TAG_INTEGER, IPP_TAG_ENUM].contains(ippGetValueTag(a)) ? Int(ippGetInteger(a, 0)) : nil } }

let mediaTypes: [(String, Int32)] = [("stationery", HBP_PLAIN), ("stationery-inkjet", HBP_INKJET), ("photographic-glossy", HBP_BP71), ("photographic-high-gloss", HBP_BP61), ("photographic", HBP_GLOSSY)].map { ($0.0, Int32($0.1)) }
let sources = ["auto", "main", "alternate"]
func margins(_ p: Paper, _ b: Bool) -> (t: Int, b: Int, side: Int) { b ? (0, 0, 0) : p.key.hasPrefix("Env") ? (1200, 2404, 318) : (318, 318, 318) }
func mediaCol(_ p: Paper, _ b: Bool, source: String? = nil, type: String? = nil) -> IPP {
    let c = ippNew()!, s = ippNew()!, g = IPP_TAG_ZERO, m = margins(p, b)
    ippAddInteger(s, g, IPP_TAG_INTEGER, "x-dimension", Int32(p.w)); ippAddInteger(s, g, IPP_TAG_INTEGER, "y-dimension", Int32(p.h))
    ippAddString(c, g, IPP_TAG_KEYWORD, "media-key", nil, p.pwg + (b ? "_borderless" : "") + (source.map { "_" + $0 } ?? "") + (type.map { "_" + $0 } ?? ""))
    ippAddCollection(c, g, "media-size", s); ippDelete(s)
    ippAddString(c, g, IPP_TAG_KEYWORD, "media-size-name", nil, p.pwg)
    for (n, v) in [("media-bottom-margin", m.b), ("media-left-margin", m.side), ("media-right-margin", m.side), ("media-top-margin", m.t)] { ippAddInteger(c, g, IPP_TAG_INTEGER, n, Int32(v)) }
    if let s = source { ippAddString(c, g, IPP_TAG_KEYWORD, "media-source", nil, s) }
    if let t = type { ippAddString(c, g, IPP_TAG_KEYWORD, "media-type", nil, t) }
    return c
}
let started = Date()
func upTime(_ d: Date = Date()) -> Int { max(1, Int(d.timeIntervalSince(started)) + 1) }
let opsSupported = [IPP_OP_PRINT_JOB, IPP_OP_VALIDATE_JOB, IPP_OP_CREATE_JOB, IPP_OP_SEND_DOCUMENT, IPP_OP_CANCEL_JOB, IPP_OP_GET_JOB_ATTRIBUTES, IPP_OP_GET_JOBS, IPP_OP_GET_PRINTER_ATTRIBUTES, IPP_OP_CANCEL_MY_JOBS, IPP_OP_CLOSE_JOB, IPP_OP_IDENTIFY_PRINTER]
let formats = ["application/octet-stream", "image/urf", "image/pwg-raster", "image/jpeg"]
let urf = ["V1.4", "CP99", "W8", "SRGB24", "RS600", "DM1", "PQ4-5", "OB9", "OFU0", "IS1-20-21", "MT1-8-11", "FN3"]
let deviceID = "MFG:Brother;MDL:MFC-6890CDW;CMD:URF,PWGRaster,JPEG;"
let uri = "ipp://localhost:\(port)/ipp/print"
let jobAttrs = ["copies", "job-name", "media", "media-col", "orientation-requested", "output-bin", "print-color-mode", "print-content-optimize", "print-quality", "printer-resolution", "sides", "ipp-attribute-fidelity", "job-priority", "document-name", "print-rendering-intent", "print-scaling", "finishings", "multiple-document-handling"]

func printerAttributes() -> IPP {
    let m = ippNew()!, st = Device.shared.status()
    plock.lock(); let queued = printJobs.filter { !$0.done }, busy = queued.contains { $0.state == IPP_JSTATE_PROCESSING }, off = offline; plock.unlock()
    ippAddString(m, PRN, IPP_TAG_CHARSET, "charset-configured", nil, "utf-8"); ippAddString(m, PRN, IPP_TAG_CHARSET, "charset-supported", nil, "utf-8")
    kw(m, "compression-supported", "none"); kw(m, "ipp-versions-supported", "1.1", "2.0"); kw(m, "ipp-features-supported", "ipp-everywhere")
    ippAddString(m, PRN, IPP_TAG_LANGUAGE, "generated-natural-language-supported", nil, "en"); ippAddString(m, PRN, IPP_TAG_LANGUAGE, "natural-language-configured", nil, "en")
    ippAddInteger(m, PRN, IPP_TAG_INTEGER, "copies-default", 1); ippAddRange(m, PRN, "copies-supported", 1, 99)
    ippAddString(m, PRN, IPP_TAG_MIMETYPE, "document-format-default", nil, formats[0]); strs(m, PRN, IPP_TAG_MIMETYPE, "document-format-supported", formats)
    ints(m, "finishings-default", [3], IPP_TAG_ENUM); ints(m, "finishings-supported", [3], IPP_TAG_ENUM)
    ippAddRange(m, PRN, "job-k-octets-supported", 0, 4 << 20 - 1)
    strs(m, PRN, IPP_TAG_KEYWORD, "job-creation-attributes-supported", jobAttrs); ippAddBoolean(m, PRN, "job-ids-supported", 1)
    ints(m, "job-priority-default", [50]); ints(m, "job-priority-supported", [1])
    kw(m, "media-default", papers[0].pwg); strs(m, PRN, IPP_TAG_KEYWORD, "media-supported", papers.map(\.pwg)); kw(m, "media-ready", papers[0].pwg)
    kw(m, "media-col-supported", "media-bottom-margin", "media-left-margin", "media-right-margin", "media-top-margin", "media-size", "media-size-name", "media-source", "media-type")
    let all = papers.flatMap { p in p.bw > 0 ? [(p, false), (p, true)] : [(p, false)] }
    cols(m, "media-col-default", [mediaCol(papers[0], false, source: "auto", type: "stationery")]); cols(m, "media-col-ready", [mediaCol(papers[0], false, source: "main", type: "stationery")])
    cols(m, "media-col-database", all.map { mediaCol($0.0, $0.1) })
    cols(m, "media-size-supported", papers.map { p in let s = ippNew()!; ippAddInteger(s, IPP_TAG_ZERO, IPP_TAG_INTEGER, "x-dimension", Int32(p.w)); ippAddInteger(s, IPP_TAG_ZERO, IPP_TAG_INTEGER, "y-dimension", Int32(p.h)); return s })
    ints(m, "media-bottom-margin-supported", [0, 318, 2404]); ints(m, "media-top-margin-supported", [0, 318, 1200]); ints(m, "media-left-margin-supported", [0, 318]); ints(m, "media-right-margin-supported", [0, 318])
    strs(m, PRN, IPP_TAG_KEYWORD, "media-source-supported", sources); strs(m, PRN, IPP_TAG_KEYWORD, "media-type-supported", mediaTypes.map(\.0))
    kw(m, "multiple-document-handling-supported", "separate-documents-collated-copies"); kw(m, "multiple-document-handling-default", "separate-documents-collated-copies")
    ippAddBoolean(m, PRN, "multiple-document-jobs-supported", 0); ints(m, "multiple-operation-time-out", [120]); kw(m, "multiple-operation-time-out-action", "abort-job")
    ints(m, "operations-supported", opsSupported.map { Int($0.rawValue) }, IPP_TAG_ENUM)
    ints(m, "orientation-requested-default", [3], IPP_TAG_ENUM); ints(m, "orientation-requested-supported", [3], IPP_TAG_ENUM)
    kw(m, "output-bin-default", "face-up"); kw(m, "output-bin-supported", "face-up"); kw(m, "overrides-supported", "document-number", "pages"); ippAddBoolean(m, PRN, "preferred-attributes-supported", 0)
    strs(m, PRN, IPP_TAG_URI, "printer-icons", [48, 128, 512].map { "http://localhost:\(port)/icon-\($0).png" })
    ints(m, "pages-per-minute", [35]); ints(m, "pages-per-minute-color", [28]); kw(m, "pdl-override-supported", "attempted"); ippAddBoolean(m, PRN, "page-ranges-supported", 0)
    kw(m, "print-color-mode-default", "auto"); kw(m, "print-color-mode-supported", "auto", "color", "monochrome")
    kw(m, "print-content-optimize-default", "auto"); kw(m, "print-content-optimize-supported", "auto", "photo", "graphic", "text", "text-and-graphic")
    kw(m, "print-rendering-intent-default", "auto"); kw(m, "print-rendering-intent-supported", "auto"); kw(m, "print-scaling-default", "auto"); kw(m, "print-scaling-supported", "auto")
    ints(m, "print-quality-default", [4], IPP_TAG_ENUM); ints(m, "print-quality-supported", [4, 5], IPP_TAG_ENUM)
    ippAddResolution(m, PRN, "printer-resolution-default", IPP_RES_PER_INCH, 600, 600); ippAddResolution(m, PRN, "printer-resolution-supported", IPP_RES_PER_INCH, 600, 600)
    ippAddResolution(m, PRN, "pwg-raster-document-resolution-supported", IPP_RES_PER_INCH, 600, 600); kw(m, "pwg-raster-document-sheet-back", "normal"); kw(m, "pwg-raster-document-type-supported", "sgray_8", "srgb_8")
    strs(m, PRN, IPP_TAG_KEYWORD, "urf-supported", urf)
    kw(m, "sides-default", "one-sided"); kw(m, "sides-supported", "one-sided", "two-sided-long-edge", "two-sided-short-edge"); kw(m, "which-jobs-supported", "completed", "not-completed", "all")
    ippAddBoolean(m, PRN, "color-supported", 1); ippAddString(m, PRN, IPP_TAG_NAME, "printer-name", nil, deviceName); text(m, "printer-info", deviceName); text(m, "printer-location", ""); text(m, "printer-make-and-model", deviceName)
    text(m, "printer-device-id", deviceID); ippAddOutOfBand(m, PRN, IPP_TAG_UNKNOWN, "printer-geo-location"); text(m, "printer-organization", ""); text(m, "printer-organizational-unit", ""); text(m, "printer-dns-sd-name", deviceName)
    ippAddString(m, PRN, IPP_TAG_URI, "printer-uri-supported", nil, uri); kw(m, "uri-authentication-supported", "none"); kw(m, "uri-security-supported", "none")
    ippAddString(m, PRN, IPP_TAG_URI, "printer-uuid", nil, "urn:uuid:" + uuid); ippAddString(m, PRN, IPP_TAG_URI, "printer-more-info", nil, "http://\(Device.shared.host ?? "localhost")/"); kw(m, "printer-get-attributes-supported", "document-format")
    kw(m, "identify-actions-supported", "display"); kw(m, "identify-actions-default", "display")
    ints(m, "queued-job-count", [queued.count]); ippAddBoolean(m, PRN, "printer-is-accepting-jobs", 1); ints(m, "printer-up-time", [upTime()])
    ippAddDate(m, PRN, "printer-current-time", ippTimeToDate(time(nil))); ints(m, "printer-config-change-time", [1]); ints(m, "printer-state-change-time", [1])
    ippAddDate(m, PRN, "printer-config-change-date-time", ippTimeToDate(Int(started.timeIntervalSince1970))); ippAddDate(m, PRN, "printer-state-change-date-time", ippTimeToDate(Int(started.timeIntervalSince1970)))
    let bad = off || !st.reasons.filter { $0.hasSuffix("-error") }.isEmpty
    ints(m, "printer-state", [bad && busy ? 5 : busy ? 4 : 3], IPP_TAG_ENUM)
    let rs = (st.online ? st.reasons : ["offline-report"]); strs(m, PRN, IPP_TAG_KEYWORD, "printer-state-reasons", rs.isEmpty ? ["none"] : rs)
    text(m, "printer-state-message", st.online ? "" : "The printer is off or not reachable.")
    let bins = "type=unRemovableBin;maxcapacity=-2;remaining=-2;status=0;name=face-up;stackingorder=lastToFirst;pagedelivery=faceUp;"
    ippAddOctetString(m, PRN, "printer-output-tray", bins, Int32(bins.utf8.count))
    var tray = ippAddOctetString(m, PRN, "printer-input-tray", "", 0)
    for (i, s) in sources.enumerated() { let v = "type=sheetFeedAuto\(i == 0 ? "NonRemovableTray" : "RemovableTray");mediafeed=0;mediaxfeed=0;maxcapacity=-2;level=-2;status=0;name=\(s);"; ippSetOctetString(m, &tray, Int32(i), v, Int32(v.utf8.count)) }
    let ink = st.ink.isEmpty ? ["black", "cyan", "magenta", "yellow"].map { (name: $0, level: -2) } : st.ink
    do {
        let hex = ["black": "#000000", "cyan": "#00FFFF", "magenta": "#FF00FF", "yellow": "#FFFF00"]
        strs(m, PRN, IPP_TAG_NAME, "marker-names", ink.map { $0.name.capitalized + " ink" }); strs(m, PRN, IPP_TAG_NAME, "marker-colors", ink.map { hex[$0.name]! }); strs(m, PRN, IPP_TAG_KEYWORD, "marker-types", ink.map { _ in "ink-cartridge" })
        ints(m, "marker-levels", ink.map(\.level)); ints(m, "marker-low-levels", ink.map { _ in 10 }); ints(m, "marker-high-levels", ink.map { _ in 100 })
        var a: OpaquePointer?
        for (i, k) in ink.enumerated() {
            let v = "index=\(i + 1);class=supplyThatIsConsumed;type=inkCartridge;unit=percent;maxcapacity=100;level=\(k.level);colorantname=\(k.name);"
            if i == 0 { a = ippAddOctetString(m, PRN, "printer-supply", v, Int32(v.utf8.count)) } else { ippSetOctetString(m, &a, Int32(i), v, Int32(v.utf8.count)) }
        }
        strs(m, PRN, IPP_TAG_TEXT, "printer-supply-description", ink.map { $0.name.capitalized + " ink" }); ippAddString(m, PRN, IPP_TAG_URI, "printer-supply-info-uri", nil, "http://\(Device.shared.host ?? "localhost")/")
    }
    return m
}
func jobAttributes(_ j: PrintJob) -> IPP {
    let m = ippNew()!
    ints(m, "job-id", [Int(j.id)], g: JOB); ippAddString(m, JOB, IPP_TAG_URI, "job-uri", nil, "\(uri)/\(j.id)"); ippAddString(m, JOB, IPP_TAG_URI, "job-uuid", nil, "urn:uuid:" + j.uuid); ippAddString(m, JOB, IPP_TAG_URI, "job-printer-uri", nil, uri)
    ippAddString(m, JOB, IPP_TAG_NAME, "job-name", nil, j.name); ippAddString(m, JOB, IPP_TAG_NAME, "job-originating-user-name", nil, j.user)
    ints(m, "job-state", [Int(j.state.rawValue)], IPP_TAG_ENUM, g: JOB); kw(m, "job-state-reasons", j.reason, g: JOB); ippAddString(m, JOB, IPP_TAG_TEXT, "job-state-message", nil, "")
    ints(m, "job-impressions-completed", [Int(j.sheets)], g: JOB); ints(m, "job-media-sheets-completed", [Int(j.sheets)], g: JOB); ints(m, "job-k-octets", [(j.bytes + 1023) / 1024], g: JOB); ints(m, "job-printer-up-time", [upTime()], g: JOB)
    for (n, d) in [("creation", Optional(j.created)), ("processing", j.processing), ("completed", j.completed)] {
        if let d { ints(m, "time-at-\(n)", [upTime(d)], g: JOB); ippAddDate(m, JOB, "date-time-at-\(n)", ippTimeToDate(Int(d.timeIntervalSince1970))) }
        else { ippAddOutOfBand(m, JOB, IPP_TAG_NOVALUE, "time-at-\(n)"); ippAddOutOfBand(m, JOB, IPP_TAG_NOVALUE, "date-time-at-\(n)") }
    }
    return m
}
final class Wanted { var names: Set<String>; init(_ n: [String]) { names = Set(n) } }
let templateNames = Set(jobAttrs.filter { !["job-name", "document-name", "ipp-attribute-fidelity"].contains($0) }.flatMap { ["\($0)-default", "\($0)-supported", "\($0)-ready"] })
func append(_ dst: IPP, _ src: IPP, _ want: [String]) {
    let f = Wanted(want.isEmpty ? ["all"] : want)
    ippCopyAttributes(dst, src, 0, { ctx, _, a in
        let w = Unmanaged<Wanted>.fromOpaque(ctx!).takeUnretainedValue().names; guard let n = ippGetName(a).map({ String(cString: $0) }) else { return 0 }
        if w.contains(n) { return 1 }
        if n == "media-col-database" { return 0 }                      // large: only sent when asked for by name
        if w.contains("all") { return 1 }
        return w.contains(templateNames.contains(n) ? "job-template" : ippGetGroupTag(a) == JOB ? "job-description" : "printer-description") ? 1 : 0
    }, Unmanaged.passUnretained(f).toOpaque())
    withExtendedLifetime(f) {}; ippDelete(src)
}

/// A plain printer drawing for the print dialog.
func icon(_ n: Int) -> Data? {
    guard let c = CGContext(data: nil, width: n, height: n, bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
    c.scaleBy(x: Double(n) / 64, y: Double(n) / 64)
    func box(_ x: Double, _ y: Double, _ w: Double, _ h: Double, _ r: Double, _ g: Double) { c.setFillColor(CGColor(srgbRed: g, green: g, blue: g, alpha: 1)); c.addPath(CGPath(roundedRect: CGRect(x: x, y: y, width: w, height: h), cornerWidth: r, cornerHeight: r, transform: nil)); c.fillPath() }
    box(16, 34, 32, 24, 1.5, 0.80); box(5, 16, 54, 30, 4, 0.22); box(5, 38, 54, 10, 4, 0.36); box(13, 8, 38, 20, 1.5, 0.96)
    for (i, k) in [(0.1, 0.1, 0.1), (0, 0.65, 0.9), (0.9, 0.1, 0.5), (1, 0.85, 0)].enumerated() { c.setFillColor(CGColor(srgbRed: k.0, green: k.1, blue: k.2, alpha: 1)); c.fill(CGRect(x: 18 + Double(i) * 7.3, y: 14, width: 6, height: 6)) }
    guard let im = c.makeImage() else { return nil }
    let d = NSMutableData(); guard let o = CGImageDestinationCreateWithData(d, "public.png" as CFString, 1, nil) else { return nil }
    CGImageDestinationAddImage(o, im, nil); return CGImageDestinationFinalize(o) ? d as Data : nil
}

// MARK: requests
/// Applies job options. Returns the unsupported ones.
func options(_ q: IPP, _ j: PrintJob, _ rsp: IPP) -> Bool {
    var bad = false
    func reject(_ n: String) { bad = true; if let a = ippFindAttribute(q, n, IPP_TAG_ZERO) { var g: OpaquePointer? = ippCopyAttribute(rsp, a, 0); ippSetGroupTag(rsp, &g, IPP_TAG_UNSUPPORTED_GROUP) } }
    if let c = int(q, "copies") { if (1...99).contains(c) { j.copies = c } else { reject("copies") } }
    var type: String?, source: String?
    if let m = str(q, "media") { if let p = papers.first(where: { $0.pwg == m }) { j.paper = p } else { reject("media") } }
    if let a = ippFindAttribute(q, "media-col", IPP_TAG_BEGIN_COLLECTION), let c = ippGetCollection(a, 0) {
        if let s = ippFindAttribute(c, "media-size", IPP_TAG_BEGIN_COLLECTION).flatMap({ ippGetCollection($0, 0) }), let x = int(s, "x-dimension"), let y = int(s, "y-dimension") {
            if let p = papers.first(where: { abs($0.w - x) <= 100 && abs($0.h - y) <= 100 }) { j.paper = p } else { reject("media-col") }
        } else if let n = str(c, "media-size-name") { if let p = papers.first(where: { $0.pwg == n }) { j.paper = p } else { reject("media-col") } }
        let m = ["top", "bottom", "left", "right"].map { int(c, "media-\($0)-margin") }
        j.borderless = m.allSatisfy { $0 == 0 } && j.paper.bw > 0
        type = str(c, "media-type"); source = str(c, "media-source")
    }
    if let t = type { if let m = mediaTypes.first(where: { $0.0 == t }) { j.opt.media = m.1 } else if t != "auto" { reject("media-col") } }
    if let s = source { if let i = sources.firstIndex(of: s) { j.opt.tray = Int32(i) } else { reject("media-col") } }
    switch str(q, "sides") { case nil, "one-sided": break; case "two-sided-long-edge": j.opt.duplex = 1; case "two-sided-short-edge": j.opt.duplex = 1; j.opt.tumble = 1; default: reject("sides") }
    if str(q, "print-color-mode") == "monochrome" { j.opt.gray = 1 }
    if int(q, "print-quality") == 5 { j.opt.quality = Int32(j.opt.media == HBP_PLAIN ? HBP_FINE : HBP_PHOTO) }
    // Two-sided printing needs plain paper with borders, like Brother's driver.
    if j.opt.media != HBP_PLAIN || j.borderless || j.paper.key.hasPrefix("Env") || j.opt.tray == 2 { j.opt.duplex = 0 }
    return !bad
}
func isURI(_ m: IPP) -> Bool { let u = str(m, "printer-uri") ?? str(m, "job-uri") ?? ""; return (URLComponents(string: u)?.path ?? "").hasPrefix("/ipp/print") }
func findJob(_ q: IPP) -> PrintJob? {
    let id = str(q, "job-uri").flatMap { Int32($0.split(separator: "/").last ?? "") } ?? int(q, "job-id").map { Int32($0) }
    plock.lock(); defer { plock.unlock() }; return printJobs.first { $0.id == id }
}
func spoolBody(_ r: Request, _ first: Data, _ j: PrintJob) -> Bool {
    let f = "\(spool)/job\(j.id)-\(j.uuid)", fd = open(f, O_CREAT | O_WRONLY | O_EXCL | O_NOFOLLOW, 0o600); guard fd >= 0 else { return false }
    func w(_ d: Data) -> Bool { j.bytes += d.count; guard j.bytes < 4 << 30 else { return false }; return d.withUnsafeBytes { p in var o = 0; while o < p.count { let k = Darwin.write(fd, p.baseAddress! + o, p.count - o); if k <= 0 { return false }; o += k }; return true } }
    let ok = w(first) && r.body(w); close(fd)
    if ok && j.bytes > 0 { j.file = f; return true }
    unlink(f); return false
}
func sniff(_ d: Data) -> String { d.starts(with: Data("UNIRAST".utf8)) ? "image/urf" : d.starts(with: Data("RaS2".utf8)) || d.starts(with: Data("2SaR".utf8)) ? "image/pwg-raster" : d.starts(with: [0xff, 0xd8]) ? "image/jpeg" : "" }

func servePrint(_ r: Request) {
    guard r.method == "POST" else { return r.reply("405 Method Not Allowed") }
    // The document follows the IPP message in the same body, so everything goes to a spool file first.
    plock.lock(); let n = nextJob; nextJob += 1; plock.unlock()
    let raw = PrintJob(n, "", "", "", open: true); guard spoolBody(r, Data(), raw), let path = raw.file else { return r.reply("400 Bad Request") }
    defer { unlink(path) }
    let fd = open(path, O_RDONLY); guard fd >= 0 else { return r.reply("500 Internal Server Error") }; defer { close(fd) }
    let q = ippNew()!; defer { ippDelete(q) }
    guard ippReadFile(fd, q) == IPP_STATE_DATA else { return r.reply("400 Bad Request") }
    let docStart = lseek(fd, 0, SEEK_CUR), docSize = lseek(fd, 0, SEEK_END) - docStart
    let rsp = ippNewResponse(q)!; defer { ippDelete(rsp) }
    let st = handle(q, rsp, path, docStart, docSize, n)
    if st.rawValue >= 0 { ippSetStatusCode(rsp, st) }
    var out = Data(); out.reserveCapacity(65536)
    ippSetState(rsp, IPP_STATE_IDLE)
    withUnsafeMutablePointer(to: &out) { p in
        while true {
            let s = ippWriteIO(p, { ctx, b, n in ctx!.assumingMemoryBound(to: Data.self).pointee.append(b!, count: n); return n }, 1, nil, rsp)
            if s == IPP_STATE_DATA || s == IPP_STATE_ERROR { break }
        }
    }
    r.reply("200 OK", "application/ipp", out)
}
func handle(_ q: IPP, _ rsp: IPP, _ path: String, _ at: off_t, _ size: off_t, _ id: Int32) -> ipp_status_t {
    var minor: Int32 = 0; let major = ippGetVersion(q, &minor), op = ippGetOperation(q)
    guard major == 1 || major == 2 else { return IPP_STATUS_ERROR_VERSION_NOT_SUPPORTED }
    guard ippGetRequestId(q) > 0 else { return IPP_STATUS_ERROR_BAD_REQUEST }
    let cs = ippFirstAttribute(q), lang = ippNextAttribute(q)
    guard let cs, let lang, ippGetName(cs).map({ String(cString: $0) }) == "attributes-charset", ippGetName(lang).map({ String(cString: $0) }) == "attributes-natural-language", ippGetGroupTag(cs) == OPG else { return IPP_STATUS_ERROR_BAD_REQUEST }
    guard ["utf-8", "us-ascii"].contains(values(cs).first?.lowercased() ?? "") else { return IPP_STATUS_ERROR_CHARSET }
    guard opsSupported.contains(op) else { return IPP_STATUS_ERROR_OPERATION_NOT_SUPPORTED }
    guard str(q, "printer-uri") != nil || str(q, "job-uri") != nil else { return IPP_STATUS_ERROR_BAD_REQUEST }
    guard isURI(q) else { return IPP_STATUS_ERROR_NOT_FOUND }
    let user = str(q, "requesting-user-name") ?? "anonymous", want = values(ippFindAttribute(q, "requested-attributes", IPP_TAG_KEYWORD))
    func head() -> Data { let fd = open(path, O_RDONLY); defer { close(fd) }; var b = [UInt8](repeating: 0, count: 8); return Data(b[0..<max(0, pread(fd, &b, 8, at))]) }
    func attach(_ j: PrintJob) -> Bool {       // copy the document part of the spool file
        let f = "\(spool)/doc\(j.id)-\(j.uuid)", a = open(path, O_RDONLY), b = open(f, O_CREAT | O_WRONLY | O_EXCL | O_NOFOLLOW, 0o600); defer { close(a); close(b) }
        guard a >= 0, b >= 0 else { return false }
        lseek(a, at, SEEK_SET); var buf = [UInt8](repeating: 0, count: 1 << 18), n = 0
        while true { n = read(a, &buf, buf.count); if n <= 0 { break }; if write(b, buf, n) != n { n = -1; break } }
        if n < 0 { unlink(f); return false }
        j.file = f; j.bytes = Int(size); return true
    }
    func fmt() -> String? {
        let f = str(q, "document-format") ?? formats[0]; guard formats.contains(f) else { return nil }
        return f
    }
    switch op {
    case IPP_OP_GET_PRINTER_ATTRIBUTES:
        append(rsp, printerAttributes(), want); return IPP_STATUS_OK
    case IPP_OP_VALIDATE_JOB, IPP_OP_PRINT_JOB, IPP_OP_CREATE_JOB:
        if let c = str(q, "compression"), c != "none" { return IPP_STATUS_ERROR_COMPRESSION_NOT_SUPPORTED }
        guard var f = fmt() else { return IPP_STATUS_ERROR_DOCUMENT_FORMAT_NOT_SUPPORTED }
        if op == IPP_OP_PRINT_JOB { guard size > 0 else { return IPP_STATUS_ERROR_BAD_REQUEST }; if f == formats[0] { f = sniff(head()) }; guard formats.contains(f) else { return IPP_STATUS_ERROR_DOCUMENT_FORMAT_NOT_SUPPORTED } }
        let j = PrintJob(id, str(q, "job-name") ?? str(q, "document-name") ?? "Untitled", user, f, open: op == IPP_OP_CREATE_JOB)
        let ok = options(q, j, rsp)
        if !ok, let a = ippFindAttribute(q, "ipp-attribute-fidelity", IPP_TAG_BOOLEAN), ippGetBoolean(a, 0) != 0 { return IPP_STATUS_ERROR_ATTRIBUTES_OR_VALUES }
        if op != IPP_OP_VALIDATE_JOB {
            if op == IPP_OP_PRINT_JOB, !attach(j) { return IPP_STATUS_ERROR_INTERNAL }
            if j.open { j.reason = "job-incoming" }
            plock.lock(); printJobs.append(j)
            while printJobs.count > 100, let i = printJobs.firstIndex(where: \.done) { printJobs.remove(at: i) }
            plock.broadcast(); plock.unlock()
            append(rsp, jobAttributes(j), ["job-id", "job-uri", "job-uuid", "job-state", "job-state-reasons", "job-state-message"])
        }
        return ok ? IPP_STATUS_OK : IPP_STATUS_OK_IGNORED_OR_SUBSTITUTED
    case IPP_OP_SEND_DOCUMENT, IPP_OP_CLOSE_JOB:
        guard let j = findJob(q) else { return IPP_STATUS_ERROR_NOT_FOUND }
        guard j.open else { return IPP_STATUS_ERROR_NOT_POSSIBLE }
        if op == IPP_OP_SEND_DOCUMENT {
            guard let l = ippFindAttribute(q, "last-document", IPP_TAG_BOOLEAN) else { return IPP_STATUS_ERROR_BAD_REQUEST }
            if let c = str(q, "compression"), c != "none" { return IPP_STATUS_ERROR_COMPRESSION_NOT_SUPPORTED }
            if size > 0 {
                guard j.file == nil else { return IPP_STATUS_ERROR_MULTIPLE_JOBS_NOT_SUPPORTED }
                guard var f = fmt() else { return IPP_STATUS_ERROR_DOCUMENT_FORMAT_NOT_SUPPORTED }
                if f == formats[0] { f = sniff(head()) }
                guard formats.contains(f) else { return IPP_STATUS_ERROR_DOCUMENT_FORMAT_NOT_SUPPORTED }
                guard attach(j) else { return IPP_STATUS_ERROR_INTERNAL }
                j.format = f
            }
            if ippGetBoolean(l, 0) == 0 { append(rsp, jobAttributes(j), ["job-id", "job-uri", "job-state", "job-state-reasons"]); return IPP_STATUS_OK }
        }
        plock.lock()
        if !j.done { j.open = false; j.reason = "none"; if j.file == nil { setState(j, IPP_JSTATE_ABORTED, "aborted-by-system") } }
        plock.broadcast(); plock.unlock()
        append(rsp, jobAttributes(j), ["job-id", "job-uri", "job-state", "job-state-reasons", "job-state-message"]); return IPP_STATUS_OK
    case IPP_OP_GET_JOB_ATTRIBUTES:
        guard let j = findJob(q) else { return IPP_STATUS_ERROR_NOT_FOUND }
        plock.lock(); let a = jobAttributes(j); plock.unlock(); append(rsp, a, want); return IPP_STATUS_OK
    case IPP_OP_GET_JOBS:
        let which = str(q, "which-jobs") ?? "not-completed"; guard ["completed", "not-completed", "all"].contains(which) else { return IPP_STATUS_ERROR_ATTRIBUTES_OR_VALUES }
        let mine = ippFindAttribute(q, "my-jobs", IPP_TAG_BOOLEAN).map { ippGetBoolean($0, 0) != 0 } ?? false, lim = int(q, "limit") ?? 1000
        plock.lock(); var l = printJobs.filter { (which == "all" || $0.done == (which == "completed")) && (!mine || $0.user == user) }; if which == "completed" { l.reverse() }
        let a = l.prefix(max(0, lim)).map(jobAttributes); plock.unlock()
        for (i, x) in a.enumerated() { if i > 0 { ippAddSeparator(rsp) }; append(rsp, x, want.isEmpty ? ["job-id", "job-uri"] : want) }
        return IPP_STATUS_OK
    case IPP_OP_CANCEL_JOB:
        guard let j = findJob(q) else { return IPP_STATUS_ERROR_NOT_FOUND }
        plock.lock(); defer { plock.unlock() }; guard !j.done else { return IPP_STATUS_ERROR_NOT_POSSIBLE }
        cancel(j); return IPP_STATUS_OK
    case IPP_OP_CANCEL_MY_JOBS:
        plock.lock(); printJobs.filter { !$0.done && $0.user == user }.forEach(cancel); plock.unlock(); return IPP_STATUS_OK
    case IPP_OP_IDENTIFY_PRINTER: log("identify request"); return IPP_STATUS_OK     // the printer has no way to show this
    default: return IPP_STATUS_ERROR_OPERATION_NOT_SUPPORTED
    }
}
func cancel(_ j: PrintJob) { j.cancelled = true; if j.state == IPP_JSTATE_PENDING { setState(j, IPP_JSTATE_CANCELED, "job-canceled-by-user") } else { j.reason = "processing-to-stop-point" } }
