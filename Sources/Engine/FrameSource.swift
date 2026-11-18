import Cocoa
import ScreenCaptureKit
import CoreMedia
import CoreVideo
import Metal

/// The display being jellied.
struct DisplayInfo {
    let displayID: CGDirectDisplayID
    let frame: NSRect                  // points, Cocoa global coordinates (y up)
    let pixelWidth: Int
    let pixelHeight: Int
    let maxFPS: Int

    var aspect: Float { Float(frame.width / frame.height) }

    init(screen: NSScreen) {
        displayID = (screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value
            ?? CGMainDisplayID()
        frame = screen.frame
        pixelWidth = Int((screen.frame.width * screen.backingScaleFactor).rounded())
        pixelHeight = Int((screen.frame.height * screen.backingScaleFactor).rounded())
        maxFPS = max(30, screen.maximumFramesPerSecond)
    }

    /// Cocoa global point → uv (y down).
    func uv(_ p: NSPoint) -> SIMD2<Float> {
        SIMD2(Float((p.x - frame.minX) / frame.width), Float(1 - (p.y - frame.minY) / frame.height))
    }
}

/// One captured screen image, kept alive until the GPU is done with it.
final class CapturedFrame {
    let cvTexture: CVMetalTexture
    let texture: MTLTexture
    let id: Int
    let time: Double                   // host time in seconds (same clock as CACurrentMediaTime)

    init(cvTexture: CVMetalTexture, texture: MTLTexture, id: Int, time: Double) {
        self.cvTexture = cvTexture; self.texture = texture; self.id = id; self.time = time
    }
}

/// Streams the live display into Metal textures with ScreenCaptureKit, excluding JellyScreen's
/// own overlay and panel (but not its menu-bar icon, so the whole menu bar is jellied).
/// Owns the whole capture lifecycle: start, stop, retry with back-off, and restarts.
/// Capture callbacks run on `queue`; everything else is main-thread.
final class FrameSource: NSObject, SCStreamOutput, SCStreamDelegate {
    /// Called on the main queue when the first frame of a (re)start arrives.
    var onFirstFrame: (() -> Void)?

    private let lock = NSLock()
    private var latestFrame: CapturedFrame?
    private var frameCounter = 0
    private var deliveredFirst = false
    private var stream: SCStream?
    private var candidate: SCStream?       // being started; its frames are accepted too
    private var wanted = false
    private var generation = 0
    private var display: DisplayInfo?
    private var excludedWindows: (() -> [CGWindowID])?
    private var textureCache: CVMetalTextureCache?
    private let queue = DispatchQueue(label: "jellyscreen.capture", qos: .userInteractive)
    private var previousBuffer: CVPixelBuffer?        // last published frame (capture queue only)
    private var lastCallback = 0.0

    init(device: MTLDevice) {
        super.init()
        CVMetalTextureCacheCreate(nil, nil, device, nil, &textureCache)
    }

    var latest: CapturedFrame? { lock.withLock { latestFrame } }

    /// `excluding` returns the window IDs to hide from the capture; the first must be the overlay.
    func start(display: DisplayInfo, excluding: @escaping () -> [CGWindowID]) {
        let gen: Int = lock.withLock {
            self.display = display
            excludedWindows = excluding
            wanted = true
            generation += 1
            latestFrame = nil
            deliveredFirst = false
            return generation
        }
        teardownStream()
        connect(gen)
    }

    private var config: SCStreamConfiguration?
    private var throttled = false

    /// Slow the capture to 10 fps while the overlay can't be shown anyway (e.g. while a window is
    /// dragged in Mission Control), so it doesn't compete with WindowServer; restore when it can.
    func setThrottled(_ on: Bool) {
        let (s, cfg, fps): (SCStream?, SCStreamConfiguration?, Int) = lock.withLock {
            guard throttled != on, let c = config, let d = display else { return (nil, nil, 0) }
            throttled = on
            return (stream, c, on ? 10 : d.maxFPS)
        }
        guard let s = s, let cfg = cfg else { return }
        cfg.minimumFrameInterval = CMTime(value: 1, timescale: CMTimeScale(fps))
        Task { try? await s.updateConfiguration(cfg) }
    }

    func stop() {
        lock.withLock {
            wanted = false
            generation += 1
            latestFrame = nil
        }
        teardownStream()
    }

    // MARK: - Lifecycle

    private func isCurrent(_ gen: Int) -> Bool { lock.withLock { wanted && generation == gen } }

