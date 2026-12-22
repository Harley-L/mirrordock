// MirrorDock — mirrors the live macOS Dock onto every display the real Dock isn't on.
//
// Design goals: exact (reads the real Dock via Accessibility), fast (clicks go straight to the
// real Dock item), and cheap (event-driven; fully dormant with a single display).
import AppKit
import ApplicationServices
import QuickLookThumbnailing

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

/// Launching, opening and pressing real Dock items can block for a while, so they never run on the main thread.
let actionQueue = DispatchQueue(label: "local.mirrordock.actions", qos: .userInteractive)
func openAsync(_ u: URL) { actionQueue.async { NSWorkspace.shared.open(u) } }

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
        // A fresh variable per call: these functions overwrite the out-parameter without releasing what was in it.
        var frameRef: AnyObject?, childrenRef: AnyObject?
        if AXUIElementCopyAttributeValue(list, "AXFrame" as CFString, &frameRef) == .success, let frameRef {
            AXValueGetValue(frameRef as! AXValue, .cgRect, &snap.listFrame)
        }
        guard AXUIElementCopyAttributeValue(list, kAXChildrenAttribute as CFString, &childrenRef) == .success,
              let children = childrenRef as? [AXUIElement] else { return nil }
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
    /// The Dock's own artwork. Names ending in "2" are the dark variants.
    static func dockArt(_ name: String, dark: Bool, size: CGFloat) -> NSImage? {
        let n = dark ? name + "2" : name, dir = "/System/Library/CoreServices/Dock.app/Contents/Resources/"
        guard cache["#\(n)@\(size)"] != nil || FileManager.default.fileExists(atPath: dir + n + "@2x.png") else { return nil }
        return bitmap("#" + n, size: size) { NSImage(contentsOfFile: dir + n + "@2x.png") ?? NSImage() }
    }
    static func trash(full: Bool, dark: Bool, size: CGFloat) -> NSImage {
        dockArt(full ? "s-trashfull" : "s-trashempty", dark: dark, size: size) ?? bitmap(full ? "#trashfull" : "#trash", size: size) {
            NSImage(named: full ? NSImage.trashFullName : NSImage.trashEmptyName) ?? NSWorkspace.shared.icon(for: .folder)
        }
    }
    /// The Dock publishes its own Trash state. Reading ~/.Trash needs Full Disk Access, so that's only a fallback.
    static func trashFull() -> Bool {
        let dock = "com.apple.dock" as CFString
        CFPreferencesAppSynchronize(dock)
        if let v = CFPreferencesCopyAppValue("trash-full" as CFString, dock) as? NSNumber { return v.boolValue }
        guard let d = opendir(NSHomeDirectory() + "/.Trash") else { return false }
        defer { closedir(d) }
        while let e = readdir(d) {
            let name = withUnsafePointer(to: e.pointee.d_name) { String(cString: UnsafeRawPointer($0).assumingMemoryBound(to: CChar.self)) }
            if name != "." && name != ".." && name != ".DS_Store" { return true }
        }
        return false
    }
    static func purge() { cache.removeAll(keepingCapacity: true) }

    /// Quick Look preview in icon style, as the Dock shows in stacks. Returns what is available now (cached
    /// preview or plain file icon) and calls `ready` later if a real preview turns up.
    static func preview(_ url: URL, size: CGFloat, ready: @escaping (NSImage) -> Void) -> NSImage {
        let stamp = (try? url.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate?.timeIntervalSince1970 ?? 0
        let key = "ql:\(url.path):\(stamp)@\(size)"
        if let i = cache[key] { return i }
        let req = QLThumbnailGenerator.Request(fileAt: url, size: CGSize(width: size, height: size), scale: scale, representationTypes: .thumbnail)
        req.iconMode = true
        QLThumbnailGenerator.shared.generateBestRepresentation(for: req) { rep, _ in
            guard let cg = rep?.cgImage else { return }
            DispatchQueue.main.async {
                // Centre in a square so every caller can treat it like an icon.
                let img = bitmap(key, size: size) {
                    NSImage(size: NSSize(width: size, height: size), flipped: false) { r in
                        let k = min(r.width / CGFloat(cg.width), r.height / CGFloat(cg.height))
                        let w = CGFloat(cg.width) * k, h = CGFloat(cg.height) * k
                        NSGraphicsContext.current?.cgContext.draw(cg, in: CGRect(x: (r.width - w) / 2, y: (r.height - h) / 2, width: w, height: h))
                        return true
                    }
                }
                ready(img)
            }
        }
        return file(url.path, size: size)
    }
}

