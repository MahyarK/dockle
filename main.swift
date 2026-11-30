// Dockle — hover a Dock icon, get clickable window previews. Build with ./build.sh
import Cocoa
import ScreenCaptureKit

// ponytail: private but universal (AltTab and yabai use it too). Maps an AX window to its CGWindowID.
@_silgen_name("_AXUIElementGetWindow")
func _AXUIElementGetWindow(_ element: AXUIElement, _ id: UnsafeMutablePointer<CGWindowID>) -> AXError

let thumbMax: CGFloat = 260   // longest thumbnail side, in points
let hoverDelay = 0.15         // seconds a Dock icon must be hovered before capturing
let gap: CGFloat = 8

struct Thumb { let id: CGWindowID; let title: String; let image: CGImage; let size: NSSize; let onScreen: Bool }   // size in points
struct DockHit { let url: URL; let rect: CGRect }   // rect in Cocoa (bottom-left origin) coordinates

// MARK: - Accessibility helpers

func ax(_ el: AXUIElement, _ attr: String) -> CFTypeRef? {
    var v: CFTypeRef?
    return AXUIElementCopyAttributeValue(el, attr as CFString, &v) == .success ? v : nil
}

func axRect(_ el: AXUIElement) -> CGRect? {
    guard let p = ax(el, kAXPositionAttribute), let s = ax(el, kAXSizeAttribute),
          CFGetTypeID(p) == AXValueGetTypeID(), CFGetTypeID(s) == AXValueGetTypeID() else { return nil }
    var pt = CGPoint.zero, sz = CGSize.zero
    AXValueGetValue(p as! AXValue, .cgPoint, &pt)
    AXValueGetValue(s as! AXValue, .cgSize, &sz)
    return CGRect(origin: pt, size: sz)
}

/// The running-app Dock item under the mouse, if any.
func dockItem(at mouse: NSPoint) -> DockHit? {
    guard let dock = NSRunningApplication.runningApplications(withBundleIdentifier: "com.apple.dock").first,
          let primary = NSScreen.screens.first else { return nil }
    let h = primary.frame.height   // AX uses a top-left origin on the primary screen; Cocoa uses bottom-left
    var el: AXUIElement?
    guard AXUIElementCopyElementAtPosition(AXUIElementCreateApplication(dock.processIdentifier),
                                           Float(mouse.x), Float(h - mouse.y), &el) == .success,
          let el,
          ax(el, kAXSubroleAttribute) as? String == "AXApplicationDockItem",
          ax(el, kAXIsApplicationRunningAttribute) as? Bool == true,
          let url = ax(el, kAXURLAttribute) as? URL,
          let r = axRect(el) else { return nil }
    return DockHit(url: url, rect: CGRect(x: r.minX, y: h - r.maxY, width: r.width, height: r.height))
}

func owner(_ id: CGWindowID) -> pid_t? {
    (CGWindowListCopyWindowInfo(.optionIncludingWindow, id) as? [[String: Any]])?.first?[kCGWindowOwnerPID as String] as? pid_t
}

/// The AX element for a window. ponytail: AX only lists windows on the current Space, so close/minimize no-op for others.
func axWindow(_ id: CGWindowID, pid: pid_t) -> AXUIElement? {
    (ax(AXUIElementCreateApplication(pid), kAXWindowsAttribute) as? [AXUIElement])?.first {
        var wid: CGWindowID = 0
        return _AXUIElementGetWindow($0, &wid) == .success && wid == id
    }
}

func raiseWindow(pid: pid_t, windowID: CGWindowID) {
    if let w = axWindow(windowID, pid: pid) {
        AXUIElementSetAttributeValue(w, kAXMinimizedAttribute as CFString, kCFBooleanFalse)
        AXUIElementPerformAction(w, kAXRaiseAction as CFString)
    }
    AXUIElementSetAttributeValue(AXUIElementCreateApplication(pid), kAXFrontmostAttribute as CFString, kCFBooleanTrue)
    NSRunningApplication(processIdentifier: pid)?.activate()
}

// MARK: - Capture