    private func teardownStream() {
        let old: SCStream? = lock.withLock { let s = stream; stream = nil; candidate = nil; return s }
        if let old = old { Task { try? await old.stopCapture() } }
    }

    private func connect(_ gen: Int) {
        Task.detached(priority: .userInitiated) { [weak self] in
            var delay: UInt64 = 500_000_000
            while let self = self, self.isCurrent(gen) {
                do {
                    let s = try await self.openStream()
                    let adopted: Bool = self.lock.withLock {
                        if self.candidate === s { self.candidate = nil }
                        guard self.wanted && self.generation == gen else { return false }
                        self.stream = s
                        return true
                    }
                    if !adopted { try? await s.stopCapture() }
                    else { Log.debug("capture started") }
                    return
                } catch {
                    Log.info("Capture failed: \(error.localizedDescription) — retrying in \(delay / 1_000_000) ms. "
                             + "If this repeats, allow JellyScreen in System Settings › Privacy & Security › Screen Recording.")
                    try? await Task.sleep(nanoseconds: delay)
                    delay = min(delay * 2, 8_000_000_000)
                }
            }
        }
    }

    private func makeFilter(attempts: Int) async throws -> SCContentFilter {
        let (displayID, provider): (CGDirectDisplayID?, (() -> [CGWindowID])?) = lock.withLock { (display?.displayID, excludedWindows) }
        for attempt in 0..<attempts {
            let ids: [CGWindowID] = await MainActor.run { provider?() ?? [] }
            let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: false)
            guard let disp = content.displays.first(where: { $0.displayID == displayID }) ?? content.displays.first else {
                throw NSError(domain: "JellyScreen", code: 1, userInfo: [NSLocalizedDescriptionKey: "No display found"])
            }
            // The overlay MUST be excluded, or the capture would see our own output and feed it back
            // forever. A just-shown window can take a moment to appear in the list, so wait for it.
            let windows = content.windows.filter { ids.contains($0.windowID) }
            if let overlay = ids.first, windows.contains(where: { $0.windowID == overlay }) {
                Log.debug("excluding \(windows.count) own windows (attempt \(attempt))")
                return SCContentFilter(display: disp, excludingWindows: windows)
            }
            try await Task.sleep(nanoseconds: 250_000_000)
        }
        throw NSError(domain: "JellyScreen", code: 2, userInfo: [NSLocalizedDescriptionKey: "Overlay window not visible to ScreenCaptureKit"])
    }

    private func openStream() async throws -> SCStream {
        let filter = try await makeFilter(attempts: 20)
        guard let display = lock.withLock({ display }) else {
            throw NSError(domain: "JellyScreen", code: 3, userInfo: [NSLocalizedDescriptionKey: "No display"])
        }
        let cfg = SCStreamConfiguration()
        cfg.width = display.pixelWidth
        cfg.height = display.pixelHeight
        cfg.pixelFormat = kCVPixelFormatType_32BGRA
        cfg.colorSpaceName = CGColorSpace.displayP3
        cfg.minimumFrameInterval = CMTime(value: 1, timescale: CMTimeScale(display.maxFPS))
        cfg.queueDepth = 6                 // we hold ~4 frames (latest + in-flight GPU work)
        cfg.showsCursor = false            // the cursor is either the real one, or drawn by us
        lock.withLock { config = cfg; throttled = false }
        let s = SCStream(filter: filter, configuration: cfg, delegate: self)
        try s.addStreamOutput(self, type: .screen, sampleHandlerQueue: queue)
        lock.withLock { candidate = s }
        do {
            try await s.startCapture()
        } catch {
            lock.withLock { if candidate === s { candidate = nil } }
            throw error
        }
        return s
    }

    // MARK: - SCStreamOutput / SCStreamDelegate (capture queue)

