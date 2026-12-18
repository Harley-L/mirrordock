// MirrorDock — mirrors the live macOS Dock onto every display the real Dock isn't on.
//
// Design goals: exact (reads the real Dock via Accessibility), fast (clicks go straight to the
// real Dock item), and cheap (event-driven; fully dormant with a single display).
import AppKit
import ApplicationServices

func log(_ s: String) { FileHandle.standardError.write("mirrordock: \(s)\n".data(using: .utf8)!) }

let dockLevel = NSWindow.Level(rawValue: Int(CGWindowLevelForKey(.dockWindow)))

extension NSScreen {
    var displayID: CGDirectDisplayID { deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as! CGDirectDisplayID }
}

func display(containing r: CGRect) -> CGDirectDisplayID? {
    var id: CGDirectDisplayID = 0, n: UInt32 = 0
    CGGetDisplaysWithPoint(CGPoint(x: r.midX, y: r.midY), 1, &id, &n)
    return n > 0 ? id : nil
}

/// Height of the primary screen; converts between AppKit (bottom-left) and CG/AX (top-left) coordinates.
var primaryHeight: CGFloat { NSScreen.screens.first?.frame.height ?? 0 }

// MARK: - Live Dock snapshot via Accessibility

enum Kind: String { case app, folder, trash, separator, other }

struct Item {
    let kind: Kind
    let title: String
    let url: URL?
    let running: Bool
    let badge: String?
    let progress: Double?
    let frame: CGRect           // relative to the Dock list (points, top-left origin)
    let element: AXUIElement

    var layoutKey: String { "\(kind.rawValue)|\(url?.path ?? title)|\(frame.minX)|\(frame.width)" }
    var stateKey: String { "\(running)|\(badge ?? "")|\(progress.map { String(format: "%.2f", $0) } ?? "")" }
}

struct Snapshot {
    var items: [Item] = []
    var listFrame: CGRect = .zero     // CG global coords
    var trashFull = false
    var layoutKey: String { items.map(\.layoutKey).joined(separator: ";") + "#\(listFrame.size)" }
    var stateKey: String { items.map(\.stateKey).joined(separator: ";") + "#\(trashFull)" }
    var hasProgress: Bool { items.contains { ($0.progress ?? -1) >= 0 && ($0.progress ?? 1) < 1 } }
}

/// Reads the Dock's AX tree and reports structural changes (items added/removed) as they happen.
final class DockReader {
    var onStructureChange: (() -> Void)?
    private var app: AXUIElement?
    private var pid: pid_t = 0
    private var observer: AXObserver?
    private let attrs = ["AXSubrole", "AXTitle", "AXURL", "AXIsApplicationRunning",
                         "AXStatusLabel", "AXProgressValue", "AXFrame"] as CFArray

    private func ensureApp() -> AXUIElement? {
        guard let dock = NSRunningApplication.runningApplications(withBundleIdentifier: "com.apple.dock").first else { return nil }
        if dock.processIdentifier != pid {
            stopObserving()
            pid = dock.processIdentifier
            let a = AXUIElementCreateApplication(pid)
            AXUIElementSetMessagingTimeout(a, 0.25)
            app = a
            startObserving(a)
        }
        return app
    }

    private func startObserving(_ a: AXUIElement) {
        var obs: AXObserver?
        guard AXObserverCreate(pid, { _, _, _, refcon in
            Unmanaged<DockReader>.fromOpaque(refcon!).takeUnretainedValue().onStructureChange?()
        }, &obs) == .success, let obs else { return }
        let me = Unmanaged.passUnretained(self).toOpaque()
        AXObserverAddNotification(obs, a, kAXCreatedNotification as CFString, me)
        AXObserverAddNotification(obs, a, kAXUIElementDestroyedNotification as CFString, me)
        CFRunLoopAddSource(CFRunLoopGetMain(), AXObserverGetRunLoopSource(obs), .defaultMode)
        observer = obs
    }

    func stopObserving() {
        if let o = observer { CFRunLoopRemoveSource(CFRunLoopGetMain(), AXObserverGetRunLoopSource(o), .defaultMode) }
        observer = nil; app = nil; pid = 0
    }

    func read() -> Snapshot? {
        guard let app = ensureApp() else { return nil }
        var v: AnyObject?
        guard AXUIElementCopyAttributeValue(app, kAXChildrenAttribute as CFString, &v) == .success,
              let kids = v as? [AXUIElement],
              let list = kids.first(where: { str($0, kAXRoleAttribute) == kAXListRole }) else { return nil }
        var snap = Snapshot()
        if AXUIElementCopyAttributeValue(list, "AXFrame" as CFString, &v) == .success, let v {
            AXValueGetValue(v as! AXValue, .cgRect, &snap.listFrame)
        }
        guard AXUIElementCopyAttributeValue(list, kAXChildrenAttribute as CFString, &v) == .success,
              let children = v as? [AXUIElement] else { return nil }
        snap.items.reserveCapacity(children.count)
        for c in children {
            var vals: CFArray?
            guard AXUIElementCopyMultipleAttributeValues(c, attrs, [], &vals) == .success,
                  let a = vals as? [AnyObject], a.count == 7 else { continue }
            let kind: Kind = switch a[0] as? String {
                case "AXApplicationDockItem": .app
                case "AXFolderDockItem": .folder
                case "AXTrashDockItem": .trash
                case "AXSeparatorDockItem": .separator
                default: .other
            }
            var f = CGRect.zero
            if CFGetTypeID(a[6]) == AXValueGetTypeID() { AXValueGetValue(a[6] as! AXValue, .cgRect, &f) }
            // Every tile spans the list vertically; only a launch bounce lifts one. Pin y to the
            // baseline so a read taken mid-bounce can't leave an icon stuck in the air.
            f.origin.x -= snap.listFrame.minX; f.origin.y = 0
            let badge = (a[4] as? String).flatMap { $0.isEmpty ? nil : $0 }
            snap.items.append(Item(kind: kind, title: a[1] as? String ?? "", url: a[2] as? URL,
                                   running: (a[3] as? Bool) ?? false, badge: badge,
                                   progress: (a[5] as? NSNumber)?.doubleValue, frame: f, element: c))
        }
        snap.trashFull = Icons.trashFull()
        return snap.items.isEmpty ? nil : snap
    }

