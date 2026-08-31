import AppKit
import Foundation

private struct LimitWindow {
    let usedPercent: Int
    let durationMinutes: Int?
    let resetsAt: Date?

    var remainingPercent: Int { max(0, min(100, 100 - usedPercent)) }
}

private struct QuotaSnapshot {
    let primary: LimitWindow?
    let secondary: LimitWindow?
    let resetCredits: Int
    let plan: String?
}

private final class CodexQuotaClient {
    var onSnapshot: ((QuotaSnapshot) -> Void)?
    var onStatus: ((String) -> Void)?

    private var process: Process?
    private var input: FileHandle?
    private var outputBuffer = Data()
    private var nextRequestID = 2
    private var restartWorkItem: DispatchWorkItem?

    func start() {
        guard process == nil else { return }
        guard let executable = findCodexExecutable() else {
            onStatus?("找不到 Codex，请先安装 ChatGPT/Codex 桌面端")
            return
        }

        onStatus?("正在读取额度…")
        let process = Process()
        let stdinPipe = Pipe()
        let stdoutPipe = Pipe()
        let stderrPipe = Pipe()
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = ["app-server", "--listen", "stdio://"]
        process.standardInput = stdinPipe
        process.standardOutput = stdoutPipe
        process.standardError = stderrPipe

        stdoutPipe.fileHandleForReading.readabilityHandler = { [weak self] handle in
            let data = handle.availableData
            guard !data.isEmpty else {
                // FileHandle keeps invoking the callback at EOF unless it is detached.
                // Leaving it attached creates a tight loop and can consume a full CPU core.
                handle.readabilityHandler = nil
                return
            }
            DispatchQueue.main.async { self?.consume(data) }
        }
        stderrPipe.fileHandleForReading.readabilityHandler = { handle in
            // Codex may emit harmless startup warnings. Quota errors arrive over JSON-RPC.
            if handle.availableData.isEmpty { handle.readabilityHandler = nil }
        }
        process.terminationHandler = { [weak self] _ in
            DispatchQueue.main.async { self?.handleTermination() }
        }

        do {
            try process.run()
            self.process = process
            self.input = stdinPipe.fileHandleForWriting
            send([
                "id": 1,
                "method": "initialize",
                "params": [
                    "clientInfo": ["name": "codex-quota-pet", "version": "1.0.0"],
                    "capabilities": ["experimentalApi": true],
                ],
            ])
        } catch {
            onStatus?("无法启动 Codex 本地服务")
            process.terminationHandler = nil
            self.process = nil
            scheduleRestart()
        }
    }

    func refresh() {
        guard process != nil else {
            start()
            return
        }
        let requestID = nextRequestID
        nextRequestID += 1
        send(["id": requestID, "method": "account/rateLimits/read", "params": NSNull()])
    }

    func stop() {
        restartWorkItem?.cancel()
        restartWorkItem = nil
        process?.terminationHandler = nil
        process?.terminate()
        process = nil
        try? input?.close()
        input = nil
    }

    private func findCodexExecutable() -> String? {
        let candidates = [
            "/Applications/ChatGPT.app/Contents/Resources/codex",
            "/Applications/Codex.app/Contents/Resources/codex",
            "/usr/local/bin/codex",
            "/opt/homebrew/bin/codex",
        ]
        return candidates.first { FileManager.default.isExecutableFile(atPath: $0) }
    }

    private func send(_ object: [String: Any]) {
        guard JSONSerialization.isValidJSONObject(object),
              let data = try? JSONSerialization.data(withJSONObject: object),
              let newline = "\n".data(using: .utf8) else { return }
        do {
            try input?.write(contentsOf: data + newline)
        } catch {
            onStatus?("与 Codex 的连接已断开")
        }
    }

    private func consume(_ data: Data) {
        outputBuffer.append(data)
        while let newline = outputBuffer.firstIndex(of: 0x0A) {
            let line = outputBuffer.prefix(upTo: newline)
            outputBuffer.removeSubrange(...newline)
            guard !line.isEmpty,
                  let message = try? JSONSerialization.jsonObject(with: line) as? [String: Any] else { continue }
            handle(message)
        }
    }

