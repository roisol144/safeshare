import AppKit
import CoreMedia
import ScreenCaptureKit
import Vision

/// Monotonic clock helpers (mach_absolute_time, same clock ScreenCaptureKit uses for displayTime).
enum Clock {
    static let timebase: mach_timebase_info_data_t = {
        var i = mach_timebase_info_data_t()
        mach_timebase_info(&i)
        return i
    }()
    static func now() -> UInt64 { mach_absolute_time() }
    static func ms(from a: UInt64, to b: UInt64) -> Double {
        let ticks = Double(Int64(bitPattern: b &- a))
        return ticks * Double(timebase.numer) / Double(timebase.denom) / 1_000_000
    }
}

/// A sensitive region, in Cocoa global screen coordinates (origin bottom-left).
struct Detection {
    let kind: String
    let rect: CGRect
    var preview = ""   // masked: first 4 characters + length, never the full secret
}

/// One line of text Vision read, with its screen rect (Cocoa global coords).
struct OCRLine {
    let text: String
    let rect: CGRect
}

struct FrameStats {
    var ocrMs: Double = 0          // time spent inside Vision + detector
    var frameToResultMs: Double = 0 // frame shown on display → detections ready
    var processedFPS: Double = 0
    var dropped: Int = 0           // frames skipped because OCR was busy
    var lines: Int = 0             // text lines Vision found
}

/// ScreenCaptureKit → Vision OCR → Detector.
/// Only frames whose content changed are processed; if OCR is busy, the newest
/// frame is kept as `pending` and processed as soon as OCR frees up.
final class CapturePipeline: NSObject, SCStreamOutput, SCStreamDelegate {
    // Settings (set from main thread; read on worker queues — fine for a spike).
    var recognitionLevel: VNRequestTextRecognitionLevel = .fast
    var retina = true   // Retina capture: 96/100 vs 88/100 at 1× in the size sweep, ~same latency
    var fps = 15
    var displayRect: CGRect = .zero   // Cocoa frame of the captured screen
    var scaleFactor: CGFloat = 2

    var onResult: ((_ detections: [Detection], _ lines: [OCRLine], _ stats: FrameStats) -> Void)?
    var onError: ((String) -> Void)?

    private var stream: SCStream?
    private var display: SCDisplay?
    private let captureQueue = DispatchQueue(label: "safeshare.capture", qos: .userInteractive)
    private let ocrQueue = DispatchQueue(label: "safeshare.ocr", qos: .userInteractive)

    // captureQueue-only state
    private var busy = false
    private var pending: (CVPixelBuffer, UInt64)?
    private var dropped = 0
    private var processedTimes: [UInt64] = []

    /// Any callback from ScreenCaptureKit (idle frames included). Read by the watchdog.
    private(set) var lastSampleAt = Clock.now()
    /// Frames sent to OCR since launch (for the live log).
    private(set) var ocrCount = 0
    var onRestart: ((String) -> Void)?
    private var excludedIDs: [CGWindowID] = []
    private var restarting = false