    private func str(_ e: AXUIElement, _ a: String) -> String? {
        var v: AnyObject?; AXUIElementCopyAttributeValue(e, a as CFString, &v); return v as? String
    }
}

// MARK: - Icons (pre-rendered to fixed-size bitmaps: low memory, cheap redraws)

enum Icons {
    private static var cache: [String: NSImage] = [:]
    static var scale: CGFloat = 2

    static func bitmap(_ key: String, size: CGFloat, source: () -> NSImage) -> NSImage {
        let k = "\(key)@\(size)"
        if let i = cache[k] { return i }
        let px = Int(ceil(size * scale))
        guard let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: px, pixelsHigh: px, bitsPerSample: 8,
                                         samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                                         colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0) else { return source() }
        rep.size = NSSize(width: size, height: size)
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
        NSGraphicsContext.current?.imageInterpolation = .high
        source().draw(in: NSRect(x: 0, y: 0, width: size, height: size))
        NSGraphicsContext.restoreGraphicsState()
        let img = NSImage(size: rep.size); img.addRepresentation(rep)
        cache[k] = img
        return img
    }
    static func file(_ path: String, size: CGFloat) -> NSImage {
        bitmap(path, size: size) { NSWorkspace.shared.icon(forFile: path) }
    }
    static func trash(full: Bool, size: CGFloat) -> NSImage {
        bitmap(full ? "#trashfull" : "#trash", size: size) {
            NSImage(named: full ? NSImage.trashFullName : NSImage.trashEmptyName) ?? NSWorkspace.shared.icon(for: .folder)
        }
    }
    static func trashFull() -> Bool {
        guard let d = opendir(NSHomeDirectory() + "/.Trash") else { return false }
        defer { closedir(d) }
        while let e = readdir(d) {
            let name = withUnsafePointer(to: e.pointee.d_name) { String(cString: UnsafeRawPointer($0).assumingMemoryBound(to: CChar.self)) }
            if name != "." && name != ".." && name != ".DS_Store" { return true }
        }
        return false
    }
    static func purge() { cache.removeAll(keepingCapacity: true) }

    /// Newest items in a folder by date added, like a Dock stack.
    static func recent(in folder: URL, limit: Int) -> [URL] {
        let keys: [URLResourceKey] = [.addedToDirectoryDateKey, .creationDateKey]
        guard let urls = try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: keys,
                                                                       options: [.skipsHiddenFiles]) else { return [] }
        func d(_ u: URL) -> Date {
            let r = try? u.resourceValues(forKeys: Set(keys)); return r?.addedToDirectoryDate ?? r?.creationDate ?? .distantPast
        }
        return Array(urls.map { ($0, d($0)) }.sorted { $0.1 > $1.1 }.prefix(limit).map(\.0))
    }
}

// MARK: - Cursor clamp: keeps the real Dock from hopping onto mirrored displays

/// 2pt-tall bands along the *outer* parts of mirrored displays' bottom edges (CG coords).
/// Stretches that border another display are left out so the cursor can cross into it.
/// Read on the tap thread, written on main, so access goes through a lock.
private let clampLock = NSLock()
private var _clampRects: [CGRect] = []
var clampRects: [CGRect] {
    get { clampLock.lock(); defer { clampLock.unlock() }; return _clampRects }
    set { clampLock.lock(); _clampRects = newValue; clampLock.unlock() }
}

func outerBottomBands(_ ids: [CGDirectDisplayID]) -> [CGRect] {
    var active = [CGDirectDisplayID](repeating: 0, count: 16), n: UInt32 = 0
    CGGetActiveDisplayList(16, &active, &n)
    let all = active.prefix(Int(n)).map { ($0, CGDisplayBounds($0)) }
    var bands: [CGRect] = []
    for id in ids {
        let d = CGDisplayBounds(id)
        var open: [(CGFloat, CGFloat)] = [(d.minX, d.maxX)]
        for (oid, o) in all where oid != id && abs(o.minY - d.maxY) < 1 {
            open = open.flatMap { seg -> [(CGFloat, CGFloat)] in
                let lo = max(seg.0, o.minX), hi = min(seg.1, o.maxX)
                guard lo < hi else { return [seg] }
                return [(seg.0, lo), (hi, seg.1)].filter { $0.0 < $0.1 }
            }
        }
        bands += open.map { CGRect(x: $0.0, y: d.maxY - 2, width: $0.1 - $0.0, height: 2) }
    }
    return bands
}
var clampTap: CFMachPort?