// MARK: - Stack settings and contents

/// The Dock's per-folder options (Sort by / Display as / View content as).
struct StackPrefs {
    var arrangement = 2     // 1 name, 2 date added, 3 date modified, 4 date created, 5 kind
    var asFolder = false
    var view = 0            // 0 automatic, 1 fan, 2 grid, 3 list

    init(_ folder: URL) {
        let others = CFPreferencesCopyAppValue("persistent-others" as CFString, "com.apple.dock" as CFString) as? [[String: Any]] ?? []
        for o in others {
            guard let d = o["tile-data"] as? [String: Any], let f = d["file-data"] as? [String: Any],
                  let str = f["_CFURLString"] as? String,
                  (str.hasPrefix("file:") ? URL(string: str) : URL(fileURLWithPath: str))?.standardizedFileURL.path == folder.standardizedFileURL.path
            else { continue }
            func n(_ k: String, _ def: Int) -> Int { (d[k] as? NSNumber)?.intValue ?? def }
            arrangement = n("arrangement", 2); asFolder = n("displayas", 0) == 1; view = n("showas", 0)
            return
        }
    }

    func contents(of folder: URL) -> [URL] {
        let keys: Set<URLResourceKey> = [.addedToDirectoryDateKey, .creationDateKey, .contentModificationDateKey, .localizedTypeDescriptionKey]
        guard let urls = try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: Array(keys),
                                                                       options: [.skipsHiddenFiles]) else { return [] }
        func byName(_ a: URL, _ b: URL) -> Bool { a.lastPathComponent.localizedStandardCompare(b.lastPathComponent) == .orderedAscending }
        if arrangement == 1 { return urls.sorted(by: byName) }
        let vals = urls.map { ($0, try? $0.resourceValues(forKeys: keys)) }
        if arrangement == 5 {
            return vals.sorted {
                let c = ($0.1?.localizedTypeDescription ?? "").localizedStandardCompare($1.1?.localizedTypeDescription ?? "")
                return c == .orderedSame ? byName($0.0, $1.0) : c == .orderedAscending
            }.map(\.0)
        }
        return vals.map { u, r -> (URL, Date) in
            let d = switch arrangement {
                case 3: r?.contentModificationDate
                case 4: r?.creationDate
                default: r?.addedToDirectoryDate ?? r?.creationDate
            }
            return (u, d ?? .distantPast)
        }.sorted { $0.1 > $1.1 }.map(\.0)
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
    private var pending: [(window: AXUIElement, resized: Bool)] = []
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
            // Catches apps that turned regular after launch, and windows whose events never arrived.
            nc.addObserver(forName: NSWorkspace.didActivateApplicationNotification, object: nil, queue: .main) { [weak self] n in
                guard let self, let a = n.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication,
                      a.activationPolicy == .regular else { return }
                if self.observers[a.processIdentifier] == nil { self.attach(a.processIdentifier) } else { self.sweep(a.processIdentifier) }
            },
            // AX only lists windows on the current Space, so check again after switching.
            nc.addObserver(forName: NSWorkspace.activeSpaceDidChangeNotification, object: nil, queue: .main) { [weak self] _ in
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { self?.sweep() }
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

    private func attach(_ pid: pid_t, triesLeft: Int = 10) {
        guard active, pid != ownPid, observers[pid] == nil else { return }
        var obs: AXObserver?
        guard AXObserverCreate(pid, { _, element, name, refcon in
            Unmanaged<WindowFitter>.fromOpaque(refcon!).takeUnretainedValue()
                .enqueue(element, resized: (name as String) != kAXWindowMovedNotification)
        }, &obs) == .success, let obs else { return }
        let appEl = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(appEl, 0.2)
        let me = Unmanaged.passUnretained(self).toOpaque()
        for n in [kAXWindowCreatedNotification, kAXWindowMovedNotification, kAXWindowResizedNotification] {
            if AXObserverAddNotification(obs, appEl, n as CFString, me) == .cannotComplete {
                // Still launching: registering now would silently miss every later window event.
                if triesLeft > 0, NSRunningApplication(processIdentifier: pid)?.isTerminated == false {
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { [weak self] in self?.attach(pid, triesLeft: triesLeft - 1) }
                }
                return
            }
        }
        CFRunLoopAddSource(CFRunLoopGetMain(), AXObserverGetRunLoopSource(obs), .defaultMode)
        observers[pid] = obs
        sweep(pid)      // windows that opened before we were listening
    }

    private func detach(_ pid: pid_t) {
        guard let o = observers.removeValue(forKey: pid) else { return }
        CFRunLoopRemoveSource(CFRunLoopGetMain(), AXObserverGetRunLoopSource(o), .defaultMode)
    }

    /// Coalesces bursts (live drags fire dozens of events/sec) into one pass after the mouse is released.
    private func enqueue(_ w: AXUIElement, resized: Bool) {
        if let i = pending.firstIndex(where: { CFEqual($0.window, w) }) {
            if resized { pending[i].resized = true }
        } else { pending.append((w, resized)) }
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
            batch.forEach { self.fit($0.window, resized: $0.resized) }
        }
    }