    private func handle(_ message: [String: Any]) {
        if (message["id"] as? Int) == 1 {
            send(["method": "initialized"])
            refresh()
            return
        }

        if let method = message["method"] as? String,
           method == "account/rateLimits/updated" {
            // Rolling updates can be sparse; request a complete snapshot.
            refresh()
            return
        }

        guard let result = message["result"] as? [String: Any],
              let fallback = result["rateLimits"] as? [String: Any] else {
            if message["error"] != nil { onStatus?("额度暂时不可用") }
            return
        }

        let bucket: [String: Any]
        if let buckets = result["rateLimitsByLimitId"] as? [String: Any],
           let codex = buckets["codex"] as? [String: Any] {
            bucket = codex
        } else {
            bucket = fallback
        }

        let credits = (result["rateLimitResetCredits"] as? [String: Any])?["availableCount"] as? Int ?? 0
        let snapshot = QuotaSnapshot(
            primary: parseWindow(bucket["primary"]),
            secondary: parseWindow(bucket["secondary"]),
            resetCredits: credits,
            plan: bucket["planType"] as? String
        )
        onSnapshot?(snapshot)
    }

    private func parseWindow(_ value: Any?) -> LimitWindow? {
        guard let object = value as? [String: Any],
              let used = object["usedPercent"] as? Int else { return nil }
        let duration = object["windowDurationMins"] as? Int
        let resetTimestamp = object["resetsAt"] as? TimeInterval
        return LimitWindow(
            usedPercent: used,
            durationMinutes: duration,
            resetsAt: resetTimestamp.map { Date(timeIntervalSince1970: $0) }
        )
    }

    private func handleTermination() {
        process = nil
        input = nil
        onStatus?("Codex 连接中断，正在重连…")
        scheduleRestart()
    }

    private func scheduleRestart() {
        restartWorkItem?.cancel()
        let item = DispatchWorkItem { [weak self] in self?.start() }
        restartWorkItem = item
        DispatchQueue.main.asyncAfter(deadline: .now() + 5, execute: item)
    }
}

private final class QuotaRingView: NSView {
    var value: Double = 0 { didSet { needsDisplay = true } }
    var tintColor: NSColor = .systemBlue { didSet { needsDisplay = true } }
    var trackColor: NSColor = .quaternaryLabelColor { didSet { needsDisplay = true } }

    override func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)
        let center = NSPoint(x: bounds.midX, y: bounds.midY)
        let radius = min(bounds.width, bounds.height) / 2 - 3

        let background = NSBezierPath()
        background.appendArc(withCenter: center, radius: radius, startAngle: 0, endAngle: 360)
        background.lineWidth = 5
        background.lineCapStyle = .round
        trackColor.setStroke()
        background.stroke()

        let amount = max(0, min(100, value)) / 100
        guard amount > 0 else { return }
        let foreground = NSBezierPath()
        foreground.appendArc(
            withCenter: center,
            radius: radius,
            startAngle: 90,
            endAngle: 90 - (360 * amount),
            clockwise: true
        )
        foreground.lineWidth = 5
        foreground.lineCapStyle = .round
        tintColor.setStroke()
        foreground.stroke()
    }
}

private final class QuotaBubbleController: NSObject {
    private let panel: NSPanel
    private let titleLabel = NSTextField(labelWithString: "Codex 剩余额度")
    private let primaryNameLabel = NSTextField(labelWithString: "5 小时")
    private let primaryPercentLabel = NSTextField(labelWithString: "—")
    private let primaryResetLabel = NSTextField(labelWithString: "读取中…")
    private let primaryRing = QuotaRingView()
    private let secondaryNameLabel = NSTextField(labelWithString: "1 周")
    private let secondaryPercentLabel = NSTextField(labelWithString: "—")
    private let secondaryResetLabel = NSTextField(labelWithString: "读取中…")
    private let secondaryRing = QuotaRingView()
    private let quotaClient: CodexQuotaClient
    private var latestSnapshot: QuotaSnapshot?

    init(quotaClient: CodexQuotaClient) {
        self.quotaClient = quotaClient
        panel = NSPanel(
            contentRect: NSRect(x: 0, y: 0, width: 248, height: 99),
            styleMask: [.nonactivatingPanel, .fullSizeContentView],
            backing: .buffered,
            defer: false
        )
        super.init()
        configurePanel()
        buildUI()
        quotaClient.onSnapshot = { [weak self] snapshot in self?.show(snapshot) }
        quotaClient.onStatus = { [weak self] status in self?.showStatus(status) }
    }

    func showBubble() {
        if !panel.isVisible { panel.orderFrontRegardless() }
        quotaClient.refresh()
    }

    func hideBubble() { panel.orderOut(nil) }

    func refresh() {
        showStatus("刷新中…")
        quotaClient.refresh()
    }

    func updateResetCountdown() {
        guard let snapshot = latestSnapshot else { return }
        show(snapshot)
    }

