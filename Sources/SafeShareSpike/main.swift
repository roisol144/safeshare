import AppKit

final class AppDelegate: NSObject, NSApplicationDelegate {
    private var overlay: OverlayController!
    private var test: LatencyTest!
    private let pipeline = CapturePipeline()

    func applicationDidFinishLaunching(_ notification: Notification) {
        buildMenu()

        guard CGPreflightScreenCaptureAccess() else {
            CGRequestScreenCaptureAccess()
            let a = NSAlert()
            a.messageText = "Screen Recording permission needed"
            a.informativeText = "Turn on SafeShareSpike in System Settings → Privacy & Security → Screen & System Audio Recording, then click Relaunch."
            a.addButton(withTitle: "Relaunch")
            a.addButton(withTitle: "Open System Settings")
            a.addButton(withTitle: "Quit")
            NSApp.activate(ignoringOtherApps: true)
            while true {
                switch a.runModal() {
                case .alertSecondButtonReturn:
                    NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture")!)
                    continue
                case .alertFirstButtonReturn:
                    relaunch()
                default:
                    NSApp.terminate(nil)
                }
                break
            }
            return
        }

        let screen = NSScreen.screens.first { screen in
            (screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value == CGMainDisplayID()
        } ?? NSScreen.screens[0]

        overlay = OverlayController(screen: screen)
        test = LatencyTest(pipeline: pipeline, overlay: overlay)

        pipeline.displayRect = screen.frame
        pipeline.scaleFactor = screen.backingScaleFactor
        pipeline.onResult = { [weak self] detections, lines, stats in
            self?.overlay.apply(detections)
            self?.test.update(stats: stats)
            self?.test.observe(detections: detections, lines: lines)
        }
        pipeline.onError = { [weak self] msg in self?.alert("Capture error", msg) }
        overlay.onPatchesShown = { [weak self] rects, t in self?.test.overlayDidShow(rects: rects, at: t) }
        overlay.onNewPatches = { [weak self] detections in self?.test.logDetections(detections) }

        test.show()

        pipeline.onRestart = { [weak self] msg in self?.test.logEvent(msg) }
        let ws = NSWorkspace.shared.notificationCenter
        for name in [NSWorkspace.didWakeNotification, NSWorkspace.screensDidWakeNotification,
                     NSWorkspace.sessionDidBecomeActiveNotification] {
            ws.addObserver(forName: name, object: nil, queue: .main) { [weak self] n in
                guard let self else { return }
                Task { @MainActor in await self.pipeline.restart(reason: n.name.rawValue) }
            }
        }
        // Watchdog: if ScreenCaptureKit goes silent for 10 s, restart it.
        Timer.scheduledTimer(withTimeInterval: 2, repeats: true) { [weak self] _ in
            guard let self else { return }
            if Clock.ms(from: self.pipeline.lastSampleAt, to: Clock.now()) > 10_000 {
                Task { @MainActor in await self.pipeline.restart(reason: "no frames for 10 s") }
            }
        }

        let overlayID = CGWindowID(overlay.window.windowNumber)
        Task { @MainActor in
            do {
                try await pipeline.start(excludingWindowIDs: [overlayID])
            } catch {
                alert("Could not start screen capture", error.localizedDescription)
            }
        }
    }

    /// Permission changes only apply to a fresh process: start a new copy, then quit.
    private func relaunch() {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/bin/sh")
        p.arguments = ["-c", "sleep 1; /usr/bin/open -n \"$0\"", Bundle.main.bundlePath]
        try? p.run()
        NSApp.terminate(nil)
    }

    private func buildMenu() {
        let main = NSMenu()
        let appItem = NSMenuItem()
        main.addItem(appItem)
        let appMenu = NSMenu()
        appMenu.addItem(withTitle: "Quit SafeShareSpike", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        appItem.submenu = appMenu
        NSApp.mainMenu = main
    }

    private func alert(_ title: String, _ text: String) {
        let a = NSAlert()
        a.messageText = title
        a.informativeText = text
        NSApp.activate(ignoringOtherApps: true)
        a.runModal()
    }
}

if CommandLine.arguments.contains("--selftest") {
    exit(Detector.selfTest() ? 0 : 1)
}

let app = NSApplication.shared
let delegate = AppDelegate()
app.delegate = delegate
app.setActivationPolicy(.regular)
app.run()