    private func sweep() { observers.keys.forEach(sweep) }

    private func sweep(_ pid: pid_t) {
        guard active, !zones.isEmpty else { return }
        var v: AnyObject?
        let appEl = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(appEl, 0.2)
        if AXUIElementCopyAttributeValue(appEl, kAXWindowsAttribute as CFString, &v) == .success,
           let wins = v as? [AXUIElement] { wins.forEach { fit($0, resized: false) } }
    }

    private static let fitAttrs = [kAXPositionAttribute, kAXSizeAttribute, kAXSubroleAttribute, "AXFullScreen"] as CFArray

    private func frame(of w: AXUIElement) -> CGRect? {
        var vals: CFArray?
        guard AXUIElementCopyMultipleAttributeValues(w, Self.fitAttrs, [], &vals) == .success,
              let a = vals as? [AnyObject], a.count == 4,
              (a[2] as? String) == (kAXStandardWindowSubrole as String),
              (a[3] as? Bool) != true,
              CFGetTypeID(a[0]) == AXValueGetTypeID(), CFGetTypeID(a[1]) == AXValueGetTypeID() else { return nil }
        var p = CGPoint.zero, s = CGSize.zero
        AXValueGetValue(a[0] as! AXValue, .cgPoint, &p)
        AXValueGetValue(a[1] as! AXValue, .cgSize, &s)
        return CGRect(origin: p, size: s)
    }

    private func setHeight(_ w: AXUIElement, _ width: CGFloat, _ height: CGFloat) {
        var s = CGSize(width: width, height: height)
        if let v = AXValueCreate(.cgSize, &s) { AXUIElementSetAttributeValue(w, kAXSizeAttribute as CFString, v) }
    }

    /// `resized`: the window was created or resized, as opposed to only moved.
    private func fit(_ w: AXUIElement, resized: Bool) {
        guard !zones.isEmpty, let f = frame(of: w) else { return }
        guard let z = zones.first(where: { f.midX >= $0.bounds.minX && f.midX < $0.bounds.maxX
                                            && f.minY >= $0.bounds.minY - 1 && f.minY < $0.bounds.maxY }),
              z.reserve > 0 else { return }

        let H = z.bottom - z.top
        func near(_ a: CGFloat, _ b: CGFloat) -> Bool { abs(a - b) <= 1.5 }
        let yGrid = [z.top, z.top + H / 2, z.bottom], xGrid = [z.bounds.minX, z.bounds.midX, z.bounds.maxX]
        // Terminals and other grid-based apps round their size to whole character cells, so their far edges
        // land several points off the tile lines. Kept below half the reserve so that an already
        // re-tiled half can't be mistaken for an untouched one and shrunk again.
        let slack = min(36, z.reserve * 0.4)
        let endsY = { (y: CGFloat) in yGrid.contains { abs($0 - y) <= slack } }
        let endsX = { (x: CGFloat) in xGrid.contains { abs($0 - x) <= slack } }
        let onY = { (y: CGFloat) in yGrid.contains { near($0, y) } }
        let onX = { (x: CGFloat) in xGrid.contains { near($0, x) } }

        var newMinY = f.minY, newMaxY = f.maxY
        if onY(f.minY) && endsY(f.maxY) && onX(f.minX) && endsX(f.maxX) && f.height >= H / 2 - slack {
            // Tiled / zoomed window (full, halves, quarters): re-tile into the area above the mirror Dock.
            let k = (H - z.reserve) / H
            newMinY = z.top + (f.minY - z.top) * k
            let line = yGrid.min { abs($0 - f.maxY) < abs($1 - f.maxY) }!
            newMaxY = z.top + (line - z.top) * k
        } else if f.maxY > z.dockTop + 1.5 && f.maxY <= z.bottom + slack && f.minY < z.dockTop - 80
                    && (resized || near(f.maxY, z.bottom) || f.height >= H * 0.45) {
            // Bottom edge is behind the Dock: stop it at the Dock. Small windows that were merely dragged
            // there are left alone, as with the real Dock.
            newMaxY = z.dockTop
        } else { return }

        guard abs(newMinY - f.minY) > 0.5 || abs(newMaxY - f.maxY) > 0.5 else { return }
        var np = CGPoint(x: f.minX, y: round(newMinY))
        if let pv = AXValueCreate(.cgPoint, &np), abs(np.y - f.minY) > 0.5 {
            AXUIElementSetAttributeValue(w, kAXPositionAttribute as CFString, pv)
        }
        let limit = round(newMaxY), height = limit - np.y
        setHeight(w, f.width, height)
        // Only edges at the Dock need checking; a top half ending mid-screen is clear either way.
        if limit >= z.dockTop - 1.5 { settle(w, zone: z, asked: height, triesLeft: 3) }
    }