    private func configurePanel() {
        panel.level = .floating
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true
        panel.isMovableByWindowBackground = true
        panel.hidesOnDeactivate = false
        panel.setFrameAutosaveName("CodexQuotaPetBubbleV3")
        if !UserDefaults.standard.bool(forKey: "hasPositionedBubbleV3"),
           let screen = NSScreen.main {
            let frame = panel.frame
            panel.setFrameOrigin(NSPoint(
                x: screen.visibleFrame.maxX - frame.width - 18,
                y: screen.visibleFrame.maxY - frame.height - 64
            ))
            UserDefaults.standard.set(true, forKey: "hasPositionedBubbleV3")
        }
    }

    private func buildUI() {
        let surface = NSView(frame: panel.contentView!.bounds)
        surface.autoresizingMask = [.width, .height]
        surface.wantsLayer = true
        surface.layer?.backgroundColor = NSColor(calibratedWhite: 0.91, alpha: 0.92).cgColor
        surface.layer?.borderColor = NSColor(calibratedWhite: 0.79, alpha: 0.85).cgColor
        surface.layer?.borderWidth = 1
        surface.layer?.cornerRadius = 16
        surface.layer?.masksToBounds = true
        panel.contentView?.addSubview(surface)

        let paw = NSImageView()
        paw.image = NSImage(systemSymbolName: "pawprint.fill", accessibilityDescription: nil)
        paw.image?.isTemplate = true
        paw.contentTintColor = NSColor(calibratedWhite: 0.30, alpha: 1)
        paw.imageScaling = .scaleProportionallyDown

        titleLabel.font = .systemFont(ofSize: 11, weight: .semibold)
        titleLabel.textColor = NSColor(calibratedWhite: 0.30, alpha: 1)

        [primaryNameLabel, secondaryNameLabel].forEach {
            $0.font = .systemFont(ofSize: 11, weight: .semibold)
            $0.textColor = NSColor(calibratedWhite: 0.30, alpha: 1)
        }
        [primaryPercentLabel, secondaryPercentLabel].forEach {
            $0.font = .monospacedDigitSystemFont(ofSize: 12, weight: .bold)
            $0.textColor = NSColor(calibratedWhite: 0.18, alpha: 1)
            $0.alignment = .center
        }
        [primaryResetLabel, secondaryResetLabel].forEach {
            $0.font = .systemFont(ofSize: 9)
            $0.textColor = NSColor(calibratedWhite: 0.45, alpha: 1)
            $0.lineBreakMode = .byClipping
        }
        let originalBlue = NSColor(srgbRed: 0.40, green: 0.53, blue: 0.64, alpha: 1)
        primaryRing.tintColor = originalBlue
        primaryRing.trackColor = NSColor(calibratedWhite: 0.79, alpha: 1)
        secondaryRing.tintColor = originalBlue
        secondaryRing.trackColor = NSColor(calibratedWhite: 0.79, alpha: 1)

        let close = NSButton(title: "×", target: self, action: #selector(closePressed))
        close.isBordered = false
        close.font = .systemFont(ofSize: 14)
        close.contentTintColor = NSColor(calibratedWhite: 0.45, alpha: 1)

        let refresh = NSButton(title: "↻", target: self, action: #selector(refreshPressed))
        refresh.isBordered = false
        refresh.font = .systemFont(ofSize: 14, weight: .medium)
        refresh.contentTintColor = NSColor(calibratedWhite: 0.45, alpha: 1)
        refresh.toolTip = "立即刷新额度"

        [
            paw, titleLabel, primaryRing, primaryPercentLabel, primaryNameLabel,
            primaryResetLabel, secondaryRing, secondaryPercentLabel,
            secondaryNameLabel, secondaryResetLabel, refresh, close,
        ].forEach {
            $0.translatesAutoresizingMaskIntoConstraints = false
            surface.addSubview($0)
        }

        NSLayoutConstraint.activate([
            paw.leadingAnchor.constraint(equalTo: surface.leadingAnchor, constant: 12),
            paw.topAnchor.constraint(equalTo: surface.topAnchor, constant: 7),
            paw.heightAnchor.constraint(equalToConstant: 16),
            paw.widthAnchor.constraint(equalToConstant: 20),
            titleLabel.leadingAnchor.constraint(equalTo: paw.trailingAnchor, constant: 4),
            titleLabel.centerYAnchor.constraint(equalTo: paw.centerYAnchor),
            close.trailingAnchor.constraint(equalTo: surface.trailingAnchor, constant: -8),
            close.topAnchor.constraint(equalTo: surface.topAnchor, constant: 4),
            close.widthAnchor.constraint(equalToConstant: 20),
            refresh.trailingAnchor.constraint(equalTo: close.leadingAnchor, constant: -2),
            refresh.centerYAnchor.constraint(equalTo: close.centerYAnchor),
            refresh.widthAnchor.constraint(equalToConstant: 20),

            primaryRing.leadingAnchor.constraint(equalTo: surface.leadingAnchor, constant: 15),
            primaryRing.topAnchor.constraint(equalTo: surface.topAnchor, constant: 39),
            primaryRing.widthAnchor.constraint(equalToConstant: 44),
            primaryRing.heightAnchor.constraint(equalToConstant: 44),
            primaryPercentLabel.centerXAnchor.constraint(equalTo: primaryRing.centerXAnchor),
            primaryPercentLabel.centerYAnchor.constraint(equalTo: primaryRing.centerYAnchor),
            primaryNameLabel.leadingAnchor.constraint(equalTo: primaryRing.trailingAnchor, constant: 5),
            primaryNameLabel.topAnchor.constraint(equalTo: primaryRing.topAnchor, constant: 6),
            primaryResetLabel.leadingAnchor.constraint(equalTo: primaryNameLabel.leadingAnchor),
            primaryResetLabel.topAnchor.constraint(equalTo: primaryNameLabel.bottomAnchor, constant: 3),
            primaryResetLabel.widthAnchor.constraint(equalToConstant: 54),

            secondaryRing.leadingAnchor.constraint(equalTo: surface.leadingAnchor, constant: 132),
            secondaryRing.topAnchor.constraint(equalTo: primaryRing.topAnchor),
            secondaryRing.widthAnchor.constraint(equalToConstant: 44),
            secondaryRing.heightAnchor.constraint(equalToConstant: 44),
            secondaryPercentLabel.centerXAnchor.constraint(equalTo: secondaryRing.centerXAnchor),
            secondaryPercentLabel.centerYAnchor.constraint(equalTo: secondaryRing.centerYAnchor),
            secondaryNameLabel.leadingAnchor.constraint(equalTo: secondaryRing.trailingAnchor, constant: 5),
            secondaryNameLabel.topAnchor.constraint(equalTo: secondaryRing.topAnchor, constant: 6),
            secondaryResetLabel.leadingAnchor.constraint(equalTo: secondaryNameLabel.leadingAnchor),
            secondaryResetLabel.topAnchor.constraint(equalTo: secondaryNameLabel.bottomAnchor, constant: 3),
            secondaryResetLabel.widthAnchor.constraint(equalToConstant: 54),
        ])
    }

    private func show(_ snapshot: QuotaSnapshot) {
        latestSnapshot = snapshot
        guard let first = snapshot.primary else {
            showStatus("暂不可用")
            return
        }

        let windows = [first, snapshot.secondary].compactMap { $0 }.sorted {
            ($0.durationMinutes ?? Int.max) < ($1.durationMinutes ?? Int.max)
        }
        showWindow(
            windows[0], nameLabel: primaryNameLabel, percentLabel: primaryPercentLabel,
            ring: primaryRing, resetLabel: primaryResetLabel,
            baseColor: NSColor(srgbRed: 0.40, green: 0.53, blue: 0.64, alpha: 1)
        )

        if windows.count > 1 {
            showWindow(
                windows[1], nameLabel: secondaryNameLabel, percentLabel: secondaryPercentLabel,
                ring: secondaryRing, resetLabel: secondaryResetLabel,
                baseColor: NSColor(srgbRed: 0.40, green: 0.53, blue: 0.64, alpha: 1)
            )
        } else {
            secondaryNameLabel.stringValue = "另一周期"
            secondaryPercentLabel.stringValue = "—"
            secondaryRing.value = 0
            secondaryResetLabel.stringValue = "暂无数据"
            secondaryPercentLabel.textColor = NSColor(calibratedWhite: 0.45, alpha: 1)
        }
    }

    private func showStatus(_ status: String) {
        primaryResetLabel.stringValue = status
    }

    private func showWindow(
        _ window: LimitWindow,
        nameLabel: NSTextField,
        percentLabel: NSTextField,
        ring: QuotaRingView,
        resetLabel: NSTextField,
        baseColor: NSColor
    ) {
        nameLabel.stringValue = windowName(for: window)
        percentLabel.stringValue = "\(window.remainingPercent)%"
        ring.value = Double(window.remainingPercent)
        resetLabel.stringValue = resetDescription(for: window)
        percentLabel.textColor = NSColor(calibratedWhite: 0.18, alpha: 1)
        ring.tintColor = baseColor
    }

    private func windowName(for window: LimitWindow) -> String {
        guard let minutes = window.durationMinutes else { return "额度" }
        if minutes % 10_080 == 0 { return "\(minutes / 10_080) 周" }
        if minutes % 1_440 == 0 { return "\(minutes / 1_440) 天" }
        if minutes % 60 == 0 { return "\(minutes / 60) 小时" }
        return "\(minutes) 分"
    }

    private func resetDescription(for window: LimitWindow) -> String {
        guard let reset = window.resetsAt else { return "重置时间未知" }
        let interval = reset.timeIntervalSinceNow
        if interval <= 0 { return "即将重置" }
        let days = Int(interval / 86_400)
        let hours = Int(interval.truncatingRemainder(dividingBy: 86_400) / 3_600)
        if days > 0 { return "\(days)天\(hours)时" }
        let totalMinutes = max(1, Int(interval / 60))
        if totalMinutes >= 60 { return "\(totalMinutes / 60)时\(totalMinutes % 60)分" }
        return "\(totalMinutes)分钟"
    }

    @objc private func refreshPressed() { refresh() }
    @objc private func closePressed() { hideBubble() }
}

private final class AppDelegate: NSObject, NSApplicationDelegate {
    private static let showNotification = Notification.Name("local.codex.quota-pet.show")
    private let quotaClient = CodexQuotaClient()
    private var bubble: QuotaBubbleController!
    private var statusItem: NSStatusItem!
    private var timer: Timer?
    private var countdownTimer: Timer?

    func applicationDidFinishLaunching(_ notification: Notification) {
        if let bundleID = Bundle.main.bundleIdentifier,
           NSRunningApplication.runningApplications(withBundleIdentifier: bundleID)
            .contains(where: { $0.processIdentifier != ProcessInfo.processInfo.processIdentifier }) {
            DistributedNotificationCenter.default().post(name: Self.showNotification, object: nil)
            NSApp.terminate(nil)
            return
        }

        bubble = QuotaBubbleController(quotaClient: quotaClient)
        DistributedNotificationCenter.default().addObserver(
            self,
            selector: #selector(showBubble),
            name: Self.showNotification,
            object: nil
        )
        configureMenuBar()
        bubble.showBubble()
        quotaClient.start()
        timer = Timer.scheduledTimer(withTimeInterval: 900, repeats: true) { [weak self] _ in
            self?.quotaClient.refresh()
        }
        countdownTimer = Timer.scheduledTimer(withTimeInterval: 60, repeats: true) { [weak self] _ in
            self?.bubble.updateResetCountdown()
        }
    }

    func applicationWillTerminate(_ notification: Notification) {
        DistributedNotificationCenter.default().removeObserver(self)
        timer?.invalidate()
        countdownTimer?.invalidate()
        quotaClient.stop()
    }

    func applicationShouldHandleReopen(
        _ sender: NSApplication,
        hasVisibleWindows flag: Bool
    ) -> Bool {
        bubble?.showBubble()
        return true
    }

    private func configureMenuBar() {
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        if let icon = NSImage(
            systemSymbolName: "pawprint.fill",
            accessibilityDescription: "Codex 剩余额度"
        ) {
            icon.isTemplate = true
            statusItem.button?.image = icon
            statusItem.button?.imagePosition = .imageOnly
        }
        statusItem.button?.toolTip = "Codex 剩余额度"
        let menu = NSMenu()
        menu.addItem(NSMenuItem(title: "显示额度气泡", action: #selector(showBubble), keyEquivalent: ""))
        menu.addItem(NSMenuItem(title: "刷新", action: #selector(refresh), keyEquivalent: "r"))
        menu.addItem(.separator())
        menu.addItem(NSMenuItem(title: "退出", action: #selector(quit), keyEquivalent: "q"))
        menu.items.forEach { $0.target = self }
        statusItem.menu = menu
    }

    @objc private func showBubble() { bubble.showBubble() }
    @objc private func refresh() { bubble.refresh() }
    @objc private func quit() { NSApp.terminate(nil) }
}

@main
private enum CodexQuotaPetApp {
    static func main() {
        let app = NSApplication.shared
        let delegate = AppDelegate()
        app.delegate = delegate
        app.setActivationPolicy(.accessory)
        app.run()
    }
}