/// Windows of every process in `pids` (Wine and some PWAs spread one Dock icon over several processes).
func capture(pids: Set<pid_t>) async -> [Thumb] {
    guard let content = try? await SCShareableContent.excludingDesktopWindows(true, onScreenWindowsOnly: false) else { return [] }
    let windows = content.windows.filter {
        pids.contains($0.owningApplication?.processID ?? -1) && $0.windowLayer == 0
            && $0.frame.width > 64 && $0.frame.height > 64
            && ($0.isOnScreen || !($0.title ?? "").isEmpty)   // off-screen untitled windows are helper junk
    }
    var thumbs: [Thumb] = []
    for w in windows {
        let cfg = SCStreamConfiguration()
        let scale = min(1, thumbMax / max(w.frame.width, w.frame.height))
        cfg.width = Int(w.frame.width * scale * 2)   // 2x for retina
        cfg.height = Int(w.frame.height * scale * 2)
        cfg.showsCursor = false
        cfg.ignoreShadowsSingleWindow = true
        // ScreenCaptureKit refuses windows sitting in other fullscreen/tiled Spaces (error -3811); the deprecated CG call still gets them.
        guard let img = (try? await SCScreenshotManager.captureImage(contentFilter: SCContentFilter(desktopIndependentWindow: w), configuration: cfg))
                ?? CGWindowListCreateImage(.null, .optionIncludingWindow, w.windowID, [.boundsIgnoreFraming, .nominalResolution]) else { continue }
        thumbs.append(Thumb(id: w.windowID, title: w.title ?? "", image: img, size: NSSize(width: w.frame.width * scale, height: w.frame.height * scale), onScreen: w.isOnScreen))
    }
    return thumbs
}

// MARK: - Controller

