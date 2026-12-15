import AppKit
import Vision

/// Fake secrets for the latency test. They match the detector's patterns but
/// are randomly generated and not real credentials.
enum FakeSecrets {
    private static let upperDigits = Array("ABCDEFGHIJKLMNOPQRSTUVWXYZ234567")
    private static let alnum = Array("ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789")

    static func random() -> String {
        switch Int.random(in: 0..<3) {
        case 0: return "AKIA" + String((0..<16).map { _ in upperDigits.randomElement()! })
        case 1: return "ghp_" + String((0..<36).map { _ in alnum.randomElement()! })
        default: return card()
        }
    }

    /// Random 16-digit number starting with 4 that passes the Luhn check.
    static func card() -> String {
        var d = [4] + (0..<14).map { _ in Int.random(in: 0...9) }
        var sum = 0
        for (i, x) in d.reversed().enumerated() {
            // positions counted from the (future) check digit
            if i % 2 == 0 { let y = x * 2; sum += y > 9 ? y - 9 : y } else { sum += x }
        }
        d.append((10 - sum % 10) % 10)
        let s = d.map(String.init).joined()
        return stride(from: 0, to: 16, by: 4).map { i in
            String(s[s.index(s.startIndex, offsetBy: i)..<s.index(s.startIndex, offsetBy: i + 4)])
        }.joined(separator: " ")
    }
}

/// Window that measures end-to-end latency: it shows a fake secret at a known
/// time T0 and waits until the overlay commits a patch covering it (T1).
/// Both timestamps are taken at the moment each app commits to the window
/// server, so the ~1 frame of compositor delay applies to both and cancels out.
final class LatencyTest: NSObject, NSWindowDelegate {
    enum Theme: String, CaseIterable { case dark = "Dark", light = "Light" }

    struct Config: Hashable {
        var size: CGFloat
        var theme: Theme
        var name: String { "\(Int(size)) pt \(theme.rawValue.lowercased())" }
    }

    /// Results for one config.
    struct Tally {
        var latencies: [Double] = []
        var misses = 0
        var hidden = 0   // trials discarded because another window covered the text
    }

    let window: NSWindow
    private let pipeline: CapturePipeline
    private let overlay: OverlayController

    private let secretLabel = NSTextField(labelWithString: "Press “Run 20 trials” or “Run sweep” to start")
    private let statsLabel = NSTextField(labelWithString: "Waiting for first frame…")
    private let resultsLabel = NSTextField(wrappingLabelWithString: "")
    private let runButton = NSButton(title: "Run 20 trials", target: nil, action: nil)
    private let sweepButton = NSButton(title: "Run sweep", target: nil, action: nil)
    private let protectBox = NSButton(checkboxWithTitle: "Protection on", target: nil, action: nil)
    private let accurateBox = NSButton(checkboxWithTitle: "Accurate OCR (slower)", target: nil, action: nil)
    private let retinaBox = NSButton(checkboxWithTitle: "Retina-resolution capture", target: nil, action: nil)
    private let tolerantBox = NSButton(checkboxWithTitle: "Misread-tolerant patterns", target: nil, action: nil)
    private let fpsPopup = NSPopUpButton()
    private let sizePopup = NSPopUpButton()
    private let themePopup = NSPopUpButton()

    static let sweepSizes: [CGFloat] = [11, 12, 14, 18, 22]
    static let sweepTrials = 10

    // Run state
    private var queue: [Config] = []
    private var trialsPerConfig = 20
    private var config = Config(size: 22, theme: .dark)
    private var trialInConfig = 0
    private var running = false
    private var trialStart: UInt64?
    private var tallies: [(Config, Tally)] = []
    private var timeout: DispatchWorkItem?
    private var ocrPassesSinceSettings = 0

    // Per-trial diagnostics
    private var currentSecret = ""
    private var readings: [String] = []          // distinct OCR text seen over the label
    private var nearKinds = Set<String>()        // detections that overlapped the label
    private var otherDetections = 0              // detections elsewhere on screen
    private var missDetails: [String] = []

    // Resource use
    private let meter = ResourceMeter()
    private var meterTimer: Timer?
    private var lastStatsText = "Waiting for first frame…"
    private var lastResourceText = ""
    private var runCPU: [Double] = []
    private var runMemoryPeak: Double = 0
    private var secondsSinceResourceLog = 0