/// The tap runs on its own thread so main-thread work (AX reads of the Dock, window
/// fitting) can never stall the pointer. It only rewrites the event's location: at the
/// HID level that moves the cursor directly, with none of the hitching that
/// CGWarpMouseCursorPosition causes when it's called on every event along the edge.
func setClamp(enabled: Bool) {
    if enabled && clampTap == nil {
        let ready = DispatchSemaphore(value: 0)
        let thread = Thread {
            let mask = [CGEventType.mouseMoved, .leftMouseDragged, .rightMouseDragged, .otherMouseDragged]
                .reduce(CGEventMask(0)) { $0 | (1 << $1.rawValue) }
            clampTap = CGEvent.tapCreate(tap: .cghidEventTap, place: .headInsertEventTap, options: .defaultTap,
                                         eventsOfInterest: mask, callback: { _, type, event, _ in
                if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
                    if let t = clampTap { CGEvent.tapEnable(tap: t, enable: true) }
                    return Unmanaged.passUnretained(event)
                }
                var p = event.location
                for r in clampRects where p.y > r.minY && p.y < r.maxY && p.x >= r.minX && p.x < r.maxX {
                    p.y = r.minY
                    event.location = p
                    break
                }
                return Unmanaged.passUnretained(event)
            }, userInfo: nil)
            if let t = clampTap {
                CFRunLoopAddSource(CFRunLoopGetCurrent(), CFMachPortCreateRunLoopSource(nil, t, 0), .commonModes)
            }
            ready.signal()
            if clampTap != nil { CFRunLoopRun() }
        }
        thread.name = "mirrordock.clamp"
        thread.qualityOfService = .userInteractive
        thread.start()
        ready.wait()
    }
    if let t = clampTap { CGEvent.tapEnable(tap: t, enable: enabled) }
}

// MARK: - Window fitter: keeps windows on mirrored displays clear of the mirror Dock

struct Zone {
    let bounds: CGRect      // display bounds, CG coords
    let top: CGFloat        // top of usable area (below menu bar), CG
    let reserve: CGFloat    // height reserved at the bottom for the mirror Dock
    var bottom: CGFloat { bounds.maxY }
    var dockTop: CGFloat { bounds.maxY - reserve }
}

final class WindowFitter {
    var zones: [Zone] = [] { didSet { if active { sweep() } } }
    private var active = false
    private var observers: [pid_t: AXObserver] = [:]
    private var pending: [AXUIElement] = []
    private var flushScheduled = false
    private var wsTokens: [NSObjectProtocol] = []
    private let ownPid = ProcessInfo.processInfo.processIdentifier

    func start() {
        guard !active else { return }
        active = true
        for a in NSWorkspace.shared.runningApplications where a.activationPolicy == .regular { attach(a.processIdentifier) }
        let nc = NSWorkspace.shared.notificationCenter
        wsTokens = [
            nc.addObserver(forName: NSWorkspace.didLaunchApplicationNotification, object: nil, queue: .main) { [weak self] n in
                if let a = n.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication,
                   a.activationPolicy == .regular { self?.attach(a.processIdentifier) }
            },
            nc.addObserver(forName: NSWorkspace.didTerminateApplicationNotification, object: nil, queue: .main) { [weak self] n in
                if let a = n.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication { self?.detach(a.processIdentifier) }
            },
        ]
        sweep()
    }

    func stop() {
        guard active else { return }
        active = false
        wsTokens.forEach { NSWorkspace.shared.notificationCenter.removeObserver($0) }
        wsTokens = []
        for pid in Array(observers.keys) { detach(pid) }
        pending = []
    }

    private func attach(_ pid: pid_t) {
        guard pid != ownPid, observers[pid] == nil else { return }
        var obs: AXObserver?
        guard AXObserverCreate(pid, { _, element, _, refcon in
            Unmanaged<WindowFitter>.fromOpaque(refcon!).takeUnretainedValue().enqueue(element)
        }, &obs) == .success, let obs else { return }
        let appEl = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(appEl, 0.2)
        let me = Unmanaged.passUnretained(self).toOpaque()
        for n in [kAXWindowCreatedNotification, kAXWindowMovedNotification, kAXWindowResizedNotification] {
            AXObserverAddNotification(obs, appEl, n as CFString, me)
        }
        CFRunLoopAddSource(CFRunLoopGetMain(), AXObserverGetRunLoopSource(obs), .defaultMode)
        observers[pid] = obs
    }

    private func detach(_ pid: pid_t) {
        guard let o = observers.removeValue(forKey: pid) else { return }
        CFRunLoopRemoveSource(CFRunLoopGetMain(), AXObserverGetRunLoopSource(o), .defaultMode)
    }

    /// Coalesces bursts (live drags fire dozens of events/sec) into one pass after the mouse is released.
    private func enqueue(_ w: AXUIElement) {
        if !pending.contains(where: { CFEqual($0, w) }) { pending.append(w) }
        scheduleFlush(after: 0.12)
    }
    private func scheduleFlush(after d: Double) {
        guard !flushScheduled else { return }
        flushScheduled = true
        DispatchQueue.main.asyncAfter(deadline: .now() + d) { [weak self] in
            guard let self else { return }
            self.flushScheduled = false
            if NSEvent.pressedMouseButtons != 0 { self.scheduleFlush(after: 0.1); return }
            let batch = self.pending; self.pending = []
            batch.forEach(self.fit)
        }
    }

    private func sweep() {
        guard !zones.isEmpty else { return }
        for pid in observers.keys {
            var v: AnyObject?
            let appEl = AXUIElementCreateApplication(pid)
            AXUIElementSetMessagingTimeout(appEl, 0.2)
            if AXUIElementCopyAttributeValue(appEl, kAXWindowsAttribute as CFString, &v) == .success,
               let wins = v as? [AXUIElement] { wins.forEach(fit) }
        }
    }

    private static let fitAttrs = [kAXPositionAttribute, kAXSizeAttribute, kAXSubroleAttribute, "AXFullScreen"] as CFArray