final class Controller: NSObject {
    let panel = NSPanel(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
    var current: URL?
    var keep = CGRect.zero   // the mouse may roam here without closing the preview
    var gen = 0              // bumped on every hover change; stale async work checks it
    var lastMouse = NSPoint.zero
    var thumbViews: [CGWindowID: (image: NSButton, title: NSTextField)] = [:]   // live loop updates these in place
    // Many apps (Slack, Spotify, Electron) only hide a window on close, and the window server reports that exactly like
    // a minimized window. So remember what we closed. ponytail: grows by one entry per close, fine for a session.
    var closedAt: [CGWindowID: Date] = [:]
    var suppressed: URL?   // right-clicked icon: no preview while its Dock menu may be open, until the next click or another icon

    override init() {
        super.init()
        panel.level = .popUpMenu   // above the Dock
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .transient]
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true
        panel.hidesOnDeactivate = false
        panel.appearance = NSAppearance(named: .vibrantDark)
        // ponytail: 30 Hz mouse poll instead of event monitors; one code path, works over our own panel too.
        Timer.scheduledTimer(withTimeInterval: 1 / 30, repeats: true) { [self] _ in tick() }
        // Clicks need a monitor, a 30 Hz poll misses short trackpad taps. Right-click or Control-click opens the
        // Dock menu, so get out of its way; any other click (picking a menu item, clicking away) lifts that.
        NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown]) { [self] e in
            guard e.type == .rightMouseDown || e.modifierFlags.contains(.control) else { suppressed = nil; return }
            suppressed = dockItem(at: NSEvent.mouseLocation)?.url
            if suppressed != nil { hide() }
        }
    }

    func tick() {
        let mouse = NSEvent.mouseLocation
        guard mouse != lastMouse else { return }
        lastMouse = mouse
        if let hit = dockItem(at: mouse) {
            if hit.url == suppressed { return }
            suppressed = nil
            guard hit.url != current else { return }
            current = hit.url
            keep = hit.rect
            gen += 1
            let g = gen
            DispatchQueue.main.asyncAfter(deadline: .now() + hoverDelay) { if g == self.gen { self.show(hit, gen: g) } }
        } else if current != nil, !keep.contains(mouse) {
            hide()
        }
    }

    func hide() {
        current = nil
        gen += 1
        panel.orderOut(nil)
    }

    func show(_ hit: DockHit, gen g: Int) {
        guard let bundleID = Bundle(url: hit.url)?.bundleIdentifier else { return }
        let pids = Set(NSRunningApplication.runningApplications(withBundleIdentifier: bundleID).map(\.processIdentifier))
        guard !pids.isEmpty else { return }
        let appName = NSRunningApplication.runningApplications(withBundleIdentifier: bundleID).first?.localizedName ?? ""
        Task { @MainActor [self] in
            var shown = Set<CGWindowID>()
            while g == gen {   // live: re-capture ~5x/s until the hover ends
                let thumbs = await capture(pids: pids).map { $0.title.isEmpty ? Thumb(id: $0.id, title: appName, image: $0.image, size: $0.size, onScreen: $0.onScreen) : $0 }.filter { t in
                    guard let at = closedAt[t.id] else { return true }
                    guard t.onScreen, at.timeIntervalSinceNow < -1 else { return false }   // 1s grace: still on screen mid-close
                    closedAt[t.id] = nil   // the app showed it again
                    return true
                }
                guard g == gen else { return }
                if thumbs.isEmpty { panel.orderOut(nil); return }   // nothing to show; also drops a previous app's stale panel
                if Set(thumbs.map(\.id)) != shown {          // window set changed: rebuild
                    shown = Set(thumbs.map(\.id))
                    layout(thumbs, near: hit.rect)
                } else {                                      // same windows: swap images in place, buttons survive
                    let byID = Dictionary(uniqueKeysWithValues: thumbs.map { ($0.id, $0) })
                    for (id, v) in thumbViews {
                        guard let t = byID[id] else { continue }
                        v.image.image = image(t)
                        v.title.stringValue = t.title
                        v.image.setAccessibilityLabel(t.title)
                    }
                }
                try? await Task.sleep(for: .milliseconds(100))
            }
        }
    }

    func image(_ t: Thumb) -> NSImage { NSImage(cgImage: t.image, size: t.size) }

    func layout(_ thumbs: [Thumb], near item: CGRect) {
        let stack = NSStackView()
        thumbViews = [:]
        stack.orientation = .horizontal
        stack.alignment = .top
        stack.spacing = 12
        stack.edgeInsets = NSEdgeInsets(top: 10, left: 10, bottom: 10, right: 10)
        for t in thumbs {
            let img = image(t)
            let b = NSButton(image: img, target: self, action: #selector(click))
            b.isBordered = false
            b.setAccessibilityLabel(t.title)
            b.tag = Int(t.id)
            // Header like a tiny title bar: close, minimize, then the window name.
            // Controls are siblings of the thumbnail, not subviews: AX treats a button as a leaf and would hide them.
            var controls: [(String, NSColor, Selector, String)] = [
                ("xmark.circle.fill", .systemRed, #selector(closeWindow), "Close window"),
                ("minus.circle.fill", .systemYellow, #selector(minimizeWindow), "Minimize window"),
            ]
            if NSScreen.screens.count > 1 {
                controls.append(("arrow.left.arrow.right.circle.fill", .systemGreen, #selector(pickDisplay), "Move to display"))
            }
            let header = NSStackView(views: controls.map { symbol, color, action, label in
                let c = NSButton(image: NSImage(systemSymbolName: symbol, accessibilityDescription: label)!, target: self, action: action)
                c.isBordered = false
                c.symbolConfiguration = NSImage.SymbolConfiguration(pointSize: 13, weight: .regular)
                    .applying(NSImage.SymbolConfiguration(paletteColors: [.white, color]))
                c.setAccessibilityLabel(label)
                c.toolTip = label
                c.tag = Int(t.id)
                return c
            })
            header.spacing = 4
            let title = NSTextField(labelWithString: t.title)
            title.font = .systemFont(ofSize: 11, weight: .medium)
            title.lineBreakMode = .byTruncatingTail
            title.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)   // long titles truncate, never widen the cell
            header.addArrangedSubview(title)
            header.setCustomSpacing(6, after: header.arrangedSubviews[controls.count - 1])
            let cell = NSStackView(views: [header, b])
            cell.orientation = .vertical
            cell.alignment = .leading
            cell.spacing = 6
            NSLayoutConstraint.activate([
                b.widthAnchor.constraint(equalToConstant: img.size.width), b.heightAnchor.constraint(equalToConstant: img.size.height),
                header.widthAnchor.constraint(equalTo: b.widthAnchor),
            ])
            thumbViews[t.id] = (b, title)
            stack.addArrangedSubview(cell)
        }
        let fx = NSVisualEffectView()
        fx.material = .hudWindow
        fx.state = .active
        fx.wantsLayer = true
        fx.layer?.cornerRadius = 12
        fx.layer?.masksToBounds = true
        fx.addSubview(stack)
        stack.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: fx.leadingAnchor), stack.trailingAnchor.constraint(equalTo: fx.trailingAnchor),
            stack.topAnchor.constraint(equalTo: fx.topAnchor), stack.bottomAnchor.constraint(equalTo: fx.bottomAnchor),
        ])
        panel.contentView = fx
        let size = stack.fittingSize
        panel.setContentSize(size)

        // Sit next to the Dock item on whichever screen edge the Dock lives.
        // ponytail: no scrolling; a Dock icon with 8+ windows gets clipped at the screen edge.
        let screen = (NSScreen.screens.first { $0.frame.intersects(item) } ?? NSScreen.main ?? NSScreen.screens[0]).frame
        var origin: NSPoint
        if item.midY < screen.minY + screen.height * 0.25 {     // bottom
            origin = NSPoint(x: item.midX - size.width / 2, y: item.maxY + gap)
        } else if item.midX < screen.midX {                    // left
            origin = NSPoint(x: item.maxX + gap, y: item.midY - size.height / 2)
        } else {                                               // right
            origin = NSPoint(x: item.minX - gap - size.width, y: item.midY - size.height / 2)
        }
        origin.x = min(max(origin.x, screen.minX + gap), screen.maxX - size.width - gap)
        origin.y = min(max(origin.y, screen.minY + gap), screen.maxY - size.height - gap)
        panel.setFrameOrigin(origin)
        panel.orderFrontRegardless()
        keep = panel.frame.union(item).insetBy(dx: -gap, dy: -gap)
    }

    @objc func click(_ sender: NSButton) {
        let id = CGWindowID(sender.tag)
        if let pid = owner(id) { raiseWindow(pid: pid, windowID: id) }
        hide()
    }

    // The panel stays open after these; the live loop drops or updates the thumbnail on its next pass.
    @objc func closeWindow(_ sender: NSButton) {
        let id = CGWindowID(sender.tag)
        guard let pid = owner(id), let w = axWindow(id, pid: pid), let close = ax(w, kAXCloseButtonAttribute),
              AXUIElementPerformAction(close as! AXUIElement, kAXPressAction as CFString) == .success else { return }
        closedAt[id] = Date()
    }

    @objc func minimizeWindow(_ sender: NSButton) {
        let id = CGWindowID(sender.tag)
        guard let pid = owner(id), let w = axWindow(id, pid: pid) else { return }
        AXUIElementSetAttributeValue(w, kAXMinimizedAttribute as CFString, kCFBooleanTrue)
    }

    /// Menu of the other displays, by name.
    @objc func pickDisplay(_ sender: NSButton) {
        let id = CGWindowID(sender.tag)
        guard let pid = owner(id), let w = axWindow(id, pid: pid), let r = axRect(w) else { return }
        let center = NSPoint(x: r.midX, y: NSScreen.screens[0].frame.height - r.midY)   // AX top-left → Cocoa bottom-left
        let menu = NSMenu()
        for screen in NSScreen.screens where !screen.frame.contains(center) {
            let item = menu.addItem(withTitle: "Move to \(screen.localizedName)", action: #selector(moveToDisplay), keyEquivalent: "")
            item.target = self
            item.tag = sender.tag
            item.representedObject = screen
        }
        menu.popUp(positioning: nil, at: NSEvent.mouseLocation, in: nil)
    }

    /// Centers the window on the chosen display (shrunk to fit if needed), then brings it forward there.
    @objc func moveToDisplay(_ item: NSMenuItem) {
        let id = CGWindowID(item.tag)
        guard let screen = item.representedObject as? NSScreen, let pid = owner(id), let w = axWindow(id, pid: pid), let r = axRect(w) else { return }
        let v = screen.visibleFrame
        var size = CGSize(width: min(r.width, v.width), height: min(r.height, v.height))
        var pos = CGPoint(x: v.midX - size.width / 2, y: NSScreen.screens[0].frame.height - v.midY - size.height / 2)
        AXUIElementSetAttributeValue(w, kAXMinimizedAttribute as CFString, kCFBooleanFalse)
        AXUIElementSetAttributeValue(w, kAXPositionAttribute as CFString, AXValueCreate(.cgPoint, &pos)!)
        AXUIElementSetAttributeValue(w, kAXSizeAttribute as CFString, AXValueCreate(.cgSize, &size)!)
        raiseWindow(pid: pid, windowID: id)
        hide()
    }
}

// MARK: - Setup window

/// Shown on first launch. Stays up until both permissions are granted, then closes itself (and relaunches if needed).
final class Setup: NSObject {
    static let checks: [(name: String, why: String, pane: String, ok: () -> Bool)] = [
        ("Accessibility", "to read the Dock", "Privacy_Accessibility", { AXIsProcessTrusted() }),
        ("Screen Recording", "to capture windows", "Privacy_ScreenCapture", { CGPreflightScreenCaptureAccess() }),
    ]
    let window = NSWindow(contentRect: .zero, styleMask: [.titled], backing: .buffered, defer: false)   // no close button on purpose
    let needsRelaunch = !CGPreflightScreenCaptureAccess()   // Screen Recording only takes effect after a relaunch
    var labels: [NSTextField] = []

    override init() {
        super.init()
        let stack = NSStackView()
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 14
        stack.edgeInsets = NSEdgeInsets(top: 20, left: 20, bottom: 20, right: 20)
        let intro = NSTextField(wrappingLabelWithString: "Dockle needs two permissions. Enable it under each in System Settings; this window closes by itself once both are granted.")
        intro.preferredMaxLayoutWidth = 400
        stack.addArrangedSubview(intro)
        for (i, c) in Self.checks.enumerated() {
            let row = NSStackView()
            row.spacing = 12
            let label = NSTextField(labelWithString: "")
            labels.append(label)
            let button = NSButton(title: "Open \(c.name) Settings", target: self, action: #selector(open(_:)))
            button.tag = i
            row.addArrangedSubview(label)
            row.addArrangedSubview(button)
            stack.addArrangedSubview(row)
        }
        refresh()
        window.contentView = stack
        window.setContentSize(stack.fittingSize)
        window.title = "Set up Dockle"
        window.level = .floating
        window.center()
        NSApp.activate()
        window.makeKeyAndOrderFront(nil)
        Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [self] t in
            refresh()
            if Self.checks.allSatisfy({ $0.ok() }) { t.invalidate(); done() }
        }
    }

    func refresh() {
        for (c, label) in zip(Self.checks, labels) { label.stringValue = "\(c.ok() ? "✅" : "❌")  \(c.name) (\(c.why))" }
    }

    @objc func open(_ sender: NSButton) {
        NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.preference.security?\(Self.checks[sender.tag].pane)")!)
    }

    func done() {
        window.orderOut(nil)
        guard needsRelaunch else { return }
        let relaunch = Process()
        relaunch.executableURL = URL(fileURLWithPath: "/bin/sh")
        relaunch.arguments = ["-c", "sleep 1; open '\(Bundle.main.bundlePath)'"]
        try? relaunch.run()
        NSApp.terminate(nil)
    }
}

// MARK: - Main

let app = NSApplication.shared
app.setActivationPolicy(.accessory)
AXIsProcessTrustedWithOptions([kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true] as CFDictionary)
CGRequestScreenCaptureAccess()
NSLog("Dockle start: accessibility=%d screenRecording=%d", AXIsProcessTrusted(), CGPreflightScreenCaptureAccess())
let setup = Setup.checks.allSatisfy { $0.ok() } ? nil : Setup()   // first launch: guide until both permissions are granted
let status = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
status.button?.image = NSImage(systemSymbolName: "dock.rectangle", accessibilityDescription: "Dockle")
status.menu = NSMenu()
status.menu?.addItem(withTitle: "Quit Dockle", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
let controller = Controller()
app.run()
