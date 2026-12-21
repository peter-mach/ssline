import AppKit
import Carbon
import Combine
import Quartz
import ServiceManagement
import SwiftUI

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate,
    @preconcurrency QLPreviewPanelDataSource, @preconcurrency QLPreviewPanelDelegate {
    private let line = Line()
    private var panel: LinePanel!
    private var statusItem: NSStatusItem!
    private var watcher: ScreenshotWatcher!
    private var loadingTask: Task<Void, Never>?
    /// In inbox mode, a second watcher on the Desktop. If a macOS version
    /// ignores the screenshot settings (macOS 27 renamed one), captures keep
    /// landing on the Desktop, and they still hang on the line.
    private var safetyWatcher: ScreenshotWatcher?
    private var signalSources: [DispatchSourceSignal] = []
    private var hotKey: HotKey?
    private var spaceKey: HotKey?
    private var appBeforePreview: NSRunningApplication?
    private var cancellables = Set<AnyCancellable>()
    private var mouseTimer: Timer?
    private var moveMonitors: [Any] = []

    /// Whether the panel is ordered in. It can be in and still tucked away
    /// above the top edge, like an auto-hiding Dock.
    private var isPresent = false
    /// Whether the line has slid down into view.
    private var isRevealed = false
    /// Opened on purpose with the shortcut or the menu: it stays down until
    /// the cursor has visited it and left, or the shortcut is pressed again.
    private var pinned = false
    /// A new screenshot shows itself for a moment, then tucks away.
    private var peekUntil = Date.distantPast
    /// After a click in the menu bar the line stays up there hidden until the
    /// pointer leaves the menu bar, so it does not come back over a menu.
    private var menuBarSuppressed = false
    private var clickMonitors: [Any] = []
    private var awaySince: Date?
    /// Whether the line should be up, if nothing prevents it. A full screen
    /// app on that screen does: the line waits until you leave full screen.
    private var wanted = false
    /// Set when you open the line on purpose, so it stays up while empty.
    private var keepOpen = false
    private var lastLiveCount = 0
    /// The screen a new capture was taken on: the line goes there.
    private var pendingScreen: NSScreen?

    func applicationDidFinishLaunching(_ notification: Notification) {
        let host = NSHostingView(rootView: LineView(line: line))
        host.sizingOptions = []
        panel = LinePanel(content: host)
        panel.placeOnScreen()

        if Inbox.isEnabled { Inbox.apply() }
        restoreSettingsOnTermination()
        startWatcher(restoring: true)

        hotKey = HotKey(keyCode: kVK_ANSI_T, modifiers: controlKey | optionKey) { [weak self] in
            self?.toggle()
        }

        setUpStatusItem()
        watchMenuBarClicks()
        watchMouseMovement()

        Markup.shared.onSaved = { [weak self] url in self?.line.reloadThumbnail(for: url) }
        line.onFall = { [weak self] item in self?.fall(item) }

        line.$items
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in self?.itemsChanged() }
            .store(in: &cancellables)

        // Entering or leaving full screen switches Space. Check again once the
        // switch animation has settled.
        let workspace = NSWorkspace.shared.notificationCenter
        for name in [NSWorkspace.activeSpaceDidChangeNotification, NSWorkspace.didActivateApplicationNotification] {
            workspace.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated {
                    self?.refresh()
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.8) { self?.refresh() }
                }
            }
        }

        NotificationCenter.default.addObserver(
            forName: NSApplication.didChangeScreenParametersNotification, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.panel.placeOnScreen() }
        }

        if !Inbox.wasOffered {
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.2) { [weak self] in self?.offerInbox() }
        }

        if !UserDefaults.standard.bool(forKey: "welcomed") {
            UserDefaults.standard.set(true, forKey: "welcomed")
            keepOpen = true
            wanted = true
            refresh()
            reveal(pinned: true)
            DispatchQueue.main.asyncAfter(deadline: .now() + 5) { [weak self] in
                guard let self, self.line.liveCount == 0 else { return }
                self.keepOpen = false
                self.wanted = false
                self.refresh()
            }
        }
    }

    func applicationWillTerminate(_ notification: Notification) {
        if Inbox.isEnabled { Inbox.restore() }
    }

    // MARK: Inbox mode

    private func startWatcher(restoring: Bool = false) {
        loadingTask?.cancel()
        watcher?.stop()
        safetyWatcher?.stop()
        safetyWatcher = nil
        let folder = ScreenshotWatcher.screenshotFolder()
        let inInbox = Inbox.isEnabled && !ScreenshotWatcher.isDesktop(folder)
        watcher = ScreenshotWatcher(
            folder: folder,
            includeExisting: inInbox,
            onNew: { [weak self] url in self?.hangCapture(url) },
            onChange: { [weak self] in self?.prune() })
        let existing = watcher.start()
        loadingTask = Task { [weak self] in
            guard let self else { return }
            await self.line.hangExisting(existing, restoring: restoring)
            if restoring && !Task.isCancelled {
                log.notice("Line ready: \(self.line.items.count) items in \(Date().timeIntervalSince(launchStartedAt) * 1000) ms")
            }
        }
        if inInbox {
            let safety = ScreenshotWatcher(
                folder: ScreenshotWatcher.desktop,
                onNew: { [weak self] url in
                    log.notice("Screenshot landed on the Desktop despite inbox mode: \(url.lastPathComponent, privacy: .public)")
                    self?.hangCapture(url)
                },
                onChange: { [weak self] in self?.prune() })
            safety.start()
            safetyWatcher = safety
        }
    }

    private func setInbox(_ on: Bool) {
        Inbox.isEnabled = on
        if on { Inbox.apply() } else { Inbox.restore() }
        startWatcher()
    }

    private func prune() {
        var listings = [watcher.folder.standardizedFileURL: watcher.known]
        if let safetyWatcher { listings[safetyWatcher.folder.standardizedFileURL] = safetyWatcher.known }
        line.prune(listings: listings)
    }

    /// A folder only means something in inbox mode, so choosing one turns it on.
    private func chooseInboxFolder() {
        let chooser = NSOpenPanel()
        chooser.canChooseDirectories = true
        chooser.canChooseFiles = false
        chooser.canCreateDirectories = true
        chooser.prompt = L("Choose")
        chooser.directoryURL = Inbox.folder
        NSApp.activate(ignoringOtherApps: true)
        guard chooser.runModal() == .OK, let url = chooser.url else { return }
        guard Inbox.isEnabled else {
            Inbox.folder = url
            setInbox(true)
            return
        }
        // Restored while the old folder is still current, so macOS gets its
        // own setting back before the new one is saved as "previous".
        Inbox.restore()
        Inbox.folder = url
        Inbox.apply()
        startWatcher()
    }

    private func confirmClear() {
        let count = line.liveCount
        let trashing = line.items.contains { !$0.falling && line.isInInbox($0.id) }
        let alert = NSAlert()
        alert.messageText = L("Take everything down?")
        alert.informativeText = String(format: trashing
            ? L("%d screenshots will be moved to the Trash.")
            : L("%d screenshots will come off the line. The files stay where they are."), count)
        alert.addButton(withTitle: trashing ? L("Move to Trash") : L("Take down"))
        alert.addButton(withTitle: L("Cancel"))
        NSApp.activate(ignoringOtherApps: true)
        if alert.runModal() == .alertFirstButtonReturn { line.clear() }
    }

    /// Asked once. Changing system settings is the user's call, never ours.
    private func offerInbox() {
        Inbox.wasOffered = true
        let alert = NSAlert()
        alert.messageText = L("Let SSLine handle your screenshots?")
        alert.informativeText = L(
            "Screenshots will hang on the line the instant you take them, without the floating thumbnail, and will not pile up on your Desktop. Drag one to a folder to keep it, or discard it with the cross. You can turn this off from the menu bar, and your settings come back when SSLine quits.")
        alert.addButton(withTitle: L("Turn on"))
        alert.addButton(withTitle: L("Not now"))
        if let icon = NSImage(named: "SSLine") ?? NSApp.applicationIconImage { alert.icon = icon }
        NSApp.activate(ignoringOtherApps: true)
        if alert.runModal() == .alertFirstButtonReturn { setInbox(true) }
    }

    /// Quitting from the menu or logging out runs applicationWillTerminate.
    /// A plain kill does not, so settings are also restored on those signals.
    private func restoreSettingsOnTermination() {
        for sig in [SIGTERM, SIGINT, SIGHUP] {
            signal(sig, SIG_IGN)
            let source = DispatchSource.makeSignalSource(signal: sig, queue: .main)
            source.setEventHandler {
                if Inbox.isEnabled { Inbox.restore() }
                exit(0)
            }
            source.resume()
            signalSources.append(source)
        }
    }

    // MARK: Showing and hiding

    private func itemsChanged() {
        let live = line.liveCount
        if live > lastLiveCount {
            panel.placeOnScreen(pendingScreen)
            pendingScreen = nil
            wanted = true
            refresh()
            reveal(peekFor: 2.5)
        } else if live == 0 && !keepOpen {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.7) { [weak self] in
                guard let self, self.line.liveCount == 0, !self.keepOpen else { return }
                self.wanted = false
                self.refresh()
            }
        }
        lastLiveCount = live
    }

    // MARK: The capture flying to the line

    /// A new screenshot lifts off from where it was taken and flies to its
    /// place on the line. Without a known capture area it simply drops in.
    private func hangCapture(_ url: URL) {
        if Video.isVideo(url) {
            Task { if let video = await Video.info(url) { line.hang(url, video: video) } }
            return
        }
        let from = captureRect(of: url)
        if let from {
            let center = CGPoint(x: from.midX, y: from.midY)
            pendingScreen = NSScreen.screens.first { NSMouseInRect(center, $0.frame, false) }
        }
        guard let id = line.hang(url, flying: from != nil), let from else { return }
        // Let the line come down, lay out and scroll to the new card before
        // measuring the landing spot.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.08) { [weak self] in
            self?.fly(id, from: from)
        }
    }

    private func fly(_ id: UUID, from: CGRect) {
        guard isPresent, isRevealed, let screen = panel.screen,
              let to = cardFrame(for: id),
              let item = line.items.first(where: { $0.id == id }) else {
            line.land(id)
            return
        }
        let pixels = Int(max(from.width, from.height) * screen.backingScaleFactor)
        guard let image = makeThumbnail(item.url, maxPixels: min(3000, max(400, pixels)))?
            .cgImage(forProposedRect: nil, context: nil, hints: nil) else {
            line.land(id)
            return
        }
        CaptureFlight.fly(image: image, from: from, to: to, tilt: CGFloat(item.tilt), on: screen) { [weak self] in
            self?.line.land(id)
        }
    }

    /// A discarded card falls over the whole screen, from where it hangs.
    private func fall(_ item: Pegged) {
        guard isPresent, isRevealed, !item.flying, let screen = panel.screen,
              let card = cardFrame(for: item.id),
              let image = line.cachedThumbnail(for: item.url)?.cgImage(forProposedRect: nil, context: nil, hints: nil) else { return }
        CaptureFlight.fall(image: image, card: card, tilt: CGFloat(item.tilt),
                           duration: line.cleanMode ? 0.55 : 0.275, on: screen)
    }

    /// Where a card hangs, in screen coordinates, as the line view reports it.
    /// Hit rects are flipped, measured from the top of the panel.
    private func cardFrame(for id: UUID) -> CGRect? {
        guard let rect = line.hitRects[id] else { return nil }
        return panel.convertToScreen(CGRect(x: rect.minX, y: panel.frame.height - rect.maxY,
                                            width: rect.width, height: rect.height))
    }

    /// Decides whether the panel is ordered in at all: something to show,
    /// and no full screen app on that screen.
    private func refresh() {
        let blocked = panel.screen.map(FullScreen.isActive(on:))
            ?? LinePanel.screenUnderPointer().map(FullScreen.isActive(on:)) ?? false
        if wanted && !blocked {
            present()
        } else {
            dismiss()
        }
    }

    private func present() {
        guard !isPresent else { return }
        isPresent = true
        panel.alphaValue = 1
        panel.orderFrontRegardless()
    }

    private func dismiss() {
        guard isPresent else { return }
        isPresent = false
        setRevealed(false)
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) { [weak self] in
            guard let self, !self.isPresent else { return }
            self.panel.orderOut(nil)
        }
    }

    private func reveal(pinned: Bool = false, peekFor seconds: TimeInterval = 0) {
        guard isPresent else { return }
        if pinned { self.pinned = true }
        if seconds > 0 { peekUntil = Date().addingTimeInterval(seconds) }
        awaySince = nil
        setRevealed(true)
    }

    private func setRevealed(_ on: Bool) {
        guard on != isRevealed else { return }
        isRevealed = on
        line.revealed = on
        if on {
            startMouseTracking()
        } else {
            stopMouseTracking()
            pinned = false
            peekUntil = .distantPast
            panel.ignoresMouseEvents = true
            setCleanMode(false)
        }
    }

    /// Clean mode opens the line and keeps it down; putting the line away
    /// ends it.
    private func setCleanMode(_ on: Bool) {
        guard on != line.cleanMode else { return }
        line.cleanMode = on
        if on {
            show()
        } else {
            panel.placeOnScreen(panel.screen)
        }
    }

    @objc private func toggle() {
        if isRevealed {
            setRevealed(false)
            if line.liveCount == 0 {
                keepOpen = false
                wanted = false
                refresh()
            }
        } else {
            show()
        }
    }

    private func show() {
        keepOpen = true
        wanted = true
        panel.placeOnScreen()
        refresh()
        reveal(pinned: true)
    }

    private func startMouseTracking() {
        guard mouseTimer == nil else { return }
        let timer = Timer(timeInterval: 1.0 / 60.0, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.tick() }
        }
        RunLoop.main.add(timer, forMode: .common)
        mouseTimer = timer
    }

    private func watchMouseMovement() {
        let handler: (NSEvent) -> Void = { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, self.wanted, !self.isRevealed else { return }
                self.tick()
            }
        }
        if let global = NSEvent.addGlobalMonitorForEvents(matching: .mouseMoved, handler: handler) {
            moveMonitors.append(global)
        }
        if let local = NSEvent.addLocalMonitorForEvents(matching: .mouseMoved, handler: { event in
            handler(event)
            return event
        }) {
            moveMonitors.append(local)
        }
    }

    private func stopMouseTracking() {
        mouseTimer?.invalidate()
        mouseTimer = nil
        spaceKey = nil
        panel.ignoresMouseEvents = true
    }

    /// The menu bar strip at the top of a screen. With an auto-hiding menu
    /// bar the visible frame reaches the top, so the system thickness is used.
    static func menuBarBand(of screen: NSScreen) -> NSRect {
        var h = screen.frame.maxY - screen.visibleFrame.maxY
        if h < 1 { h = max(NSStatusBar.system.thickness, screen.safeAreaInsets.top) }
        return NSRect(x: screen.frame.minX, y: screen.frame.maxY - h, width: screen.frame.width, height: h)
    }

    /// A click anywhere in the top bar of any screen, a menu or an icon, puts the line away.
    private func watchMenuBarClicks() {
        let handler: (NSEvent?) -> Void = { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                let p = NSEvent.mouseLocation
                guard NSScreen.screens.contains(where: { NSMouseInRect(p, Self.menuBarBand(of: $0), false) }) else { return }
                self.menuBarSuppressed = true
                if self.isRevealed {
                    self.pinned = false
                    self.setRevealed(false)
                }
            }
        }
        if let global = NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown], handler: handler) {
            clickMonitors.append(global)
        }
        if let local = NSEvent.addLocalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown], handler: { e in handler(e); return e }) {
            clickMonitors.append(local)
        }
    }
    /// How long the cursor is away before the line tucks back up.
    private static let retractDelay: TimeInterval = 0.5

    private func tick() {
        let mouse = NSEvent.mouseLocation

        guard isRevealed else {
            let screenUnderPointer = NSScreen.screens.first { NSMouseInRect(mouse, $0.frame, false) }
            let inMenuBar = screenUnderPointer.map { NSMouseInRect(mouse, Self.menuBarBand(of: $0), false) } ?? false
            if !inMenuBar { menuBarSuppressed = false }
            // The app's dot, or the middle of the menu bar, brings the line
            // down on that screen at once. The rest of the menu bar is left
            // to menus and other status items.
            guard let screen = screenUnderPointer, inMenuBar, !menuBarSuppressed else { return }
            let bar = Self.menuBarBand(of: screen)
            let centre = bar.insetBy(dx: (bar.width - 240) / 2, dy: 0)
            let overDot = statusItem.button?.window.map { NSMouseInRect(mouse, $0.frame, false) } ?? false
            if overDot || NSMouseInRect(mouse, centre, false) {
                if panel.screen != screen { panel.placeOnScreen(screen) }
                refresh()
                reveal()
            }
            return
        }

        updateMousePassThrough(mouse)
        let overCard = cardID(under: mouse) != nil
        if overCard != (spaceKey != nil) {
            spaceKey = overCard ? HotKey(keyCode: kVK_Space, modifiers: 0) { [weak self] in self?.toggleQuickLook() } : nil
        }
        let now = Date()

        // The line's zone runs from its lowest point up to the top of the
        // screen, menu bar included, so moving up never hides it.
        var zone = panel.frame
        if let screen = panel.screen { zone.size.height = screen.frame.maxY - zone.minY }
        let inside = NSMouseInRect(mouse, zone, false)
        if inside && pinned { pinned = false }

        let busy = pinned || line.cleanMode || GrabView.isDragging || line.pressedID != nil || now < peekUntil || isPreviewing
        if inside || busy {
            awaySince = nil
        } else {
            let since = awaySince ?? now
            awaySince = since
            if now.timeIntervalSince(since) >= Self.retractDelay {
                awaySince = nil
                setRevealed(false)
            }
        }
    }

    /// The panel spans the whole width of the screen, so it only accepts the
    /// mouse across the band where the photos hang, rope to lowest card edge,
    /// which is also where the line scrolls sideways. Everywhere else, clicks
    /// go to whatever is underneath.
    private func updateMousePassThrough(_ mouse: NSPoint) {
        guard !GrabView.isDragging else { return }
        let flippedY = panelPoint(mouse).y
        let overStrip = line.hitBottom.map { bottom in
            flippedY >= Layout.ropeTop - 8 && flippedY <= bottom + 8
        } ?? false
        if panel.ignoresMouseEvents == overStrip {
            panel.ignoresMouseEvents = !overStrip
        }
    }

    private func panelPoint(_ mouse: NSPoint) -> CGPoint {
        let local = panel.convertPoint(fromScreen: mouse)
        return CGPoint(x: local.x, y: panel.frame.height - local.y)
    }

    private func cardID(under mouse: NSPoint) -> UUID? {
        let point = panelPoint(mouse)
        return line.hitRects.first { $0.value.contains(point) }?.key
    }

    // MARK: Quick Look

    private var isPreviewing: Bool {
        QLPreviewPanel.sharedPreviewPanelExists() && QLPreviewPanel.shared().isVisible
    }

    private var liveItems: [Pegged] { line.items.filter { !$0.falling } }

    private func toggleQuickLook() {
        guard let preview = QLPreviewPanel.shared() else { return }
        if preview.isVisible {
            preview.orderOut(nil)
            return
        }
        guard let id = cardID(under: NSEvent.mouseLocation),
              let index = liveItems.firstIndex(where: { $0.id == id }) else { return }
        // The panel only gets Space and the arrows while the app is active.
        // SSLine has no window of its own to leave in front, so the app that
        // had focus gets it back when the panel closes.
        appBeforePreview = NSWorkspace.shared.frontmostApplication
        NSApp.activate(ignoringOtherApps: true)
        preview.updateController()
        preview.currentPreviewItemIndex = index
        preview.makeKeyAndOrderFront(nil)
    }

    override func acceptsPreviewPanelControl(_ panel: QLPreviewPanel!) -> Bool { true }

    override func beginPreviewPanelControl(_ panel: QLPreviewPanel!) {
        panel.dataSource = self
        panel.delegate = self
    }

    override func endPreviewPanelControl(_ panel: QLPreviewPanel!) {
        panel.dataSource = nil
        panel.delegate = nil
        if NSApp.isActive { appBeforePreview?.activate(options: []) }
        appBeforePreview = nil
    }

    func numberOfPreviewItems(in panel: QLPreviewPanel!) -> Int { liveItems.count }

    func previewPanel(_ panel: QLPreviewPanel!, previewItemAt index: Int) -> QLPreviewItem! {
        let items = liveItems
        return items.indices.contains(index) ? items[index].url as NSURL : nil
    }

    func previewPanel(_ panel: QLPreviewPanel!, sourceFrameOnScreenFor item: QLPreviewItem!) -> NSRect {
        previewed(item).flatMap { cardFrame(for: $0.id) } ?? .zero
    }

    func previewPanel(_ panel: QLPreviewPanel!, transitionImageFor item: QLPreviewItem!,
                      contentRect: UnsafeMutablePointer<NSRect>!) -> Any! {
        previewed(item).flatMap { line.cachedThumbnail(for: $0.url) }
    }

    func previewPanel(_ panel: QLPreviewPanel!, handle event: NSEvent!) -> Bool {
        guard event.type == .keyDown, event.keyCode == UInt16(kVK_Space) else { return false }
        panel.orderOut(nil)
        return true
    }

    private func previewed(_ item: QLPreviewItem?) -> Pegged? {
        liveItems.first { $0.url == item?.previewItemURL }
    }

    // MARK: Menu bar

    private func setUpStatusItem() {
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        statusItem.button?.image = MenuBarIcon.image()
        let menu = NSMenu()
        menu.delegate = self
        statusItem.menu = menu
    }

    func menuNeedsUpdate(_ menu: NSMenu) {
        menu.removeAllItems()

        let toggleItem = ClosureMenuItem(isRevealed ? L("Hide line") : L("Show line")) { [weak self] in
            self?.toggle()
        }
        toggleItem.keyEquivalent = "t"
        toggleItem.keyEquivalentModifierMask = [.control, .option]
        menu.addItem(toggleItem)

        let clearItem = ClosureMenuItem(L("Take everything down…")) { [weak self] in
            self?.confirmClear()
        }
        clearItem.isEnabled = line.liveCount > 0
        menu.addItem(clearItem)

        let inbox = ClosureMenuItem(L("Handle screenshots")) { [weak self] in
            self?.setInbox(!Inbox.isEnabled)
        }
        inbox.state = Inbox.isEnabled ? .on : .off
        inbox.toolTip = L("Screenshots hang instantly and skip the Desktop")
        menu.addItem(inbox)

        menu.addItem(ClosureMenuItem(L("Open screenshots folder")) { [weak self] in
            guard let self else { return }
            NSWorkspace.shared.open(self.watcher.folder)
        })

        menu.addItem(ClosureMenuItem(L("Choose screenshots folder…")) { [weak self] in
            self?.chooseInboxFolder()
        })

        let clean = ClosureMenuItem(L("Clean mode")) { [weak self] in
            guard let self else { return }
            self.setCleanMode(!self.line.cleanMode)
        }
        clean.state = line.cleanMode ? .on : .off
        clean.toolTip = L("Bigger photos and a bigger cross, for clearing out quickly")
        menu.addItem(clean)

        menu.addItem(.separator())

        let sound = ClosureMenuItem(L("Sounds")) { [weak self] in
            guard let self else { return }
            self.line.soundOn.toggle()
        }
        sound.state = line.soundOn ? .on : .off
        menu.addItem(sound)

        let login = ClosureMenuItem(L("Open at login")) {
            AppDelegate.toggleLaunchAtLogin()
        }
        login.state = SMAppService.mainApp.status == .enabled ? .on : .off
        menu.addItem(login)

        menu.addItem(.separator())
        menu.addItem(ClosureMenuItem(L("Quit SSLine"), key: "q") {
            NSApp.terminate(nil)
        })
    }

    private static func toggleLaunchAtLogin() {
        do {
            if SMAppService.mainApp.status == .enabled {
                try SMAppService.mainApp.unregister()
            } else {
                try SMAppService.mainApp.register()
            }
        } catch {
            let alert = NSAlert()
            alert.messageText = L("Could not change the login setting")
            alert.informativeText = L("Move SSLine to the Applications folder and try again.")
            NSApp.activate(ignoringOtherApps: true)
            alert.runModal()
        }
    }
}