    /// Apps may round the requested height up or refuse it (minimum size). Ask for less, then move the window up.
    private func settle(_ w: AXUIElement, zone z: Zone, asked: CGFloat, triesLeft: Int) {
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) { [weak self] in
            guard let self, self.active, NSEvent.pressedMouseButtons == 0, let f = self.frame(of: w),
                  f.midX >= z.bounds.minX, f.midX < z.bounds.maxX else { return }
            let over = f.maxY - z.dockTop
            guard over > 1.5, f.maxY <= z.bottom + z.reserve else { return }
            if triesLeft > 0 {
                let next = asked - over - 8
                self.setHeight(w, f.width, next)
                self.settle(w, zone: z, asked: next, triesLeft: triesLeft - 1)
            } else {
                var np = CGPoint(x: f.minX, y: max(z.top, f.minY - ceil(over)))
                if np.y < f.minY - 0.5, let pv = AXValueCreate(.cgPoint, &np) {
                    AXUIElementSetAttributeValue(w, kAXPositionAttribute as CFString, pv)
                }
            }
        }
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
    private var stackIcons: [NSImage] = []      // newest first
    private var stackIsPile = false, stackGeneration = 0, reloadPending = false
    private var watcher: DispatchSourceFileSystemObject?
    private var hovering = false, prepared: FanPanel?
    var stackOpen = false { didSet { needsDisplay = true } }