    func stream(_ stream: SCStream, didOutputSampleBuffer sb: CMSampleBuffer, of type: SCStreamOutputType) {
        guard type == .screen, sb.isValid else { return }
        Diag.count("cap.callback")
        if Log.verbose {
            let t = CACurrentMediaTime()
            if lastCallback > 0 { Diag.max("max.captureGap", (t - lastCallback) * 1000) }
            lastCallback = t
        }
        // Only complete frames: idle frames carry no new image, and blank/suspended ones can be black.
        if Log.verbose, let i = CMSampleBufferGetSampleAttachmentsArray(sb, createIfNecessary: false) as? [[SCStreamFrameInfo: Any]],
           let r = i.first?[.status] as? Int { Diag.count("cap.status\(r)") }
        guard let infos = CMSampleBufferGetSampleAttachmentsArray(sb, createIfNecessary: false) as? [[SCStreamFrameInfo: Any]],
              let rawStatus = infos.first?[.status] as? Int,
              SCFrameStatus(rawValue: rawStatus) == .complete,
              let pb = CMSampleBufferGetImageBuffer(sb), let cache = textureCache else { return }
        // Drop frames whose pixels didn't actually change. ScreenCaptureKit reports the WHOLE display
        // as dirty whenever any window presents — including our own excluded overlay — so without
        // this, every overlay redraw triggers a new capture frame, which triggers another redraw: a
        // permanent 60 fps loop that made WindowServer do ~7× its normal GPU work. The comparison is
        // exact (byte-for-byte within the dirty area) and stops at the first difference.
        let dirty = (infos.first?[.dirtyRects] as? [NSDictionary])?.compactMap { CGRect(dictionaryRepresentation: $0) }
        if let dirty = dirty, dirty.isEmpty { Diag.count("cap.emptyDirty"); return }
        if let prev = previousBuffer, FrameSource.identical(pb, prev, within: dirty) {
            Diag.count("cap.identical")
            return
        }
        Diag.count("cap.accepted")
        let w = CVPixelBufferGetWidth(pb), h = CVPixelBufferGetHeight(pb)
        var cv: CVMetalTexture?
        guard CVMetalTextureCacheCreateTextureFromImage(nil, cache, pb, nil, .bgra8Unorm, w, h, 0, &cv) == kCVReturnSuccess,
              let cvt = cv, let tex = CVMetalTextureGetTexture(cvt) else { return }
        let time = CMSampleBufferGetPresentationTimeStamp(sb).seconds
        let (accepted, first, count): (Bool, Bool, Int) = lock.withLock {
            guard wanted, self.stream === stream || candidate === stream else { return (false, false, 0) }
            frameCounter += 1
            latestFrame = CapturedFrame(cvTexture: cvt, texture: tex, id: frameCounter, time: time)
            let f = !deliveredFirst
            deliveredFirst = true
            return (true, f, frameCounter)
        }
        guard accepted else { return }
        previousBuffer = pb
        if count % 240 == 0 { CVMetalTextureCacheFlush(cache, 0) }
        if first { DispatchQueue.main.async { [weak self] in self?.onFirstFrame?() } }
    }

    /// True if `a` and `b` hold the same pixels inside `rects` (the whole frame if nil).
    private static func identical(_ a: CVPixelBuffer, _ b: CVPixelBuffer, within rects: [CGRect]?) -> Bool {
        let w = CVPixelBufferGetWidth(a), h = CVPixelBufferGetHeight(a)
        guard w == CVPixelBufferGetWidth(b), h == CVPixelBufferGetHeight(b) else { return false }
        CVPixelBufferLockBaseAddress(a, .readOnly); CVPixelBufferLockBaseAddress(b, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(a, .readOnly); CVPixelBufferUnlockBaseAddress(b, .readOnly) }
        guard let pa = CVPixelBufferGetBaseAddress(a), let pb = CVPixelBufferGetBaseAddress(b) else { return false }
        let ra = CVPixelBufferGetBytesPerRow(a), rb = CVPixelBufferGetBytesPerRow(b)
        let area = (rects ?? [CGRect(x: 0, y: 0, width: w, height: h)])
            .reduce(CGRect.null) { $0.union($1) }
            .intersection(CGRect(x: 0, y: 0, width: w, height: h))
        guard !area.isNull, area.width > 0, area.height > 0 else { return true }
        let x0 = Int(area.minX.rounded(.down)), x1 = Int(area.maxX.rounded(.up))
        let y0 = Int(area.minY.rounded(.down)), y1 = Int(area.maxY.rounded(.up))
        let len = (x1 - x0) * 4
        for y in y0..<y1 where memcmp(pa + y * ra + x0 * 4, pb + y * rb + x0 * 4, len) != 0 { return false }
        return true
    }

    func stream(_ stream: SCStream, didStopWithError error: Error) {
        Log.info("Capture stopped by the system: \(error.localizedDescription)")
        let gen: Int? = lock.withLock {
            guard self.stream === stream else { return nil }
            self.stream = nil
            latestFrame = nil
            return wanted ? generation : nil
        }
        if let gen = gen { connect(gen) }
    }
}