    func start(excludingWindowIDs ids: [CGWindowID]) async throws {
        excludedIDs = ids
        let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: false)
        guard let display = content.displays.first(where: { $0.displayID == CGMainDisplayID() })
                ?? content.displays.first else {
            throw NSError(domain: "SafeShare", code: 1, userInfo: [NSLocalizedDescriptionKey: "No display found"])
        }
        self.display = display
        // Exclude our own blur overlay, otherwise OCR would stop seeing the secret
        // once it is covered and the patch would flicker on/off.
        let excluded = content.windows.filter { ids.contains($0.windowID) }
        let filter = SCContentFilter(display: display, excludingWindows: excluded)
        let stream = SCStream(filter: filter, configuration: makeConfig(display), delegate: self)
        try stream.addStreamOutput(self, type: .screen, sampleHandlerQueue: captureQueue)
        try await stream.startCapture()
        self.stream = stream
        lastSampleAt = Clock.now()
    }

    /// ScreenCaptureKit can stop delivering frames after sleep, screen lock or
    /// a display change, sometimes without any error. Tear down and start fresh.
    @MainActor
    func restart(reason: String) async {
        guard !restarting else { return }
        restarting = true
        defer { restarting = false }
        let old = stream
        stream = nil
        try? await old?.stopCapture()
        for attempt in 1...5 {
            do {
                try await start(excludingWindowIDs: excludedIDs)
                onRestart?("capture restarted (\(reason))")
                return
            } catch {
                onRestart?("capture restart attempt \(attempt) failed: \(error.localizedDescription)")
                try? await Task.sleep(nanoseconds: 2_000_000_000)
            }
        }
    }

    func applySettings() {
        guard let stream, let display else { return }
        let config = makeConfig(display)
        Task { try? await stream.updateConfiguration(config) }
    }

    private func makeConfig(_ display: SCDisplay) -> SCStreamConfiguration {
        let c = SCStreamConfiguration()
        let scale = retina ? scaleFactor : 1
        c.width = Int(CGFloat(display.width) * scale)
        c.height = Int(CGFloat(display.height) * scale)
        c.minimumFrameInterval = CMTime(value: 1, timescale: CMTimeScale(fps))
        c.pixelFormat = kCVPixelFormatType_32BGRA
        c.showsCursor = false
        c.queueDepth = 5
        return c
    }

    // MARK: SCStreamOutput

    func stream(_ stream: SCStream, didOutputSampleBuffer sb: CMSampleBuffer, of type: SCStreamOutputType) {
        lastSampleAt = Clock.now()
        guard type == .screen, sb.isValid,
              let attachments = CMSampleBufferGetSampleAttachmentsArray(sb, createIfNecessary: false)
                as? [[SCStreamFrameInfo: Any]],
              let info = attachments.first,
              let rawStatus = info[.status] as? Int,
              SCFrameStatus(rawValue: rawStatus) == .complete,   // .idle = nothing changed
              let pb = sb.imageBuffer else { return }
        let displayTime = (info[.displayTime] as? UInt64) ?? Clock.now()

        if busy {
            if pending != nil { dropped += 1 }
            pending = (pb, displayTime)
            return
        }
        process(pb, displayTime: displayTime)
    }

    func stream(_ stream: SCStream, didStopWithError error: Error) {
        let msg = error.localizedDescription
        Task { @MainActor [weak self] in await self?.restart(reason: "stopped: \(msg)") }
    }

    // MARK: OCR

    /// Must be called on captureQueue.
    private func process(_ pb: CVPixelBuffer, displayTime: UInt64) {
        busy = true
        ocrCount += 1
        let level = recognitionLevel
        let rect = displayRect
        ocrQueue.async { [weak self] in
            guard let self else { return }
            let t0 = Clock.now()
            let req = VNRecognizeTextRequest()
            req.recognitionLevel = level
            req.usesLanguageCorrection = false   // keys/tokens are not words
            let handler = VNImageRequestHandler(cvPixelBuffer: pb, options: [:])
            try? handler.perform([req])

            var detections: [Detection] = []
            var lines: [OCRLine] = []
            let results = req.results ?? []
            for obs in results {
                guard let cand = obs.topCandidates(1).first else { continue }
                lines.append(OCRLine(text: cand.string, rect: Self.toScreen(obs.boundingBox, in: rect)))
                for f in Detector.scan(cand.string) {
                    // Box of just the matching substring (falls back to the whole line).
                    let box = (try? cand.boundingBox(for: f.range))?.boundingBox ?? obs.boundingBox
                    let match = cand.string[f.range]
                    let preview = "\(match.prefix(4))… (\(match.count) chars)"
                    detections.append(Detection(kind: f.kind, rect: Self.toScreen(box, in: rect), preview: preview))
                }
            }
            let t1 = Clock.now()

            self.captureQueue.async {
                self.processedTimes.append(t1)
                self.processedTimes.removeAll { Clock.ms(from: $0, to: t1) > 2000 }
                var stats = FrameStats()
                stats.ocrMs = Clock.ms(from: t0, to: t1)
                stats.frameToResultMs = Clock.ms(from: displayTime, to: t1)
                stats.processedFPS = Double(self.processedTimes.count) / 2.0
                stats.dropped = self.dropped
                stats.lines = results.count
                let cb = self.onResult
                DispatchQueue.main.async { cb?(detections, lines, stats) }

                self.busy = false
                if let (nextPB, nextTime) = self.pending {
                    self.pending = nil
                    self.process(nextPB, displayTime: nextTime)
                }
            }
        }
    }

    /// Vision's normalized rect (0–1, origin bottom-left) → Cocoa global coords.
    static func toScreen(_ box: CGRect, in screen: CGRect) -> CGRect {
        CGRect(x: screen.minX + box.minX * screen.width,
               y: screen.minY + box.minY * screen.height,
               width: box.width * screen.width,
               height: box.height * screen.height)
    }
}