    init(item: Item, trashFull: Bool, iconSize: CGFloat) {
        self.item = item; self.trashFull = trashFull; self.iconSize = iconSize
        super.init(frame: item.frame)
        wantsLayer = true
        layerContentsRedrawPolicy = .onSetNeedsDisplay
        addTrackingArea(NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect], owner: self))
        if item.kind == .folder, let u = item.url { reloadStack(); watch(u) }
    }
    deinit { watcher?.cancel() }

    var dark: Bool { effectiveAppearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua }
    override func viewDidChangeEffectiveAppearance() { needsDisplay = true }

    /// Newest item in front, the next ones peeking out above it. Smaller Docks show fewer, like the real one.
    private func reloadStack() {
        guard let u = item.url else { return }
        let prefs = StackPrefs(u), n = iconSize < 32 ? 1 : iconSize < 48 ? 2 : 3
        let urls = prefs.asFolder ? [] : Array(prefs.contents(of: u).prefix(n))
        stackGeneration += 1
        prepared = nil      // built from the old contents
        let gen = stackGeneration
        needsDisplay = true
        guard !urls.isEmpty else { stackIcons = [Icons.file(u.path, size: iconSize)]; stackIsPile = false; return }
        stackIsPile = true
        stackIcons = urls.enumerated().map { i, f in
            Icons.preview(f, size: iconSize) { [weak self] img in
                guard let self, self.stackGeneration == gen else { return }
                self.stackIcons[i] = img; self.needsDisplay = true
            }
        }
    }

    /// Redraws the pile when the folder's contents change.
    private func watch(_ u: URL) {
        let fd = open(u.path, O_EVTONLY)
        guard fd >= 0 else { return }
        let w = DispatchSource.makeFileSystemObjectSource(fileDescriptor: fd, eventMask: .write, queue: .main)
        w.setEventHandler { [weak self] in
            guard let self, !self.reloadPending else { return }
            self.reloadPending = true
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { [weak self] in self?.reloadPending = false; self?.reloadStack() }
        }
        w.setCancelHandler { close(fd) }
        w.resume()
        watcher = w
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
            if stackOpen, let arrow = Icons.dockArt("s-pileArrow", dark: dark, size: iconSize) { put(arrow, r); break }
            if !stackIsPile { stackIcons.first.map { put($0, r) }; break }
            // The Dock's own layout, on a 128-unit canvas: each older item is inset 6 and raised 18 more.
            let u = r.width / 128
            for (i, img) in stackIcons.enumerated().reversed() {
                let inset = CGFloat(i + 1) * 6, side = 128 - inset * 2, up = CGFloat(i) * 18
                put(img, NSRect(x: r.minX + inset * u, y: r.maxY - (up + side) * u, width: side * u, height: side * u))
            }
        case .trash: put(Icons.trash(full: trashFull, dark: dark, size: iconSize), r)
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
        guard item.kind == .folder else { return }
        hovering = true
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.03) { [weak self] in
            guard let self, self.hovering, !self.stackOpen, self.prepared == nil else { return }
            self.prepared = self.makeFan()
        }
    }
    override func mouseExited(with e: NSEvent) { label.orderOut(nil); pressed = false; hovering = false; prepared = nil }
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

    /// Builds the fan without showing it (done on hover, so a click only has to animate). Nil if this folder uses a menu.
    private func makeFan() -> FanPanel? {
        guard let folder = item.url, let w = window, let screen = w.screen else { return nil }
        let prefs = StackPrefs(folder)
        guard prefs.view <= 1 else { return nil }
        let icon = w.convertToScreen(convert(iconRect, to: nil)), fits = FanPanel.capacity(screen: screen, tileTop: icon.maxY)
        let all = prefs.contents(of: folder)
        // "Automatic" uses a fan only when everything fits.
        guard fits >= 2, prefs.view == 1 || all.count + 1 <= fits else { return nil }
        return FanPanel(folder: folder, items: all, capacity: fits, from: icon, on: screen, tile: self)
    }

    private func showStack() {
        guard let folder = item.url else { return }
        label.orderOut(nil)
        let ready = prepared
        prepared = nil
        if let fan = ready ?? makeFan() { fan.present(); return }
        let all = StackPrefs(folder).contents(of: folder)
        let m = NSMenu()
        for u in all.prefix(25) {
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
        DispatchQueue.main.async { actionQueue.async { DockMenu.press(element, pick) } }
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
    @objc func openURL(_ s: NSMenuItem) { if let u = s.representedObject as? URL { openAsync(u) } }
    /// Delegates to the real Dock item, so behaviour (launch, activate, unminimize) is identical.
    @objc func press() {
        let element = item.element, url = item.url
        actionQueue.async {
            if AXUIElementPerformAction(element, kAXPressAction as CFString) != .success, let url { NSWorkspace.shared.open(url) }
        }
    }
    @objc func toggleHide() { guard let a = runningApp else { return }; if a.isHidden { a.unhide() } else { a.hide() } }
    @objc func quit() { runningApp?.terminate() }
    @objc func forceQuit() { runningApp?.forceTerminate() }
    @objc func reveal() { if let u = item.url { NSWorkspace.shared.activateFileViewerSelecting([u]) } }
}

// MARK: - Fan (the Dock's "View content as: Fan")

/// One fanned item: icon, soft shadow and name capsule. The whole view tilts along the arc.
final class FanItemView: NSView, NSDraggingSource {
    let url: URL            // what a click opens (the folder itself for the "in Finder" item)
    let isFinderItem: Bool
    private let shadowView = NSImageView(), iconView = NSImageView()
    private var disc: NSView?
    private let capsule: NSView
    private weak var panel: FanPanel?
    private var downAt: NSPoint?
    private static let shadowArt = NSImage(contentsOfFile: "/System/Library/CoreServices/Dock.app/Contents/Resources/stackitemshadow.png")
    private static let finderArt: NSImage? = {
        let art = NSImage(contentsOfFile: "/System/Library/CoreServices/Dock.app/Contents/Resources/openinfinder@2x.png")
            ?? NSImage(systemSymbolName: "arrowshape.turn.up.right.circle", accessibilityDescription: nil)
        art?.size = NSSize(width: side, height: side); art?.isTemplate = true
        return art
    }()
    static let side: CGFloat = 64, textGap: CGFloat = 5, inset: CGFloat = 13, maxText: CGFloat = 500

    /// The name, drawn once. Live text would be re-rasterised at a new size on every animation frame, and
    /// CoreGraphics keeps all those glyph bitmaps in a process-wide cache (tens of MB) that is never given back.
    private static func textImage(_ title: String) -> NSImage {
        let style = NSMutableParagraphStyle(); style.lineBreakMode = .byTruncatingMiddle
        let str = NSAttributedString(string: title, attributes: [.font: NSFont.systemFont(ofSize: 13), .foregroundColor: NSColor.black,
                                                                 .paragraphStyle: style])
        let full = str.size(), size = NSSize(width: min(maxText, ceil(full.width)), height: ceil(full.height))
        let img = NSImage(size: size)
        if let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: Int(ceil(size.width * Icons.scale)), pixelsHigh: Int(ceil(size.height * Icons.scale)),
                                      bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                                      colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0) {
            rep.size = size
            NSGraphicsContext.saveGraphicsState()
            NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
            str.draw(with: NSRect(origin: .zero, size: size), options: [.usesLineFragmentOrigin, .truncatesLastVisibleLine])
            NSGraphicsContext.restoreGraphicsState()
            img.addRepresentation(rep)
        }
        img.isTemplate = true
        return img
    }

    static func glass(_ content: NSView, radius: CGFloat) -> NSView {
        if #available(macOS 26.0, *) {
            let g = NSGlassEffectView(); g.cornerRadius = radius; g.contentView = content; return g
        }
        let v = NSVisualEffectView(); v.material = .hudWindow; v.state = .active; v.wantsLayer = true
        v.layer?.cornerRadius = radius; v.layer?.masksToBounds = true; v.addSubview(content); return v
    }

    init(url: URL, title: String, isFinderItem: Bool, panel: FanPanel) {
        self.url = url; self.isFinderItem = isFinderItem; self.panel = panel
        let text = Self.textImage(title), h = Self.inset * 2
        let content = NSView(frame: NSRect(x: 0, y: 0, width: text.size.width + h, height: h))
        let name = NSImageView(frame: NSRect(x: Self.inset, y: round((h - text.size.height) / 2), width: text.size.width, height: text.size.height))
        name.image = text; name.contentTintColor = .labelColor; name.imageScaling = .scaleAxesIndependently
        content.addSubview(name)
        capsule = Self.glass(content, radius: Self.inset)
        super.init(frame: NSRect(x: 0, y: 0, width: Self.side, height: Self.side))
        wantsLayer = true
        clipsToBounds = false

        let sh = Self.side * 1.5
        shadowView.frame = NSRect(x: (Self.side - sh) / 2, y: (Self.side - sh) / 2 - 15, width: sh, height: sh)
        shadowView.image = Self.shadowArt
        shadowView.imageScaling = .scaleAxesIndependently
        shadowView.alphaValue = 0.4
        iconView.frame = bounds
        iconView.imageScaling = .scaleProportionallyUpOrDown
        if isFinderItem {
            let d = glassDisc(); disc = d; addSubview(d)
            iconView.image = Self.finderArt; iconView.contentTintColor = .labelColor
        } else {
            addSubview(shadowView)
            iconView.image = Icons.preview(url, size: Self.side) { [weak self] in self?.iconView.image = $0 }
        }
        addSubview(iconView)
        capsule.frame = NSRect(x: -Self.textGap - content.frame.width, y: (Self.side - h) / 2, width: content.frame.width, height: h)
        addSubview(capsule)
        setAccessibilityElement(true); setAccessibilityRole(.button); setAccessibilityLabel(title)
    }
    required init?(coder: NSCoder) { fatalError() }

    private func glassDisc() -> NSView {
        let d = Self.glass(NSView(), radius: 28); d.frame = NSRect(x: 4, y: 4, width: 56, height: 56); return d
    }
    override func accessibilityPerformPress() -> Bool { panel?.choose(self, reveal: false); return true }

    var labelAlpha: CGFloat { get { capsule.alphaValue } set { capsule.alphaValue = newValue } }

    /// Icons and capsules are both clickable; the capsule lies outside `bounds`.
    override func hitTest(_ p: NSPoint) -> NSView? {
        let q = superview.map { convert(p, from: $0) } ?? p
        return bounds.contains(q) || capsule.frame.contains(q) ? self : nil
    }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override func mouseDown(with e: NSEvent) { downAt = e.locationInWindow; iconView.alphaValue = 0.6 }
    override func mouseUp(with e: NSEvent) {
        iconView.alphaValue = 1
        guard downAt != nil, let sv = superview else { return }
        downAt = nil
        guard hitTest(sv.convert(e.locationInWindow, from: nil)) != nil else { return }
        panel?.choose(self, reveal: e.modifierFlags.contains(.command))
    }
    override func mouseDragged(with e: NSEvent) {
        guard !isFinderItem, let d = downAt, hypot(e.locationInWindow.x - d.x, e.locationInWindow.y - d.y) > 4 else { return }
        downAt = nil; iconView.alphaValue = 1
        let i = NSDraggingItem(pasteboardWriter: url as NSURL)
        i.setDraggingFrame(bounds, contents: iconView.image)
        beginDraggingSession(with: [i], event: e, source: self)
    }
    func draggingSession(_ s: NSDraggingSession, sourceOperationMaskFor c: NSDraggingContext) -> NSDragOperation {
        c == .outsideApplication ? [.copy, .move, .link, .generic, .delete] : []
    }
    func draggingSession(_ s: NSDraggingSession, willBeginAt p: NSPoint) { panel?.ignoresMouseEvents = true }
    func draggingSession(_ s: NSDraggingSession, endedAt p: NSPoint, operation: NSDragOperation) { panel?.dismiss() }
}