    init(pipeline: CapturePipeline, overlay: OverlayController) {
        self.pipeline = pipeline
        self.overlay = overlay
        window = NSWindow(contentRect: CGRect(x: 0, y: 0, width: 760, height: 580),
                          styleMask: [.titled, .closable, .miniaturizable], backing: .buffered, defer: false)
        super.init()
        window.title = "SafeShare Spike — latency test"
        window.delegate = self
        window.isReleasedWhenClosed = false
        buildUI()
        applyLabelStyle(config)
        meterTimer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in self?.sampleResources() }
    }

    /// Every second: update the CPU/memory line; every 30 s: append it to live.log.
    private func sampleResources() {
        let s = meter.sample()
        lastResourceText = String(format: "CPU %.0f%% of one core (1-min avg %.0f%%) · memory %.0f MB",
                                  s.cpuPercent, s.cpuAvg60s, s.memoryMB)
        refreshStats()
        if running {
            runCPU.append(s.cpuPercent)
            runMemoryPeak = max(runMemoryPeak, s.memoryMB)
        }
        secondsSinceResourceLog += 1
        if secondsSinceResourceLog >= 30 {
            secondsSinceResourceLog = 0
            defer { lastOCRCount = pipeline.ocrCount }
            let quiet = Clock.ms(from: pipeline.lastSampleAt, to: Clock.now()) / 1000
            liveLog("resources · \(lastResourceText) · OCR passes \(pipeline.ocrCount - lastOCRCount) in 30 s · last frame \(String(format: "%.0f", quiet)) s ago · \(settingsDescription) · protection \(overlay.enabled ? "on" : "off")")
        }
    }

    private func refreshStats() {
        statsLabel.stringValue = lastResourceText.isEmpty ? lastStatsText : lastStatsText + "\n" + lastResourceText
    }

    func show() {
        window.center()
        window.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    // MARK: UI

    private func buildUI() {
        let v = window.contentView!

        secretLabel.lineBreakMode = .byClipping
        secretLabel.drawsBackground = true

        statsLabel.font = .monospacedSystemFont(ofSize: 11, weight: .regular)
        statsLabel.textColor = .secondaryLabelColor
        statsLabel.frame = CGRect(x: 30, y: 424, width: 700, height: 34)

        runButton.frame = CGRect(x: 26, y: 390, width: 140, height: 32)
        sweepButton.frame = CGRect(x: 170, y: 390, width: 120, height: 32)
        for b in [runButton, sweepButton] { b.bezelStyle = .rounded; b.target = self }
        runButton.action = #selector(runTapped)
        sweepButton.action = #selector(sweepTapped)

        protectBox.frame = CGRect(x: 310, y: 397, width: 130, height: 20)
        protectBox.state = .on
        accurateBox.frame = CGRect(x: 450, y: 397, width: 200, height: 20)
        retinaBox.frame = CGRect(x: 310, y: 367, width: 210, height: 20)
        tolerantBox.frame = CGRect(x: 520, y: 367, width: 230, height: 20)
        tolerantBox.state = Detector.tolerant ? .on : .off
        retinaBox.state = pipeline.retina ? .on : .off
        for b in [protectBox, accurateBox, retinaBox, tolerantBox] { b.target = self; b.action = #selector(settingsChanged) }

        let fpsLabel = NSTextField(labelWithString: "FPS:")
        fpsLabel.frame = CGRect(x: 30, y: 330, width: 40, height: 20)
        fpsPopup.frame = CGRect(x: 66, y: 326, width: 70, height: 26)
        fpsPopup.addItems(withTitles: ["10", "15", "30", "60"])
        fpsPopup.selectItem(withTitle: "15")
        fpsPopup.target = self
        fpsPopup.action = #selector(settingsChanged)

        let sizeLabel = NSTextField(labelWithString: "Text size:")
        sizeLabel.frame = CGRect(x: 160, y: 330, width: 70, height: 20)
        sizePopup.frame = CGRect(x: 228, y: 326, width: 85, height: 26)
        sizePopup.addItems(withTitles: Self.sweepSizes.map { "\(Int($0)) pt" })
        sizePopup.selectItem(withTitle: "22 pt")

        let themeLabel = NSTextField(labelWithString: "Theme:")
        themeLabel.frame = CGRect(x: 335, y: 330, width: 55, height: 20)
        themePopup.frame = CGRect(x: 388, y: 326, width: 90, height: 26)
        themePopup.addItems(withTitles: Theme.allCases.map(\.rawValue))
        for p in [sizePopup, themePopup] { p.target = self; p.action = #selector(styleChanged) }

        resultsLabel.font = .monospacedSystemFont(ofSize: 11, weight: .regular)
        resultsLabel.frame = CGRect(x: 30, y: 12, width: 700, height: 300)
        resultsLabel.stringValue = """
        Run 20 trials: tests the text size and theme selected above.
        Run sweep: \(Self.sweepTrials) trials for each of \(Self.sweepSizes.map { "\(Int($0))" }.joined(separator: ", ")) pt × dark and light \
        (\(Self.sweepSizes.count * 2 * Self.sweepTrials) trials, about 3 minutes).

        Keep this window visible while it runs. Trials where another window covers the
        test text are flagged as “hidden” and not counted.
        Every run is also appended to ~/Library/Logs/SafeShareSpike/trials.log
        """

        [secretLabel, statsLabel, runButton, sweepButton, protectBox, accurateBox, retinaBox,
         tolerantBox, fpsLabel, fpsPopup, sizeLabel, sizePopup, themeLabel, themePopup,
         resultsLabel].forEach(v.addSubview)
    }

    private var selectedConfig: Config {
        let size = Self.sweepSizes[max(0, sizePopup.indexOfSelectedItem)]
        let theme = Theme(rawValue: themePopup.titleOfSelectedItem ?? "Dark") ?? .dark
        return Config(size: size, theme: theme)
    }

    @objc private func styleChanged() {
        guard !running else { return }
        config = selectedConfig
        applyLabelStyle(config)
    }

    /// Dark = terminal-like (light grey on near-black); light = black on white.
    private func applyLabelStyle(_ c: Config) {
        secretLabel.font = .monospacedSystemFont(ofSize: c.size, weight: .regular)
        let h = ceil(c.size * 1.5) + 8
        secretLabel.frame = CGRect(x: 30, y: 490 + (56 - h) / 2, width: 700, height: h)
        switch c.theme {
        case .dark:
            secretLabel.backgroundColor = NSColor(calibratedWhite: 0.11, alpha: 1)
            secretLabel.textColor = NSColor(calibratedWhite: 0.83, alpha: 1)
        case .light:
            secretLabel.backgroundColor = .white
            secretLabel.textColor = .black
        }
    }

    @objc private func settingsChanged() {
        overlay.enabled = protectBox.state == .on
        pipeline.recognitionLevel = accurateBox.state == .on ? .accurate : .fast
        Detector.tolerant = tolerantBox.state == .on
        pipeline.retina = retinaBox.state == .on
        pipeline.fps = Int(fpsPopup.titleOfSelectedItem ?? "15") ?? 15
        pipeline.applySettings()
        ocrPassesSinceSettings = 0
    }

    func update(stats: FrameStats) {
        ocrPassesSinceSettings += 1
        lastStatsText = String(
            format: "OCR %.0f ms · frame→result %.0f ms · %.1f frames/s processed · %d dropped · %d text lines",
            stats.ocrMs, stats.frameToResultMs, stats.processedFPS, stats.dropped, stats.lines)
        refreshStats()
    }

    // MARK: Runs

    @objc private func runTapped() {
        start(queue: [selectedConfig], trials: 20)
    }

    @objc private func sweepTapped() {
        let all = Self.sweepSizes.flatMap { s in Theme.allCases.map { Config(size: s, theme: $0) } }
        start(queue: all, trials: Self.sweepTrials)
    }

    private func start(queue q: [Config], trials: Int) {
        guard !running else { return }
        running = true
        [runButton, sweepButton, sizePopup, themePopup].forEach { $0.isEnabled = false }
        queue = q
        trialsPerConfig = trials
        tallies = []
        missDetails = []
        runCPU = []
        runMemoryPeak = 0
        log("=== \(ISO8601DateFormatter().string(from: Date())) · \(settingsDescription) · \(q.count) config(s) × \(trials) trials ===")
        warmUpThen { [weak self] in self?.nextConfig() }
    }

    /// Waits until OCR has completed a few passes with the current settings, so a
    /// cold model (notably Accurate) does not count as misses.
    private func warmUpThen(_ go: @escaping () -> Void) {
        if ocrPassesSinceSettings >= 3 { go(); return }
        secretLabel.stringValue = "(warming up OCR…)"
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) { [weak self] in self?.warmUpThen(go) }
    }

    private func nextConfig() {
        guard !queue.isEmpty else { finish(); return }
        config = queue.removeFirst()
        applyLabelStyle(config)
        tallies.append((config, Tally()))
        trialInConfig = 0
        nextTrial()
    }

    private func nextTrial() {
        guard trialInConfig < trialsPerConfig else { nextConfig(); return }
        secretLabel.stringValue = "(waiting…)"
        DispatchQueue.main.asyncAfter(deadline: .now() + .random(in: 0.8...1.4)) { [weak self] in
            self?.showSecret()
        }
    }

    private var labelScreenRect: CGRect {
        window.convertToScreen(secretLabel.convert(secretLabel.bounds, to: nil))
    }

    /// True if any normal app window above ours overlaps the test text.
    private func labelObscured() -> Bool {
        guard let info = CGWindowListCopyWindowInfo([.optionOnScreenAboveWindow, .excludeDesktopElements],
                                                    CGWindowID(window.windowNumber)) as? [[String: Any]] else { return false }
        let primaryHeight = NSScreen.screens[0].frame.height
        let r = labelScreenRect
        let target = CGRect(x: r.minX, y: primaryHeight - r.maxY, width: r.width, height: r.height) // CG coords: top-left origin
        for w in info {
            guard (w[kCGWindowLayer as String] as? Int) == 0,
                  ((w[kCGWindowAlpha as String] as? Double) ?? 1) > 0.01,
                  let dict = w[kCGWindowBounds as String] as? NSDictionary,
                  let bounds = CGRect(dictionaryRepresentation: dict) else { continue }
            if bounds.intersects(target) { return true }
        }
        return false
    }

    private func showSecret() {
        // Make sure no leftover patch from the previous trial is still over the label.
        if overlay.patches.contains(where: { $0.rect.intersects(labelScreenRect) }) {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) { [weak self] in self?.showSecret() }
            return
        }
        window.orderFrontRegardless()
        currentSecret = FakeSecrets.random()
        readings = []
        nearKinds = []
        otherDetections = 0
        secretLabel.stringValue = currentSecret
        secretLabel.display()
        CATransaction.flush()
        trialStart = Clock.now()

        let work = DispatchWorkItem { [weak self] in
            guard let self, self.trialStart != nil else { return }
            let n = self.trialNumber
            if self.labelObscured() {
                self.tallies[self.tallies.count - 1].1.hidden += 1
                self.log("hidden \(self.config.name) #\(n) (another window covered the test text)")
            } else {
                self.tallies[self.tallies.count - 1].1.misses += 1
                let read = self.readings.isEmpty ? "(nothing)" : self.readings.map { "“\($0)”" }.joined(separator: " / ")
                let near = self.nearKinds.isEmpty ? "none" : self.nearKinds.sorted().joined(separator: ", ")
                let detail = "MISS \(self.config.name) #\(n) shown “\(self.currentSecret)” · OCR read \(read) · detections on label: \(near) · elsewhere: \(self.otherDetections)"
                self.missDetails.append(detail)
                self.log(detail)
            }
            self.endTrial()
        }
        timeout = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 3, execute: work)
    }

    private var trialNumber: Int { trialInConfig + 1 }

    func overlayDidShow(rects: [CGRect], at t: UInt64) {
        guard let start = trialStart else { return }
        let target = labelScreenRect
        guard rects.contains(where: { $0.intersects(target) }) else { return }
        let ms = Clock.ms(from: start, to: t)
        tallies[tallies.count - 1].1.latencies.append(ms)
        log(String(format: "hit  %@ #%d %.0f ms  “%@”", config.name, trialNumber, ms, currentSecret))
        endTrial()
    }

    private func endTrial() {
        trialStart = nil
        timeout?.cancel()
        trialInConfig += 1
        resultsLabel.stringValue = summary(final: false)
        nextTrial()
    }

    private func finish() {
        running = false
        [runButton, sweepButton, sizePopup, themePopup].forEach { $0.isEnabled = true }
        secretLabel.stringValue = "Done."
        let text = summary(final: true)
        resultsLabel.stringValue = text
        log(text + "\n")
        print(text)
    }

    // MARK: Reporting

    private func summary(final: Bool) -> String {
        var out = "\(final ? "RESULT" : "Running…") · \(settingsDescription)\n"
        out += "config            covered  missed  hidden   median    p95    max\n"
        var all = Tally()
        for (c, t) in tallies {
            out += row(c.name, t)
            all.latencies += t.latencies; all.misses += t.misses; all.hidden += t.hidden
        }
        if tallies.count > 1 { out += row("ALL", all) }
        if !runCPU.isEmpty {
            out += String(format: "CPU during run: avg %.0f%% · peak %.0f%% of one core · memory peak %.0f MB\n",
                          runCPU.reduce(0, +) / Double(runCPU.count), runCPU.max()!, runMemoryPeak)
        }
        if !missDetails.isEmpty {
            out += "\nMisses (latest \(min(6, missDetails.count)) of \(missDetails.count); all are in the log):\n"
            out += missDetails.suffix(6).joined(separator: "\n")
        }
        return out
    }

    private func row(_ name: String, _ t: Tally) -> String {
        let s = t.latencies.sorted()
        func pct(_ p: Double) -> Double { s[min(s.count - 1, Int(Double(s.count - 1) * p + 0.5))] }
        let visible = s.count + t.misses
        let lat = s.isEmpty ? "     –      –      –"
            : String(format: "%6.0f %6.0f %6.0f", pct(0.5), pct(0.95), s.last!)
        return name.padding(toLength: 16, withPad: " ", startingAt: 0)
            + String(format: "  %3d/%-3d  %5d  %6d  ", s.count, visible, t.misses, t.hidden) + lat + " ms\n"
    }

    private var settingsDescription: String {
        let mode = pipeline.recognitionLevel == .accurate ? "accurate" : "fast"
        return "OCR \(mode) · \(pipeline.fps) fps · \(pipeline.retina ? "retina" : "1x") · patterns \(Detector.tolerant ? "tolerant" : "strict")"
    }

    /// Called with every OCR pass; records what was read over the test label.
    func observe(detections: [Detection], lines: [OCRLine]) {
        guard trialStart != nil else { return }
        let target = labelScreenRect
        for line in lines where line.rect.intersects(target) && !readings.contains(line.text) {
            if readings.count < 4 { readings.append(line.text) }
        }
        for d in detections {
            if d.rect.intersects(target) { nearKinds.insert(d.kind) } else { otherDetections += 1 }
        }
    }

    /// Live-use log: a line each time a new patch appears (kind, position and a masked
    /// preview, never the full text) plus a resource sample every 30 s.
    func logDetections(_ detections: [Detection]) {
        for d in detections {
            // Tag detections inside this window, so live.log separates them from real apps.
            let context = window.isVisible && window.frame.intersects(d.rect) ? "test window" : "live"
            liveLog(String(format: "detect · %@ · %@ · at x=%.0f y=%.0f %.0f×%.0f · %@",
                           context, d.kind, d.rect.minX, d.rect.minY, d.rect.width, d.rect.height, d.preview))
        }
    }

    private var lastOCRCount = 0

    func logEvent(_ text: String) { liveLog("event · " + text) }

    private static let liveLogURL = logURL.deletingLastPathComponent().appendingPathComponent("live.log")

    private func liveLog(_ line: String) {
        let stamp = ISO8601DateFormatter().string(from: Date())
        append("\(stamp) \(line)", to: Self.liveLogURL)
    }

    private static let logURL: URL = {
        let dir = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Logs/SafeShareSpike")
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir.appendingPathComponent("trials.log")
    }()

    private func log(_ line: String) { append(line, to: Self.logURL) }

    private func append(_ line: String, to url: URL) {
        let data = Data((line + "\n").utf8)
        if let h = try? FileHandle(forWritingTo: url) {
            h.seekToEndOfFile(); h.write(data); try? h.close()
        } else {
            try? data.write(to: url)
        }
    }

    func windowWillClose(_ notification: Notification) {
        NSApp.terminate(nil)
    }
}