    private func fit(_ w: AXUIElement) {
        guard !zones.isEmpty else { return }
        var vals: CFArray?
        guard AXUIElementCopyMultipleAttributeValues(w, Self.fitAttrs, [], &vals) == .success,
              let a = vals as? [AnyObject], a.count == 4,
              (a[2] as? String) == (kAXStandardWindowSubrole as String),
              (a[3] as? Bool) != true,
              CFGetTypeID(a[0]) == AXValueGetTypeID(), CFGetTypeID(a[1]) == AXValueGetTypeID() else { return }
        var p = CGPoint.zero, s = CGSize.zero
        AXValueGetValue(a[0] as! AXValue, .cgPoint, &p)
        AXValueGetValue(a[1] as! AXValue, .cgSize, &s)
        let f = CGRect(origin: p, size: s)
        guard let z = zones.first(where: { f.midX >= $0.bounds.minX && f.midX < $0.bounds.maxX
                                            && f.minY >= $0.bounds.minY - 1 && f.minY < $0.bounds.maxY }),
              z.reserve > 0 else { return }

        let H = z.bottom - z.top
        func near(_ a: CGFloat, _ b: CGFloat) -> Bool { abs(a - b) <= 1.5 }
        let yGrid = [z.top, z.top + H / 2, z.bottom], xGrid = [z.bounds.minX, z.bounds.midX, z.bounds.maxX]
        let onY = { (y: CGFloat) in yGrid.contains { near($0, y) } }
        let onX = { (x: CGFloat) in xGrid.contains { near($0, x) } }

        var newMinY = f.minY, newMaxY = f.maxY
        if onY(f.minY) && onY(f.maxY) && onX(f.minX) && onX(f.maxX) && f.height >= H / 2 - 2 {
            // Tiled / zoomed window (full, halves, quarters): re-tile into the area above the mirror Dock.
            let k = (H - z.reserve) / H
            newMinY = z.top + (f.minY - z.top) * k
            newMaxY = z.top + (f.maxY - z.top) * k
        } else if near(f.maxY, z.bottom) && f.minY < z.dockTop - 80 {
            // Window stretched to the screen bottom (e.g. resized down): stop it at the Dock.
            newMaxY = z.dockTop
        } else { return }

        guard abs(newMinY - f.minY) > 0.5 || abs(newMaxY - f.maxY) > 0.5 else { return }
        var np = CGPoint(x: f.minX, y: round(newMinY)), ns = CGSize(width: f.width, height: round(newMaxY) - round(newMinY))
        if let pv = AXValueCreate(.cgPoint, &np), abs(np.y - f.minY) > 0.5 {
            AXUIElementSetAttributeValue(w, kAXPositionAttribute as CFString, pv)
        }
        if let sv = AXValueCreate(.cgSize, &ns) { AXUIElementSetAttributeValue(w, kAXSizeAttribute as CFString, sv) }
    }
}

// MARK: - Hover label

final class LabelPanel: NSPanel {
    let field = NSTextField(labelWithString: "")
    init() {
        super.init(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: true)
        isOpaque = false; backgroundColor = .clear; hasShadow = true; ignoresMouseEvents = true
        level = NSWindow.Level(rawValue: dockLevel.rawValue + 1)
        collectionBehavior = [.canJoinAllSpaces, .stationary, .ignoresCycle, .transient]
        let bg = NSVisualEffectView()
        bg.material = .toolTip; bg.state = .active; bg.wantsLayer = true
        bg.layer?.cornerRadius = 8; bg.layer?.masksToBounds = true
        field.font = .systemFont(ofSize: 13)
        field.translatesAutoresizingMaskIntoConstraints = false
        bg.addSubview(field)
        NSLayoutConstraint.activate([field.centerXAnchor.constraint(equalTo: bg.centerXAnchor),
                                     field.centerYAnchor.constraint(equalTo: bg.centerYAnchor)])
        contentView = bg
    }
    func show(_ text: String, above r: NSRect) {
        field.stringValue = text
        let w = ceil(field.intrinsicContentSize.width) + 22, h: CGFloat = 28
        setFrame(NSRect(x: round(r.midX - w / 2), y: r.maxY + 6, width: w, height: h), display: true)
        orderFrontRegardless()
    }
}
let label = LabelPanel()

// MARK: - Tile view

final class TileView: NSView {
    var item: Item
    var trashFull: Bool
    let iconSize: CGFloat
    var pressed = false { didSet { if pressed != oldValue { needsDisplay = true } } }
    private var stackIcons: [NSImage] = []