/// Items sit 64pt apart on a circle of radius 3000 that leaves the tile vertically and leans right,
/// each tilted to match: the same construction (and constants) as the real Dock.
final class FanPanel: NSPanel {
    static var current: FanPanel?
    private static let radius: CGFloat = 3000, step: CGFloat = 64, first: CGFloat = 78, base: CGFloat = 11

    private var views: [FanItemView] = []       // bottom to top
    private let highlight = NSView()
    private var selected: Int?
    private weak var tile: TileView?
    private let folder: URL
    private let icon: NSRect                    // the tile's icon, in panel coordinates
    private var link: CADisplayLink?
    private var startTime: CFTimeInterval = 0
    private var opening = true, closing = false
    private var monitor: Any?

    /// How many items, including "in Finder", fit above the Dock.
    static func capacity(screen: NSScreen, tileTop: CGFloat) -> Int {
        Int(((screen.visibleFrame.maxY - tileTop) * 0.8).rounded(.down) / step)
    }

    init(folder: URL, items: [URL], capacity: Int, from icon: NSRect, on screen: NSScreen, tile: TileView) {
        self.folder = folder; self.tile = tile
        self.icon = icon.offsetBy(dx: -screen.frame.minX, dy: -screen.frame.minY)
        super.init(contentRect: screen.frame, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        isOpaque = false; hasShadow = false
        backgroundColor = NSColor(white: 0, alpha: 0.005)   // just enough to catch the click that dismisses the fan
        level = NSWindow.Level(rawValue: dockLevel.rawValue + 1)
        collectionBehavior = [.canJoinAllSpaces, .stationary, .ignoresCycle, .transient]
        isReleasedWhenClosed = false
        animationBehavior = .none
        let root = NSView(frame: NSRect(origin: .zero, size: screen.frame.size))
        root.wantsLayer = true
        contentView = root

        highlight.wantsLayer = true
        highlight.layer?.cornerRadius = 6
        highlight.layer?.backgroundColor = NSColor.black.withAlphaComponent(0.25).cgColor
        highlight.frame = NSRect(x: 0, y: 0, width: FanItemView.side + 4, height: FanItemView.side + 4)
        highlight.isHidden = true
        root.addSubview(highlight)

        let shown = items.prefix(items.count + 1 <= capacity ? items.count : capacity - 1)
        views = shown.map { FanItemView(url: $0, title: FileManager.default.displayName(atPath: $0.path), isFinderItem: false, panel: self) }
        let rest = items.count - shown.count
        let more = rest == 0 ? "Open in Finder" : "\(NumberFormatter.localizedString(from: rest as NSNumber, number: .decimal)) More in Finder"
        views.append(FanItemView(url: folder, title: more, isFinderItem: true, panel: self))
        views.reversed().forEach { root.addSubview($0) }    // nearest item on top
        pose(0)
    }

    override var canBecomeKey: Bool { true }

    func present() {
        FanPanel.current?.finish()
        FanPanel.current = self
        tile?.stackOpen = true
        makeKeyAndOrderFront(nil)
        // Clicks on this screen reach the panel; this covers every other window and display.
        monitor = NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown]) { [weak self] _ in self?.dismiss() }
        animate(opening: true)
    }

    /// 0 = piled on the tile, 1 = fully fanned.
    private func pose(_ t: CGFloat) {
        let side = FanItemView.side, x0 = icon.midX.rounded(.down)
        for (i, v) in views.enumerated() {
            let h = (Self.first + CGFloat(i) * Self.step) * t
            let dx = Self.radius - (Self.radius * Self.radius - h * h).squareRoot().rounded(.down)
            let scale = icon.width / side + (1 - icon.width / side) * t
            v.frameCenterRotation = 0
            v.setFrameSize(NSSize(width: side * scale, height: side * scale))
            v.setBoundsSize(NSSize(width: side, height: side))
            v.setFrameOrigin(NSPoint(x: x0 + dx - side * scale / 2, y: icon.midY - Self.base * t + h - side * scale / 2))
            v.frameCenterRotation = -atan(h / (Self.radius - dx)) * 180 / .pi
            v.labelAlpha = t
        }
    }

    private func animate(opening o: Bool) {
        opening = o
        link?.invalidate(); link = nil
        if NSWorkspace.shared.accessibilityDisplayShouldReduceMotion { pose(o ? 1 : 0); if !o { finish() }; return }
        startTime = 0       // the clock starts on the first frame, so a slow start never skips part of the motion
        let l = contentView!.displayLink(target: self, selector: #selector(frameTick))
        l.add(to: .main, forMode: .common)
        link = l
    }

    @objc private func frameTick() {
        let now = CACurrentMediaTime()
        if startTime == 0 { startTime = now }
        let p = min(1, (now - startTime) / 0.25)
        let eased = CGFloat(p * p * (3 - 2 * p))
        pose(opening ? eased : 1 - eased)
        guard p >= 1 else { return }
        link?.invalidate(); link = nil
        if !opening { finish() }
    }

    func dismiss() {
        guard !closing else { return }
        closing = true
        ignoresMouseEvents = true       // the next click belongs to whatever is underneath
        highlight.isHidden = true
        animate(opening: false)
    }

    /// Tears down immediately.
    func finish() {
        closing = true
        link?.invalidate(); link = nil
        if let m = monitor { NSEvent.removeMonitor(m) }
        monitor = nil
        tile?.stackOpen = false
        orderOut(nil)
        if FanPanel.current === self { FanPanel.current = nil }
    }

    func choose(_ v: FanItemView, reveal: Bool) {
        guard !closing else { return }
        dismiss()
        let url = v.url
        if reveal && !v.isFinderItem { actionQueue.async { NSWorkspace.shared.activateFileViewerSelecting([url]) } } else { openAsync(url) }
    }

    override func mouseDown(with e: NSEvent) { dismiss() }
    override func rightMouseDown(with e: NSEvent) { dismiss() }
    override func resignKey() { super.resignKey(); if isVisible { dismiss() } }

    override func keyDown(with e: NSEvent) {
        switch e.keyCode {
        case 53: dismiss()                                                              // esc
        case 126: select(min((selected ?? -1) + 1, views.count - 1))                    // up
        case 125: select(max((selected ?? 1) - 1, 0))                                   // down
        case 36, 76: if let s = selected { choose(views[s], reveal: e.modifierFlags.contains(.command)) }   // return
        default: break
        }
    }

    private func select(_ i: Int) {
        guard link == nil else { return }
        selected = i
        let v = views[i], r = v.frameCenterRotation
        v.frameCenterRotation = 0
        let c = NSPoint(x: v.frame.midX, y: v.frame.midY)
        v.frameCenterRotation = r
        highlight.frameCenterRotation = 0
        highlight.setFrameOrigin(NSPoint(x: c.x - highlight.frame.width / 2, y: c.y - highlight.frame.height / 2))
        highlight.frameCenterRotation = r
        highlight.isHidden = false
    }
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
        FanPanel.current?.finish()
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