    init(item: Item, trashFull: Bool, iconSize: CGFloat) {
        self.item = item; self.trashFull = trashFull; self.iconSize = iconSize
        super.init(frame: item.frame)
        wantsLayer = true
        layerContentsRedrawPolicy = .onSetNeedsDisplay
        addTrackingArea(NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect], owner: self))
        if item.kind == .folder, let u = item.url {
            let s = iconSize * 0.92
            stackIcons = Icons.recent(in: u, limit: 3).reversed().map { Icons.file($0.path, size: s) }
            if stackIcons.isEmpty { stackIcons = [Icons.file(u.path, size: s)] }
        }
    }
    required init?(coder: NSCoder) { fatalError() }

    func update(_ it: Item, trashFull tf: Bool) {
        let changed = it.stateKey != item.stateKey || (item.kind == .trash && tf != trashFull)
        item = it; trashFull = tf
        if changed { needsDisplay = true }
    }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override var isFlipped: Bool { true }

    var iconRect: NSRect {
        NSRect(x: round((bounds.width - iconSize) / 2), y: round(bounds.height * 0.09), width: iconSize, height: iconSize)
    }

    override func draw(_ dirtyRect: NSRect) {
        let r = iconRect
        func put(_ img: NSImage, _ rect: NSRect) {
            img.draw(in: rect, from: .zero, operation: .sourceOver, fraction: 1, respectFlipped: true, hints: nil)
        }
        switch item.kind {
        case .folder:
            let inner = r.insetBy(dx: r.width * 0.04, dy: r.width * 0.04)
            for (i, img) in stackIcons.enumerated() {
                put(img, inner.offsetBy(dx: 0, dy: -CGFloat(stackIcons.count - 1 - i) * r.height * 0.05))
            }
        case .trash: put(Icons.trash(full: trashFull, size: iconSize), r)
        default: if let u = item.url { put(Icons.file(u.path, size: iconSize), r) }
        }
        if pressed {
            NSColor.black.withAlphaComponent(0.4).setFill()
            r.fill(using: .sourceAtop)
        }
        if let p = item.progress, p >= 0, p < 1 {
            let bar = NSRect(x: r.minX + r.width * 0.12, y: r.maxY - r.height * 0.16, width: r.width * 0.76, height: max(5, r.height * 0.075))
            let rad = bar.height / 2
            NSColor.black.withAlphaComponent(0.35).setFill(); NSBezierPath(roundedRect: bar, xRadius: rad, yRadius: rad).fill()
            var done = bar; done.size.width *= p
            NSColor.white.setFill(); NSBezierPath(roundedRect: done, xRadius: rad, yRadius: rad).fill()
        }
        if let b = item.badge { drawBadge(b, icon: r) }
        if item.running {
            let d: CGFloat = 4, y = r.maxY + (bounds.height - r.maxY) / 2 - d / 2
            NSColor.labelColor.withAlphaComponent(0.8).setFill()
            NSBezierPath(ovalIn: NSRect(x: bounds.midX - d / 2, y: y, width: d, height: d)).fill()
        }
    }

    private func drawBadge(_ text: String, icon r: NSRect) {
        let h = round(r.height * 0.34)
        let str = NSAttributedString(string: text, attributes: [.font: NSFont.systemFont(ofSize: h * 0.62, weight: .medium),
                                                               .foregroundColor: NSColor.white])
        let ss = str.size(), w = max(h, ceil(ss.width) + h * 0.5)
        let rect = NSRect(x: r.maxX - w + r.width * 0.06, y: r.minY - r.height * 0.04, width: w, height: h)
        NSColor.systemRed.setFill()
        NSBezierPath(roundedRect: rect, xRadius: h / 2, yRadius: h / 2).fill()
        str.draw(at: NSPoint(x: rect.midX - ss.width / 2, y: rect.midY - ss.height / 2))
    }

    // Interaction
    override func mouseEntered(with e: NSEvent) {
        guard let w = window, !item.title.isEmpty else { return }
        label.show(item.title, above: w.convertToScreen(convert(bounds, to: nil)))
    }
    override func mouseExited(with e: NSEvent) { label.orderOut(nil); pressed = false }
    override func mouseDown(with e: NSEvent) {
        if e.modifierFlags.contains(.control) { rightMouseDown(with: e); return }
        pressed = true
    }
    override func mouseUp(with e: NSEvent) {
        guard pressed else { return }
        pressed = false
        guard bounds.contains(convert(e.locationInWindow, from: nil)) else { return }
        switch item.kind {
        case .folder: showStack()
        case .app where e.modifierFlags.contains(.option):
            if let a = runningApp, a.isActive { a.hide() } else { press() }
        default: press()
        }
    }

    var runningApp: NSRunningApplication? {
        guard let u = item.url?.standardizedFileURL else { return nil }
        return NSWorkspace.shared.runningApplications.first { $0.bundleURL?.standardizedFileURL == u }
    }

    private func showStack() {
        guard let folder = item.url else { return }
        label.orderOut(nil)
        let m = NSMenu()
        for u in Icons.recent(in: folder, limit: 25) {
            let mi = m.addItem(withTitle: FileManager.default.displayName(atPath: u.path), action: #selector(openURL(_:)), keyEquivalent: "")
            mi.target = self; mi.representedObject = u
            mi.image = Icons.file(u.path, size: 32)
        }
        if !m.items.isEmpty { m.addItem(.separator()) }
        let o = m.addItem(withTitle: "Open in Finder", action: #selector(openURL(_:)), keyEquivalent: "")
        o.target = self; o.representedObject = folder
        m.popUp(positioning: nil, at: NSPoint(x: 0, y: -6), in: self)
    }

    override func rightMouseDown(with e: NSEvent) {
        label.orderOut(nil)
        pressed = false
        // Exact menu: snapshot the real Dock's menu for this item (app-specific items, windows, Options…).
        if let nodes = DockMenu.snapshot(item.element, app: item.kind == .app ? runningApp : nil), !nodes.isEmpty,
           let w = window {
            let m = DockMenu.build(nodes, target: self, action: #selector(pickReal(_:)))
            // Same placement as the real Dock: left edge 8pt left of the tile, bottom 7pt above it.
            let tile = w.convertToScreen(convert(bounds, to: nil))
            m.popUp(positioning: nil, at: NSPoint(x: tile.minX - 8, y: tile.maxY + 7 + m.size.height), in: nil)
            return
        }
        fallbackMenu(e)
    }

    @objc func pickReal(_ s: NSMenuItem) {
        guard let pick = s.representedObject as? DockMenu.Pick else { return }
        let element = item.element
        // Let our menu finish closing before driving the real one.
        DispatchQueue.main.async { DockMenu.press(element, pick) }
    }

    private func fallbackMenu(_ e: NSEvent) {
        let m = NSMenu()
        @discardableResult func add(_ t: String, _ s: Selector) -> NSMenuItem {
            let i = m.addItem(withTitle: t, action: s, keyEquivalent: ""); i.target = self; return i
        }
        switch item.kind {
        case .app:
            if let a = runningApp {
                add(a.isHidden ? "Show" : "Hide", #selector(toggleHide))
                m.addItem(.separator())
                add("Quit", #selector(quit))
                let f = add("Force Quit", #selector(forceQuit)); f.isAlternate = true; f.keyEquivalentModifierMask = .option
                m.addItem(.separator())
            } else {
                add("Open", #selector(press)); m.addItem(.separator())
            }
            add("Show in Finder", #selector(reveal))
        case .folder:
            add("Open \"\(item.title)\"", #selector(press))
            add("Show in Finder", #selector(reveal))
        case .trash: add("Open", #selector(press))
        default: return
        }
        NSMenu.popUpContextMenu(m, with: e, for: self)
    }
    @objc func openURL(_ s: NSMenuItem) { if let u = s.representedObject as? URL { NSWorkspace.shared.open(u) } }
    /// Delegates to the real Dock item, so behaviour (launch, activate, unminimize) is identical.
    @objc func press() {
        if AXUIElementPerformAction(item.element, kAXPressAction as CFString) != .success, let u = item.url {
            NSWorkspace.shared.open(u)
        }
    }
    @objc func toggleHide() { guard let a = runningApp else { return }; if a.isHidden { a.unhide() } else { a.hide() } }
    @objc func quit() { runningApp?.terminate() }
    @objc func forceQuit() { runningApp?.forceTerminate() }
    @objc func reveal() { if let u = item.url { NSWorkspace.shared.activateFileViewerSelecting([u]) } }
}

// MARK: - Real Dock menus (mirrored via Accessibility)

enum DockMenu {
    struct Node {
        let title: String
        let enabled: Bool
        let mark: String?
        let identifier: String?
        let alternate: Bool
        var children: [Node]
        let path: [Int]
        var isWindow = false
        var isSeparator: Bool { title.isEmpty && !enabled && children.isEmpty }
        /// Section headers ("Profiles", "Sort by", "Assign To") are the only titled leaf items without an action identifier.
        var isHeader: Bool { !title.isEmpty && identifier == nil && children.isEmpty }
    }
    final class Pick: NSObject {
        let path: [Int], title: String
        init(_ path: [Int], _ title: String) { self.path = path; self.title = title }
    }

    private static let attrs = ["AXTitle", "AXEnabled", "AXMenuItemMarkChar", "AXMenuItemCmdModifiers",
                                "AXFrame", "AXChildren", "AXIdentifier"] as CFArray

    /// Opens the real Dock menu (it appears on the real Dock's display), waits up to ~120 ms for it.
    static func open(_ el: AXUIElement) -> AXUIElement? {
        guard AXUIElementPerformAction(el, "AXShowMenu" as CFString) == .success else { return nil }
        for _ in 0..<60 {
            var v: AnyObject?
            if AXUIElementCopyAttributeValue(el, "AXShownMenuUIElement" as CFString, &v) == .success, let v {
                return (v as! AXUIElement)
            }
            usleep(2000)
        }
        return nil
    }

    static func close(_ menu: AXUIElement) { AXUIElementPerformAction(menu, kAXCancelAction as CFString) }

    static func children(_ e: AXUIElement) -> [AXUIElement] {
        var v: AnyObject?
        AXUIElementCopyAttributeValue(e, kAXChildrenAttribute as CFString, &v)
        return v as? [AXUIElement] ?? []
    }

    static func read(_ menu: AXUIElement, path: [Int] = []) -> [Node] {
        var out: [Node] = []
        var prevY: CGFloat = -1
        for (i, k) in children(menu).enumerated() {
            var vals: CFArray?
            guard AXUIElementCopyMultipleAttributeValues(k, attrs, [], &vals) == .success,
                  let a = vals as? [AnyObject], a.count == 7 else { continue }
            var f = CGRect.zero
            if CFGetTypeID(a[4]) == AXValueGetTypeID() { AXValueGetValue(a[4] as! AXValue, .cgRect, &f) }
            let mods = (a[3] as? NSNumber)?.intValue ?? 0
            // Option-alternates (Hide Others, Force Quit) share their primary's frame and carry the option modifier.
            let alternate = (mods & 2) != 0 && abs(f.minY - prevY) < 0.5
            prevY = f.minY
            var kids: [Node] = []
            if let sub = (a[5] as? [AXUIElement])?.first { kids = read(sub, path: path + [i]) }
            out.append(Node(title: a[0] as? String ?? "", enabled: (a[1] as? Bool) ?? true,
                            mark: (a[2] as? String).flatMap { $0.isEmpty ? nil : $0 },
                            identifier: a[6] as? String, alternate: alternate, children: kids, path: path + [i]))
        }
        return out
    }

    /// The Dock lists an app's windows first. Treat that first section as windows when it carries the
    /// current-window mark or matches one of the app's window titles (Chrome appends " - Google Chrome - …").
    static func tagWindows(_ nodes: inout [Node], windowTitles: [String]) {
        guard let end = nodes.firstIndex(where: \.isSeparator), end > 0 else { return }
        let section = nodes[..<end]
        guard !section.contains(where: { $0.isHeader || !$0.children.isEmpty }) else { return }
        let matches = section.contains { n in n.mark != nil || windowTitles.contains { $0 == n.title || $0.hasPrefix(n.title + " ") } }
        guard matches else { return }
        for i in 0..<end { nodes[i].isWindow = true }
    }

    /// Open → read → cancel. The real menu is visible only for a few frames, on the other display.
    static func snapshot(_ el: AXUIElement, app: NSRunningApplication?) -> [Node]? {
        guard let menu = open(el) else { return nil }
        var nodes = read(menu)
        close(menu)
        if let app { tagWindows(&nodes, windowTitles: windowTitles(app)) }
        return nodes
    }

    static func windowTitles(_ app: NSRunningApplication) -> [String] {
        let a = AXUIElementCreateApplication(app.processIdentifier)
        AXUIElementSetMessagingTimeout(a, 0.1)
        var v: AnyObject?
        guard AXUIElementCopyAttributeValue(a, kAXWindowsAttribute as CFString, &v) == .success,
              let wins = v as? [AXUIElement] else { return [] }
        return wins.compactMap { w in
            var t: AnyObject?; AXUIElementCopyAttributeValue(w, kAXTitleAttribute as CFString, &t); return t as? String
        }
    }

    private static let windowIcon: NSImage? = {
        let cfg = NSImage.SymbolConfiguration(pointSize: 13, weight: .regular)
        let i = NSImage(systemSymbolName: "macwindow", accessibilityDescription: nil)?.withSymbolConfiguration(cfg)
        i?.isTemplate = true
        return i
    }()

    private static func markImage(_ s: String) -> NSImage {
        let str = NSAttributedString(string: s, attributes: [.font: NSFont.menuFont(ofSize: 0), .foregroundColor: NSColor.labelColor])
        let sz = str.size()
        let img = NSImage(size: sz, flipped: false) { _ in str.draw(at: .zero); return true }
        img.isTemplate = true
        return img
    }

    static func build(_ nodes: [Node], target: AnyObject, action: Selector) -> NSMenu {
        let m = NSMenu()
        m.autoenablesItems = false
        for n in nodes {
            if n.isSeparator { m.addItem(.separator()); continue }
            if n.isHeader { m.addItem(NSMenuItem.sectionHeader(title: n.title)); continue }
            let mi = NSMenuItem(title: n.title, action: n.children.isEmpty ? action : nil, keyEquivalent: "")
            mi.target = target
            mi.isEnabled = n.enabled
            mi.representedObject = Pick(n.path, n.title)
            if n.isWindow { mi.image = windowIcon }
            if let mark = n.mark {
                mi.state = .on
                if mark != "✓" { mi.onStateImage = markImage(mark) }
            }
            if n.alternate {
                m.items.last?.keyEquivalentModifierMask = []
                mi.keyEquivalentModifierMask = .option
                mi.isAlternate = true
            }
            if !n.children.isEmpty { mi.submenu = build(n.children, target: target, action: action) }
            m.addItem(mi)
        }
        return m
    }

    /// Re-opens the real menu and presses the chosen item, so the app's own handler runs.
    static func press(_ el: AXUIElement, _ pick: Pick) {
        guard let menu = open(el) else { return }
        var level = menu
        for (depth, idx) in pick.path.enumerated() {
            let kids = children(level)
            guard idx < kids.count else { close(menu); return }
            let k = kids[idx]
            if depth == pick.path.count - 1 {
                var t: AnyObject?
                AXUIElementCopyAttributeValue(k, kAXTitleAttribute as CFString, &t)
                guard (t as? String) == pick.title else { close(menu); return }   // menu changed underneath us
                if AXUIElementPerformAction(k, kAXPressAction as CFString) != .success { close(menu) }
                return
            }
            guard let sub = children(k).first else { close(menu); return }
            level = sub
        }
    }
}

final class SeparatorView: NSView {
    override func draw(_ dirtyRect: NSRect) {
        NSColor.labelColor.withAlphaComponent(0.22).setFill()
        NSRect(x: round(bounds.midX) - 0.5, y: bounds.height * 0.16, width: 1, height: bounds.height * 0.62).fill()
    }
}
final class FlippedView: NSView { override var isFlipped: Bool { true } }

// MARK: - Dock panel (one per mirrored screen)

final class DockPanel: NSPanel {
    let screenRef: NSScreen
    private let glass: NSView
    private var tiles: [TileView] = []
    private(set) var scale: CGFloat = 1

    init(screen: NSScreen) {
        screenRef = screen
        if #available(macOS 26.0, *) { glass = NSGlassEffectView() } else {
            let v = NSVisualEffectView(); v.material = .hudWindow; v.state = .active; v.wantsLayer = true; glass = v
        }
        super.init(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        isOpaque = false; backgroundColor = .clear; hasShadow = false
        level = dockLevel
        collectionBehavior = [.canJoinAllSpaces, .stationary, .ignoresCycle]
        becomesKeyOnlyIfNeeded = true
        isReleasedWhenClosed = false
        animationBehavior = .none
        contentView = glass
    }

    func layout(_ snap: Snapshot, bottomGap: CGFloat, iconSize: CGFloat) {
        let lw = snap.listFrame.width, lh = snap.listFrame.height
        scale = min(1, (screenRef.frame.width - 16) / lw)
        let content = FlippedView(frame: NSRect(x: 0, y: 0, width: lw, height: lh))
        tiles = []
        for it in snap.items {
            if it.kind == .separator { content.addSubview(SeparatorView(frame: it.frame)); continue }
            let t = TileView(item: it, trashFull: snap.trashFull, iconSize: iconSize)
            tiles.append(t); content.addSubview(t)
        }
        let w = round(lw * scale), h = round(lh * scale)
        content.setFrameSize(NSSize(width: w, height: h))
        content.setBoundsSize(NSSize(width: lw, height: lh))
        let radius = round(h * 0.3)
        if #available(macOS 26.0, *), let g = glass as? NSGlassEffectView {
            g.cornerRadius = radius; g.contentView = content
        } else {
            glass.layer?.cornerRadius = radius; glass.layer?.masksToBounds = true
            glass.subviews.forEach { $0.removeFromSuperview() }; glass.addSubview(content)
        }
        let sf = screenRef.frame
        setFrame(NSRect(x: round(sf.midX - w / 2), y: sf.minY + round(bottomGap * scale), width: w, height: h), display: true)
    }

    func update(_ snap: Snapshot) {
        let items = snap.items.filter { $0.kind != .separator }
        guard items.count == tiles.count else { return }
        for (t, it) in zip(tiles, items) { t.update(it, trashFull: snap.trashFull) }
    }
}

// MARK: - Controller

final class Controller: NSObject, NSApplicationDelegate {
    let reader = DockReader()
    let fitter = WindowFitter()
    var panels: [CGDirectDisplayID: DockPanel] = [:]
    var active = false
    var realDock: CGDirectDisplayID?
    var lastLayout = "", lastState = "", lastScreens = ""
    var pollTimer: Timer?
    var readScheduled = false
    var wsTokens: [NSObjectProtocol] = []

    func applicationDidFinishLaunching(_ n: Notification) {
        reader.onStructureChange = { [weak self] in self?.scheduleRead(0.03) }
        NotificationCenter.default.addObserver(forName: NSApplication.didChangeScreenParametersNotification,
                                               object: nil, queue: .main) { [weak self] _ in self?.evaluate() }
        waitForAccessibility()
    }

    func waitForAccessibility() {
        if AXIsProcessTrustedWithOptions([kAXTrustedCheckOptionPrompt.takeUnretainedValue(): true] as CFDictionary) {
            log("running"); evaluate(); return
        }
        log("waiting for Accessibility permission")
        Timer.scheduledTimer(withTimeInterval: 2, repeats: true) { [weak self] t in
            if AXIsProcessTrusted() { t.invalidate(); log("running"); self?.evaluate() }
        }
    }

    /// Active only while 2+ displays are connected; otherwise everything is torn down.
    func evaluate() {
        guard AXIsProcessTrusted() else { return }
        let want = NSScreen.screens.count >= 2
        if want && !active { start() } else if !want && active { stop() } else if active { lastScreens = ""; tick() }
    }

    func start() {
        active = true
        Icons.scale = NSScreen.screens.map(\.backingScaleFactor).max() ?? 2
        let nc = NSWorkspace.shared.notificationCenter
        wsTokens = [NSWorkspace.didLaunchApplicationNotification, NSWorkspace.didTerminateApplicationNotification].map { name in
            nc.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                self?.scheduleRead(0.05); self?.scheduleRead(0.5, force: true)
            }
        }
        fitter.start()
        setClamp(enabled: true)
        schedulePoll(2)
        log("active (\(NSScreen.screens.count) displays)")
        tick()
    }

    func stop() {
        active = false
        pollTimer?.invalidate(); pollTimer = nil
        wsTokens.forEach { NSWorkspace.shared.notificationCenter.removeObserver($0) }; wsTokens = []
        reader.stopObserving()
        fitter.stop(); fitter.zones = []
        setClamp(enabled: false); clampRects = []
        panels.values.forEach { $0.orderOut(nil) }; panels = [:]
        label.orderOut(nil)
        Icons.purge()
        realDock = nil; lastLayout = ""; lastState = ""; lastScreens = ""
        log("dormant (single display)")
    }

    func schedulePoll(_ interval: TimeInterval) {
        if let t = pollTimer, t.timeInterval == interval { return }
        pollTimer?.invalidate()
        let t = Timer(timeInterval: interval, repeats: true) { [weak self] _ in self?.tick() }
        t.tolerance = interval * 0.25
        RunLoop.main.add(t, forMode: .common)
        pollTimer = t
    }

    func scheduleRead(_ delay: Double, force: Bool = false) {
        guard active, force || !readScheduled else { return }
        if !force { readScheduled = true }
        DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
            if !force { self?.readScheduled = false }
            self?.tick()
        }
    }

    func tick() {
        guard active, let snap = reader.read() else { return }
        let dock = display(containing: snap.listFrame) ?? CGMainDisplayID()
        let screens = NSScreen.screens.map { "\($0.displayID):\($0.frame):\($0.visibleFrame)" }.joined(separator: ",")

        if dock != realDock || screens != lastScreens {
            realDock = dock; lastScreens = screens; lastLayout = ""
            panels.values.forEach { $0.orderOut(nil) }
            panels = [:]
            for s in NSScreen.screens where s.displayID != dock { panels[s.displayID] = DockPanel(screen: s) }
            clampRects = outerBottomBands(Array(panels.keys))
            log("real Dock on display \(dock); mirroring on \(panels.keys.sorted())")
        }

        let layout = snap.layoutKey, state = snap.stateKey
        if layout != lastLayout {
            let dockBounds = CGDisplayBounds(dock)
            let gap = max(0, dockBounds.maxY - snap.listFrame.maxY)
            let iconSize = CGFloat((CFPreferencesCopyAppValue("tilesize" as CFString, "com.apple.dock" as CFString) as? NSNumber)?.doubleValue ?? 64)
            for p in panels.values { p.layout(snap, bottomGap: gap, iconSize: iconSize); p.orderFrontRegardless() }
            lastLayout = layout; lastState = state
            updateZones(dock: dock)
        } else if state != lastState {
            panels.values.forEach { $0.update(snap) }
            lastState = state
        }
        schedulePoll(snap.hasProgress ? 0.5 : 2)
    }

    /// Reserve the same bottom inset macOS reserves for the real Dock (scaled with the mirror).
    func updateZones(dock: CGDirectDisplayID) {
        // Reserve up to the top of the mirror Dock itself, so windows never tuck under it.
        let ph = primaryHeight
        fitter.zones = panels.values.map { p in
            let s = p.screenRef
            return Zone(bounds: CGDisplayBounds(s.displayID), top: ph - s.visibleFrame.maxY,
                        reserve: ceil(p.frame.maxY - s.frame.minY))
        }
    }
}

let app = NSApplication.shared
let controller = Controller()
app.delegate = controller
app.setActivationPolicy(.accessory)
app.run()
