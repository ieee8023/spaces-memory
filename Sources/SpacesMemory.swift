// Spaces Memory — a menu bar app that remembers which windows live in which
// macOS Space, puts them back after a restart, and keeps new windows of pinned
// apps in their Space. Uses only system frameworks (AppKit, Accessibility,
// CoreGraphics, and read-only SkyLight calls for Space membership).
//
// Moving a window between Spaces has no public API, and the private one is
// ignored on current macOS, so a move is done like a person would: hold the
// window's title bar and press ⌃→ / ⌃← to carry it to the next Space.
//
// The decisions (which desktop is which, which window belongs where) live in
// Core.swift; this file talks to the system and draws the panel.

import AppKit
import ApplicationServices
import ServiceManagement
import SwiftUI

// MARK: - SkyLight (read-only Space queries)

private let skylight = dlopen("/System/Library/PrivateFrameworks/SkyLight.framework/SkyLight", RTLD_NOW)
private func sym<T>(_ name: String, _ type: T.Type) -> T { unsafeBitCast(dlsym(skylight, name), to: type) }
private let CGSMainConnectionID = sym("CGSMainConnectionID", (@convention(c) () -> Int32).self)
private let CGSCopyManagedDisplaySpaces = sym("CGSCopyManagedDisplaySpaces", (@convention(c) (Int32) -> Unmanaged<CFArray>).self)
private let CGSCopySpacesForWindows = sym("CGSCopySpacesForWindows", (@convention(c) (Int32, Int32, CFArray) -> Unmanaged<CFArray>).self)

@_silgen_name("_AXUIElementGetWindow")
private func _AXUIElementGetWindow(_ element: AXUIElement, _ id: UnsafeMutablePointer<CGWindowID>) -> AXError

/// A display and its desktops.
struct Display {
    let id: String        // display UUID, or "Main" when all displays share one set of desktops
    let name: String
    let isMain: Bool
    let frame: CGRect     // global coordinates, origin top-left
    let visible: CGRect   // the same without the menu bar and the Dock
    let layout: Layout    // its desktops; `elsewhere` holds the other displays' desktops
}

/// One desktop on one display.
struct Place: Equatable {
    let display: String
    let spaceID: Int
    let number: Int       // position on its display, from 1
    let key: String
}

private func uuid(of display: CGDirectDisplayID) -> String {
    CGDisplayCreateUUIDFromDisplayID(display).map { CFUUIDCreateString(nil, $0.takeRetainedValue()) as String } ?? ""
}

enum Spaces {
    static let conn = CGSMainConnectionID()

    /// Every display with its desktops in Mission Control order, the main display first.
    static func displays() -> [Display] {
        let entries = CGSCopyManagedDisplaySpaces(conn).takeRetainedValue() as? [[String: Any]] ?? []
        let mainUUID = uuid(of: CGMainDisplayID())
        let topHeight = NSScreen.screens.first?.frame.height ?? 0
        var screens: [String: NSScreen] = [:]
        for s in NSScreen.screens {
            if let n = s.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? CGDirectDisplayID { screens[uuid(of: n)] = s }
        }
        var parsed: [(id: String, layout: Layout)] = entries.map { e in
            let current = (e["Current Space"] as? [String: Any])?["ManagedSpaceID"] as? Int ?? 0
            return ((e["Display Identifier"] as? String) ?? "", Layout.parse(spaces: e["Spaces"] as? [[String: Any]] ?? [], current: current))
        }
        let mainIndex = parsed.firstIndex { $0.id == mainUUID } ?? parsed.firstIndex { $0.id == "Main" } ?? 0
        if parsed.indices.contains(mainIndex) { parsed.insert(parsed.remove(at: mainIndex), at: 0) }
        let allKeys = parsed.map { Set($0.layout.desktops.map(\.key)) }
        return parsed.enumerated().map { i, p in
            var layout = p.layout
            layout.elsewhere = allKeys.enumerated().filter { $0.offset != i }.reduce(into: Set()) { $0.formUnion($1.element) }
            let screen = screens[p.id] ?? (i == 0 ? NSScreen.screens.first : nil)
            let frame = screen.map { s in CGRect(x: s.frame.minX, y: topHeight - s.frame.maxY, width: s.frame.width, height: s.frame.height) } ?? .zero
            let visible = screen.map { s in CGRect(x: s.visibleFrame.minX, y: topHeight - s.visibleFrame.maxY,
                                                   width: s.visibleFrame.width, height: s.visibleFrame.height) } ?? .zero
            return Display(id: p.id, name: screen?.localizedName ?? "Display \(i + 1)", isMain: i == 0,
                           frame: frame, visible: visible, layout: layout)
        }
    }

    /// Desktops on the main display.
    static func layout() -> Layout { displays().first?.layout ?? Layout(desktops: [], currentSpaceID: 0) }

    /// The one desktop a window is on, or nil (minimized, on all desktops…).
    static func spaceID(of window: CGWindowID) -> Int? {
        let s = CGSCopySpacesForWindows(conn, 0x7, [window] as CFArray).takeRetainedValue() as? [Int] ?? []
        return s.count == 1 ? s[0] : nil
    }

    /// Desktop number a window is on, or nil (other display, minimized, on all desktops…).
    static func number(of window: CGWindowID, in layout: Layout) -> Int? {
        spaceID(of: window).flatMap(layout.number(ofSpace:))
    }

    /// The display and desktop a window is on.
    static func place(ofWindow w: CGWindowID, in displays: [Display]) -> (Display, Place)? {
        spaceID(of: w).flatMap { place(ofSpace: $0, in: displays) }
    }

    /// The display and desktop of a Space ID.
    static func place(ofSpace id: Int, in displays: [Display]) -> (Display, Place)? {
        for d in displays {
            if let n = d.layout.number(ofSpace: id), let k = d.layout.key(of: n) {
                return (d, Place(display: d.id, spaceID: id, number: n, key: k))
            }
        }
        return nil
    }

    /// Windows on screen now, front to back.
    static func onScreen() -> [Grab.OnScreen] {
        let infos = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] ?? []
        return infos.compactMap { i in
            guard let n = i[kCGWindowNumber as String] as? Int, let layer = i[kCGWindowLayer as String] as? Int,
                  let b = i[kCGWindowBounds as String] as? NSDictionary,
                  let r = CGRect(dictionaryRepresentation: b) else { return nil }
            return Grab.OnScreen(id: UInt32(n), layer: layer, bounds: r)
        }
    }
}

// MARK: - Windows

final class Win {
    let id: CGWindowID
    let ax: AXUIElement
    let pid: pid_t
    let bundle: String
    let appName: String
    var title: String
    init(id: CGWindowID, ax: AXUIElement, pid: pid_t, bundle: String, appName: String, title: String) {
        self.id = id; self.ax = ax; self.pid = pid; self.bundle = bundle; self.appName = appName; self.title = title
    }
    var key: WinKey { WinKey(id: id, bundle: bundle, title: title) }
    var isMinimized: Bool {
        var v: CFTypeRef?
        return AXUIElementCopyAttributeValue(ax, kAXMinimizedAttribute as CFString, &v) == .success && (v as? Bool) == true
    }
    var frame: CGRect? {
        var p: CFTypeRef?, s: CFTypeRef?
        guard AXUIElementCopyAttributeValue(ax, kAXPositionAttribute as CFString, &p) == .success,
              AXUIElementCopyAttributeValue(ax, kAXSizeAttribute as CFString, &s) == .success else { return nil }
        var pt = CGPoint.zero, sz = CGSize.zero
        AXValueGetValue(p as! AXValue, .cgPoint, &pt)
        AXValueGetValue(s as! AXValue, .cgSize, &sz)
        return CGRect(origin: pt, size: sz)
    }
    func setFrame(_ r: CGRect) {
        var pt = r.origin, sz = r.size
        if let p = AXValueCreate(.cgPoint, &pt), let s = AXValueCreate(.cgSize, &sz) {
            AXUIElementSetAttributeValue(ax, kAXPositionAttribute as CFString, p)   // first onto the display,
            AXUIElementSetAttributeValue(ax, kAXSizeAttribute as CFString, s)       // then shrunk to fit,
            AXUIElementSetAttributeValue(ax, kAXPositionAttribute as CFString, p)   // then exactly in place
        }
    }
    var target: MoveTarget {
        MoveTarget(id: id, bundle: bundle, appName: appName, title: title, frame: { self.frame }, raise: {
            NSRunningApplication(processIdentifier: self.pid)?.activate()
            AXUIElementPerformAction(self.ax, kAXRaiseAction as CFString)
        }, setFrame: { self.setFrame($0) })
    }
}

/// Anything that can be carried to another desktop (an app's window, or the self-test window).
struct MoveTarget {
    let id: CGWindowID
    let bundle: String
    let appName: String
    let title: String
    let frame: () -> CGRect?
    let raise: () -> Void
    /// Sets the window's frame directly (app windows, through Accessibility).
    var setFrame: ((CGRect) -> Void)? = nil
}

private func axString(_ e: AXUIElement, _ attr: String) -> String? {
    var v: CFTypeRef?
    return AXUIElementCopyAttributeValue(e, attr as CFString, &v) == .success ? v as? String : nil
}

private let ignoredApps: Set<String> = ["com.apple.finder.Open", "com.apple.dock", "com.apple.systemuiserver"]

/// Standard windows the Accessibility API can see right now, keyed by window id.
func readWindows() -> [CGWindowID: Win] {
    var out: [CGWindowID: Win] = [:]
    for app in NSWorkspace.shared.runningApplications where app.activationPolicy == .regular {
        guard let bundle = app.bundleIdentifier, !ignoredApps.contains(bundle),
              app.processIdentifier != getpid() else { continue }
        let axApp = AXUIElementCreateApplication(app.processIdentifier)
        var v: CFTypeRef?
        AXUIElementCopyAttributeValue(axApp, kAXWindowsAttribute as CFString, &v)
        for w in (v as? [AXUIElement]) ?? [] {
            guard axString(w, kAXSubroleAttribute) == kAXStandardWindowSubrole else { continue }
            var id: CGWindowID = 0
            guard _AXUIElementGetWindow(w, &id) == .success, id != 0 else { continue }
            let title = axString(w, kAXTitleAttribute) ?? ""
            guard !title.isEmpty else { continue }
            out[id] = Win(id: id, ax: w, pid: app.processIdentifier, bundle: bundle,
                          appName: app.localizedName ?? bundle, title: title)
        }
    }
    return out
}

// MARK: - Mission Control (adding a desktop)

/// macOS has no call for adding a desktop, so this does it like a person would:
/// open Mission Control and press "Add Desktop" (the + at the end of a
/// display's row of desktops). Since macOS 27 Mission Control belongs to
/// WindowManager; before that, to the Dock. Its parts have the same identifiers.
enum MissionControl {
    static var owners: [AXUIElement] {
        ["com.apple.WindowManager", "com.apple.dock"].compactMap {
            NSRunningApplication.runningApplications(withBundleIdentifier: $0).first
                .map { AXUIElementCreateApplication($0.processIdentifier) }
        }
    }

    static func children(_ e: AXUIElement) -> [AXUIElement] {
        var v: CFTypeRef?
        AXUIElementCopyAttributeValue(e, kAXChildrenAttribute as CFString, &v)
        return v as? [AXUIElement] ?? []
    }

    static func frame(_ e: AXUIElement) -> CGRect? {
        var p: CFTypeRef?, s: CFTypeRef?
        guard AXUIElementCopyAttributeValue(e, kAXPositionAttribute as CFString, &p) == .success,
              AXUIElementCopyAttributeValue(e, kAXSizeAttribute as CFString, &s) == .success else { return nil }
        var pt = CGPoint.zero, sz = CGSize.zero
        AXValueGetValue(p as! AXValue, .cgPoint, &pt); AXValueGetValue(s as! AXValue, .cgSize, &sz)
        return CGRect(origin: pt, size: sz)
    }

    /// Elements with this identifier, searched breadth-first (window thumbnails are skipped).
    static func find(_ id: String, in roots: [AXUIElement], depth: Int = 4) -> [AXUIElement] {
        var found: [AXUIElement] = [], level = roots
        for _ in 0..<depth where !level.isEmpty {
            var next: [AXUIElement] = []
            for e in level {
                let eid = axString(e, kAXIdentifierAttribute)
                if eid == id { found.append(e) }
                if eid?.hasPrefix("mc") ?? true { next += children(e) }
            }
            level = next
        }
        return found
    }

    static var displays: [AXUIElement] { find("mc.display", in: owners) }
    static var isOpen: Bool { !displays.isEmpty }

    static func toggle() {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/open")
        p.arguments = ["-a", "Mission Control"]
        try? p.run()
    }

    static func wait(until cond: () -> Bool, seconds: Double) async -> Bool {
        for _ in 0..<Int(seconds * 10) {
            if cond() { return true }
            await sleep(0.1)
        }
        return cond()
    }

    /// Open Mission Control, run `body` with the group for the display at
    /// `screen` (global coordinates, origin top-left), and close it again.
    /// Returns an error message, or nil.
    static func withDisplay(_ screen: CGRect, desktops: Int, _ body: (AXUIElement) -> String?) async -> String? {
        if !isOpen { toggle() }
        guard await wait(until: { isOpen }, seconds: 3) else { return "Mission Control didn't open" }
        await sleep(0.4)
        let group = displays.first { frame($0).map { Placement.sameArea($0, screen) } ?? false }
        let error: String?
        if let group {
            // Never act on a row that doesn't look like this display's.
            let shown = find("mc.spaces.list", in: [group]).first.map {
                children($0).filter { axString($0, kAXRoleAttribute) == kAXButtonRole }.count
            } ?? -1
            error = shown == desktops ? body(group)
                : "Mission Control shows \(shown) desktops for that display, expected \(desktops); did nothing"
        } else {
            error = "couldn't find that display in Mission Control"
        }
        await sleep(0.6)
        if isOpen { toggle() }
        _ = await wait(until: { !isOpen }, seconds: 3)
        await sleep(0.3)
        return error
    }

    /// Press "Add Desktop" (the +) for the display at `screen`.
    static func addDesktop(on screen: CGRect, desktops: Int) async -> String? {
        await withDisplay(screen, desktops: desktops) { group in
            guard let add = find("mc.spaces.add", in: [group]).first else { return "couldn't find the Add Desktop button" }
            return AXUIElementPerformAction(add, kAXPressAction as CFString) == .success ? nil : "the Add Desktop button didn't respond"
        }
    }

    /// Remove desktop `number` (counted from 1 on its display) of the display at `screen`.
    static func removeDesktop(_ number: Int, on screen: CGRect, desktops: Int) async -> String? {
        await withDisplay(screen, desktops: desktops) { group in
            guard let list = find("mc.spaces.list", in: [group]).first else { return "couldn't find the row of desktops" }
            let buttons = children(list).filter { axString($0, kAXRoleAttribute) == kAXButtonRole }
            guard buttons.indices.contains(number - 1) else { return "Mission Control shows \(buttons.count) desktops, not \(number)" }
            return AXUIElementPerformAction(buttons[number - 1], "AXRemoveDesktop" as CFString) == .success
                ? nil : "the desktop didn't accept Remove"
        }
    }

    static func actions(_ e: AXUIElement) -> [String] {
        var names: CFArray?
        AXUIElementCopyActionNames(e, &names)
        return names as? [String] ?? []
    }

    /// For development: writes Mission Control's parts (while it is open) to a file.
    static func dump(to path: String) {
        var lines: [String] = []
        func walk(_ e: AXUIElement, _ depth: Int) {
            guard depth < 6 else { return }
            let f = frame(e).map { "\(Int($0.minX)),\(Int($0.minY)) \(Int($0.width))x\(Int($0.height))" } ?? ""
            lines.append(String(repeating: "  ", count: depth)
                + [axString(e, kAXRoleAttribute), axString(e, kAXIdentifierAttribute),
                   axString(e, kAXTitleAttribute), axString(e, kAXDescriptionAttribute)]
                    .map { $0 ?? "-" }.joined(separator: " | ") + " | " + f + " | " + actions(e).joined(separator: ","))
            for c in children(e) where axString(c, kAXRoleAttribute) != "AXDockItem" { walk(c, depth + 1) }
        }
        owners.forEach { walk($0, 0) }
        try? lines.joined(separator: "\n").write(toFile: path, atomically: true, encoding: .utf8)
    }
}

// MARK: - Input simulation

enum Input {
    static let src = CGEventSource(stateID: .hidSystemState)

    static func ctrlArrow(right: Bool) {
        let key: CGKeyCode = right ? 124 : 123
        for down in [true, false] {
            let e = CGEvent(keyboardEventSource: src, virtualKey: key, keyDown: down)
            e?.flags = [.maskControl, .maskSecondaryFn, .maskNumericPad]
            e?.post(tap: .cghidEventTap)
        }
    }

    static func mouse(_ type: CGEventType, _ p: CGPoint) {
        CGEvent(mouseEventSource: src, mouseType: type, mouseCursorPosition: p, mouseButton: .left)?
            .post(tap: .cghidEventTap)
    }
}

func sleep(_ seconds: Double) async { try? await Task.sleep(nanoseconds: UInt64(seconds * 1e9)) }

// MARK: - Log (~/Library/Logs/SpacesMemory.log)

enum Log {
    static let url = URL(fileURLWithPath: NSHomeDirectory() + "/Library/Logs/SpacesMemory.log")
    static let stamp: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter(); f.formatOptions = [.withInternetDateTime]; f.timeZone = .current; return f
    }()

    static func write(_ line: String) {
        let text = "\(stamp.string(from: Date())) \(line)\n"
        if let h = try? FileHandle(forWritingTo: url) {
            h.seekToEndOfFile(); h.write(text.data(using: .utf8)!); try? h.close()
        } else {
            try? text.write(to: url, atomically: true, encoding: .utf8)
        }
    }
}

let savePath = NSHomeDirectory() + "/.spaces-memory.json"

// MARK: - App

@main
final class App: NSObject, NSApplicationDelegate, NSWindowDelegate {
    static func main() {
        // `SpacesMemory --render-overview out.png` draws the README image from sample data and exits.
        if let i = CommandLine.arguments.firstIndex(of: "--render-overview"), i + 1 < CommandLine.arguments.count {
            renderOverview(to: CommandLine.arguments[i + 1])
            return
        }
        let app = NSApplication.shared
        let delegate = App()
        app.delegate = delegate
        app.setActivationPolicy(.accessory)
        app.run()
    }

    var mem = Memory()
    var statusItem: NSStatusItem!
    /// Titles seen per window this session (filled in as you visit desktops).
    var seen: [CGWindowID: Win] = [:]
    var busy = false
    var observers: [pid_t: AXObserver] = [:]
    let model = Model()
    var panel: DropPanel!
    var clickMonitor: Any?
    var keyMonitor: Any?
    /// Where the panel's top-left corner goes, under the menu bar icon.
    var panelAnchor = CGPoint.zero
    /// A menu (right-click menu, ⚙ menu…) is open; the panel must stay open under it.
    var menuOpen = false
    var lastSummary = ""

    func applicationDidFinishLaunching(_ n: Notification) {
        load()
        let layout = Spaces.layout()
        if mem.migrate(to: layout) { Log.write("migrated saved pins to desktop IDs") }
        _ = mem.remember(layout)
        save()
        lastSummary = Self.summary(Spaces.displays())
        Log.write("started; desktops \(lastSummary)")

        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        statusItem.button?.title = "◫"
        statusItem.button?.target = self
        statusItem.button?.action = #selector(togglePanel)
        panel = DropPanel(content: PanelView(model: model, app: self))
        panel.delegate = self

        if !AXIsProcessTrustedWithOptions([kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true] as CFDictionary) {
            Log.write("waiting for Accessibility permission")
        }

        let nc = NSWorkspace.shared.notificationCenter
        nc.addObserver(forName: NSWorkspace.activeSpaceDidChangeNotification, object: nil, queue: .main) { [weak self] _ in
            guard let self else { return }
            if !self.busy { self.closePanel("switched desktop") }
            self.refresh(); self.updateTitle()
        }
        nc.addObserver(forName: NSWorkspace.didLaunchApplicationNotification, object: nil, queue: .main) { [weak self] n in
            if let app = n.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication { self?.observe(app) }
        }
        // Opening a right-click menu can briefly make the app inactive, so
        // close only if it is still inactive a moment later.
        NotificationCenter.default.addObserver(forName: NSApplication.didResignActiveNotification, object: nil, queue: .main) { [weak self] _ in
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) {
                if !NSApp.isActive { self?.closePanel("another app became active") }
            }
        }
        NotificationCenter.default.addObserver(forName: NSMenu.didBeginTrackingNotification, object: nil, queue: .main) { [weak self] _ in
            self?.menuOpen = true
        }
        NotificationCenter.default.addObserver(forName: NSMenu.didEndTrackingNotification, object: nil, queue: .main) { [weak self] _ in
            self?.menuOpen = false
        }
        NSWorkspace.shared.runningApplications.forEach(observe)
        // For development: `swift Tools/debug.swift dump-mission-control <file>` asks the running app
        // to write Mission Control's parts to a file (open Mission Control first). Nothing else can be asked this way.
        DistributedNotificationCenter.default().addObserver(forName: .init("local.spaces-memory.debug"), object: nil, queue: .main) { n in
            guard let parts = (n.object as? String)?.split(separator: " ", maxSplits: 1), parts.count == 2,
                  parts[0] == "dump-mission-control", parts[1].hasPrefix("/") else { return }
            let path = String(parts[1])
            MissionControl.dump(to: path)
        }
        Timer.scheduledTimer(withTimeInterval: 30, repeats: true) { [weak self] _ in self?.refresh() }
        refresh()
        updateTitle()

        // Just logged in? Apps reopen their windows over the first minute or so.
        if ProcessInfo.processInfo.systemUptime < 600 {
            DispatchQueue.main.asyncAfter(deadline: .now() + 45) { self.restore() }
            DispatchQueue.main.asyncAfter(deadline: .now() + 120) { self.restore() }
        }
    }

    // MARK: persistence

    func load() {
        guard let d = FileManager.default.contents(atPath: savePath) else { return }
        do { mem = Memory(store: try Store.decode(d)) }
        catch {
            // Keep the unreadable file instead of overwriting it with an empty one.
            let backup = savePath + ".unreadable"
            try? FileManager.default.removeItem(atPath: backup)
            try? FileManager.default.copyItem(atPath: savePath, toPath: backup)
            Log.write("could not read \(savePath) (\(error)); copied it to \(backup)")
        }
    }

    func save() {
        try? mem.store.encoded().write(to: URL(fileURLWithPath: savePath), options: .atomic)
    }

    // MARK: tracking

    /// Re-read visible windows, keep window→pin bindings, and keep each pin's
    /// title in step with its window, so after a restart (when apps reopen with
    /// their last titles) the pin still recognizes it.
    /// e.g. "1:main 2:93BB | other display 1:9F81 2:8D3D".
    static func summary(_ displays: [Display]) -> String {
        displays.map { ($0.isMain ? "" : "other display ") + $0.layout.summary }.joined(separator: " | ")
    }

    func refresh() {
        let displays = Spaces.displays()
        let layout = displays.first?.layout ?? Layout(desktops: [], currentSpaceID: 0)
        let summary = Self.summary(displays)
        if summary != lastSummary {
            Log.write("desktops changed: \(lastSummary) → \(summary)")
            lastSummary = summary
        }
        guard AXIsProcessTrusted() else { return }
        let live = readWindows()
        let infos = CGWindowListCopyWindowInfo([.optionAll], kCGNullWindowID) as? [[String: Any]] ?? []
        let alive = Set(infos.compactMap { ($0[kCGWindowNumber as String] as? Int).map { UInt32($0) } })
        seen = seen.filter { alive.contains($0.key) }
        mem.prune(alive: alive)
        for (id, w) in live { seen[id] = w }
        var changed = mem.track(seen.values.map(\.key))
        changed = mem.remember(layout) || changed
        if changed { save() }
    }

    // MARK: moving

    /// Carry a window on the current desktop to desktop `target`. You end up on `target`.
    func carry(_ t: MoveTarget, to target: Int, reason: String) async -> Bool {
        let layout = Spaces.layout()
        func done(_ from: Int, _ result: String) {
            Log.write(LogLine.move(reason: reason, app: t.appName, title: t.title, from: from, to: target, result: result))
        }
        guard let from = layout.currentNumber, layout.contains(target) else {
            done(0, "skipped, desktop \(target) not found"); return false
        }
        guard Spaces.number(of: t.id, in: layout) == from else {
            done(from, "skipped, window is not on the current desktop"); return false
        }
        if from == target { return true }

        // With a second display there is a simpler way: put the window on the
        // other display, switch this one to `target`, and put it back.
        let displays = Spaces.displays()
        if let setFrame = t.setFrame, displays.count > 1, let here = displays.first, let f = t.frame() {
            let other = displays[1]
            setFrame(Placement.frame(f, from: here.visible, to: other.visible))
            await sleep(0.3)
            guard Spaces.spaceID(of: t.id) == other.layout.currentSpaceID else {
                setFrame(f)
                done(from, "FAILED, couldn't put it on the other display for a moment"); return false
            }
            await go(to: target)
            setFrame(f)
            await sleep(0.3)
            let at = Spaces.number(of: t.id, in: Spaces.layout())
            let ok = at == target
            done(from, ok ? "ok (via the other display)"
                 : "FAILED via the other display, window is " + (at.map { "on desktop \($0)" } ?? "still on the other display"))
            return ok
        }

        t.raise()
        await sleep(0.35)
        guard let f = t.frame() else { done(from, "skipped, no window frame"); return false }
        let p = Grab.point(bundle: t.bundle, frame: f)
        guard Grab.isSafe(t.id, at: p, in: Spaces.onScreen()) else {
            done(from, "skipped, another window covers its title bar"); return false
        }

        let mouseBack = CGEvent(source: nil)?.location ?? p
        Input.mouse(.leftMouseDown, p)
        await sleep(0.1)
        Input.mouse(.leftMouseDragged, CGPoint(x: p.x + 2, y: p.y))
        await sleep(0.1)
        for _ in 0..<abs(target - from) {
            Input.ctrlArrow(right: target > from)
            await sleep(0.45)
        }
        await sleep(0.4)
        Input.mouse(.leftMouseUp, CGPoint(x: p.x + 2, y: p.y))
        await sleep(0.2)
        CGWarpMouseCursorPosition(mouseBack)
        let after = Spaces.layout()
        let at = Spaces.number(of: t.id, in: after)
        let ok = at == target
        done(from, ok ? "ok" : "FAILED, window is on desktop \(at.map(String.init) ?? "?"), showing desktop \(after.currentNumber.map(String.init) ?? "?")")
        return ok
    }

    /// Switch the main display to desktop `target`.
    func go(to target: Int) async {
        let main = Spaces.displays().first
        guard let main, let id = main.layout.spaceID(of: target) else { return }
        _ = await show(Place(display: main.id, spaceID: id, number: target, key: main.layout.key(of: target) ?? ""))
    }

    /// Switch a display to one of its desktops. ⌃← / ⌃→ act on the display
    /// under the pointer, so the pointer is put on that display first.
    @discardableResult
    func show(_ p: Place) async -> Bool {
        func now() -> Display? { Spaces.displays().first { $0.id == p.display } }
        guard let d = now(), let to = d.layout.number(ofSpace: p.spaceID) else { return false }
        if d.layout.currentSpaceID == p.spaceID { return true }
        let pointer = CGEvent(source: nil)?.location ?? .zero
        if !d.frame.isEmpty && !d.frame.contains(pointer) {
            Input.mouse(.mouseMoved, CGPoint(x: d.frame.midX, y: d.frame.midY))
            await sleep(0.15)
        }
        // Switching several desktops takes a while to show up, so wait for it;
        // if it ends up on the wrong one (a press was missed), press again from there.
        for _ in 0..<2 {
            guard var at = now()?.layout.currentNumber else { break }
            while at != to {
                Input.ctrlArrow(right: to > at)
                at += to > at ? 1 : -1
                await sleep(0.45)
            }
            for _ in 0..<20 {
                await sleep(0.1)
                if now()?.layout.currentSpaceID == p.spaceID { await sleep(0.2); return true }
            }
        }
        Log.write("could not switch \(d.isMain ? "the main display" : d.name) to desktop \(to)"
                  + " (it shows desktop \(now()?.layout.currentNumber.map(String.init) ?? "?"))")
        return false
    }

    /// Put a window (on a desktop showing on `from`) onto the desktop showing on `to`.
    func moveAcross(_ w: Win, from: Display, to: Display, place p: Place, reason: String) async -> Bool {
        let fromNumber = Spaces.number(of: w.id, in: from.layout) ?? 0
        func done(_ result: String) {
            Log.write(LogLine.move(reason: reason, app: w.appName, title: w.title, from: fromNumber, to: p.number, result: result)
                      + " (\(from.isMain ? "main display" : from.name) → \(to.isMain ? "main display" : to.name))")
        }
        guard let f = w.frame else { done("skipped, no window frame"); return false }
        w.setFrame(Placement.frame(f, from: from.visible, to: to.visible))
        await sleep(0.3)
        let ok = Spaces.spaceID(of: w.id) == p.spaceID
        done(ok ? "ok" : "FAILED")
        return ok
    }

    // MARK: restore

    @objc func restoreNow() { restore(manual: true) }

    /// Visit each desktop that has a window to move, and carry those windows to their desktops.
    func restore(manual: Bool = false) {
        guard !busy, AXIsProcessTrusted() else { return }
        busy = true
        hidePanel()
        Log.write("restore (\(manual ? "button" : "after login"))")
        Task { @MainActor in
            let layout = Spaces.layout()
            let start = layout.currentNumber ?? 1
            var moved = 0, failed = 0
            for d in 1...max(layout.count, 1) {
                let movesHere = { () -> [(Win, Move)] in
                    let layout = Spaces.layout()
                    let wins = readWindows()
                    let here = wins.values.compactMap { w in Spaces.number(of: w.id, in: layout) == d ? (w.key, d) : nil }
                    return self.mem.plan(here, in: layout).compactMap { m in wins[m.window.id].map { ($0, m) } }
                }
                if movesHere().isEmpty { continue }
                await go(to: d)
                for (w, m) in movesHere() {
                    if await carry(w.target, to: m.to, reason: "restore") { moved += 1 } else { failed += 1 }
                    await go(to: d)
                }
            }
            await go(to: start)
            busy = false
            refresh()
            if manual || failed > 0 {
                notify(moved + failed == 0 ? "Everything is already in place."
                       : "Moved \(moved) window(s)" + (failed > 0 ? ", \(failed) could not be moved (see the log)." : "."))
            }
        }
    }

    // MARK: enforce (new windows)

    func observe(_ app: NSRunningApplication) {
        guard app.activationPolicy == .regular, app.processIdentifier != getpid(),
              observers[app.processIdentifier] == nil else { return }
        let pid = app.processIdentifier
        var obs: AXObserver?
        let cb: AXObserverCallback = { _, element, _, refcon in
            let me = Unmanaged<App>.fromOpaque(refcon!).takeUnretainedValue()
            me.windowCreated(element)
        }
        guard AXObserverCreate(pid, cb, &obs) == .success, let obs else { return }
        AXObserverAddNotification(obs, AXUIElementCreateApplication(pid), kAXWindowCreatedNotification as CFString,
                                  Unmanaged.passUnretained(self).toOpaque())
        CFRunLoopAddSource(CFRunLoopGetMain(), AXObserverGetRunLoopSource(obs), .defaultMode)
        observers[pid] = obs
    }

    func windowCreated(_ element: AXUIElement) {
        guard mem.store.enforce, !busy else { return }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.8) { [self] in   // let the title settle
            var id: CGWindowID = 0
            guard !busy, _AXUIElementGetWindow(element, &id) == .success, let w = readWindows()[id] else { return }
            let layout = Spaces.layout()
            guard let now = Spaces.number(of: id, in: layout),
                  let move = mem.plan([(w.key, now)], in: layout).first else { return }
            busy = true
            Task { @MainActor in
                _ = await carry(w.target, to: move.to, reason: "new window")
                busy = false
            }
        }
    }

    // MARK: panel data

    func desktopName(_ d: Int) -> String { mem.name(of: d, in: Spaces.layout()) ?? "Desktop \(d)" }

    func updateTitle() {
        let layout = Spaces.layout()
        guard let n = layout.currentNumber else { statusItem.button?.title = "◫"; return }
        statusItem.button?.title = "◫ " + (mem.name(of: n, in: layout) ?? "\(n)")
    }

    /// Rebuild what the panel shows: every desktop on every display with its windows.
    func reloadModel() {
        model.trusted = AXIsProcessTrusted()
        model.enforce = mem.store.enforce
        model.loginEnabled = SMAppService.mainApp.status == .enabled
        updateTitle()
        guard model.trusted else { model.sections = []; return }
        refresh()
        let displays = Spaces.displays()
        guard let main = displays.first?.layout else { model.sections = []; return }
        let multi = displays.count > 1

        // Name of each desktop, by Space ID; on other displays it says which display.
        var title: [Int: String] = [:]
        for d in displays {
            for (i, desk) in d.layout.desktops.enumerated() {
                let t = mem.store.desktopNames[desk.key] ?? "Desktop \(i + 1)"
                title[desk.spaceID] = multi && !d.isMain ? "\(t) (\(d.name))" : t
            }
        }

        // The window server lists every window on every desktop (without titles); titles come from `seen`.
        let all = CGWindowListCopyWindowInfo([.optionAll, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] ?? []
        var bySpace: [Int: [Win]] = [:]
        var unread: [Int: Set<String>] = [:]
        for info in all where (info[kCGWindowLayer as String] as? Int) == 0 {
            guard let n = info[kCGWindowNumber as String] as? Int,
                  let sid = Spaces.spaceID(of: CGWindowID(n)), title[sid] != nil else { continue }
            if let w = seen[CGWindowID(n)] { bySpace[sid, default: []].append(w) }
            else if let b = info[kCGWindowBounds as String] as? [String: Double], (b["Height"] ?? 0) > 150,
                    let owner = info[kCGWindowOwnerName as String] as? String,
                    let pid = info[kCGWindowOwnerPID as String] as? pid_t,
                    pid != getpid(),
                    NSRunningApplication(processIdentifier: pid)?.activationPolicy == .regular {
                unread[sid, default: []].insert(owner)
            }
        }

        // The desktop (Space ID) each pin belongs on, on whichever display it is.
        let rules = mem.store.rules
        let ruleSpace: [Int?] = rules.map { r in
            for d in displays {
                if let k = r.desktop, let n = d.layout.number(ofKey: k) { return d.layout.spaceID(of: n) }
            }
            return mem.number(for: r, in: main).flatMap(main.spaceID(of:))
        }
        var sections: [DesktopSection] = []
        for d in displays {
            for (index, desk) in d.layout.desktops.enumerated() {
                let sid = desk.spaceID
                var rows: [WinRow] = []
                var shown = Set<Int>()
                for (i, r) in rules.enumerated() where ruleSpace[i] == sid && r.isAppWide {
                    rows.append(WinRow(id: "app-\(i)", windowID: nil, ruleIndex: i, bundle: r.app, appName: r.appName,
                                       title: "All \(r.appName) windows", pinned: true, note: nil, kind: .appRule))
                }
                for w in (bySpace[sid] ?? []).sorted(by: { ($0.appName, $0.title) < ($1.appName, $1.title) }) {
                    let i = mem.bound[w.id]
                    if let i { shown.insert(i) }
                    var note: String?
                    if let i, let rs = ruleSpace[i], rs != sid { note = "→ \(title[rs] ?? "?")" }
                    else if i == nil, let a = rules.indices.first(where: { rules[$0].app == w.bundle && rules[$0].isAppWide }),
                            let rs = ruleSpace[a], rs != sid {
                        note = "→ \(title[rs] ?? "?")"
                    }
                    if w.isMinimized { note = note.map { "minimized " + $0 } ?? "minimized" }
                    rows.append(WinRow(id: "w-\(w.id)", windowID: w.id, ruleIndex: i, bundle: w.bundle, appName: w.appName,
                                       title: w.title, pinned: i != nil, note: note, kind: .window))
                }
                for (i, r) in rules.enumerated()
                where ruleSpace[i] == sid && !r.isAppWide && !shown.contains(i) && mem.boundIDs(rule: i).isEmpty {
                    rows.append(WinRow(id: "r-\(i)", windowID: nil, ruleIndex: i, bundle: r.app, appName: r.appName,
                                       title: r.title, pinned: true, note: "not open", kind: .missing))
                }
                let place = Place(display: d.id, spaceID: sid, number: index + 1, key: desk.key)
                var section = DesktopSection(
                    id: "\(sid)", place: place, isMain: d.isMain, name: mem.store.desktopNames[desk.key],
                    title: title[sid] ?? "Desktop \(index + 1)",
                    displayHeader: multi && index == 0 ? d.name + (d.isMain ? " (main display)" : "") : nil,
                    isCurrent: d.layout.currentSpaceID == sid,
                    rows: rows, unreadApps: (unread[sid] ?? []).sorted())
                section.canRemove = d.layout.count > 1 && windowCount(onSpace: sid) == 0
                sections.append(section)
            }
        }
        // Pins whose desktop was removed, one section per removed desktop, so
        // it can be recreated, its pins given to another desktop, or forgotten.
        var goneKeys: [String] = []
        for i in rules.indices where ruleSpace[i] == nil {
            let k = rules[i].desktop ?? "?"
            if !goneKeys.contains(k) { goneKeys.append(k) }
        }
        for (gi, k) in goneKeys.enumerated() {
            let rows = rules.indices.filter { ruleSpace[$0] == nil && (rules[$0].desktop ?? "?") == k }.map { i in
                WinRow(id: "o-\(i)", windowID: nil, ruleIndex: i, bundle: rules[i].app, appName: rules[i].appName,
                       title: rules[i].isAppWide ? "All \(rules[i].appName) windows" : rules[i].title,
                       pinned: true, note: nil, kind: .missing)
            }
            let name = mem.store.desktopNames[k]
            var section = DesktopSection(id: "gone-\(k)", place: nil, isMain: false, name: name,
                                         title: name ?? (k == "main" ? "First desktop" : "Desktop \(k.prefix(4))"),
                                         displayHeader: gi == 0 ? "Removed desktops" : nil,
                                         isCurrent: false, rows: rows, unreadApps: [])
            section.goneKey = k
            sections.append(section)
        }
        model.sections = sections
        model.displays = displays.map { DisplayInfo(id: $0.id, name: $0.name, isMain: $0.isMain) }
    }

    /// Windows can be carried between desktops of the main display (⌃← / ⌃→),
    /// and from any display to any other one; not between two desktops of a
    /// display that isn't the main one.
    func canMove(from: Place?, to: Place?) -> Bool {
        guard let from, let to, from != to else { return false }
        return from.display != to.display || Spaces.displays().first?.id == from.display
    }

    // MARK: actions (called from the panel)

    func layout(of p: Place) -> Layout? { Spaces.displays().first { $0.id == p.display }?.layout }

    func togglePin(_ row: WinRow, place: Place?, wholeApp: Bool) {
        if let i = row.ruleIndex, !wholeApp || place == nil {
            mem.remove(at: i)
        } else if let place, let layout = layout(of: place) {
            if wholeApp {
                mem.toggleApp(row.bundle, appName: row.appName, on: place.number, in: layout)
            } else if let id = row.windowID {
                mem.pin(WinKey(id: id, bundle: row.bundle, title: row.title), appName: row.appName, to: place.number, in: layout)
            }
        }
        save(); reloadModel()
    }

    func rename(_ p: Place, _ name: String) {
        if let layout = layout(of: p) { mem.rename(p.number, to: name, in: layout) }
        save(); reloadModel()
    }

    /// Dragged (or "Move to") a window onto another desktop: remember it there and carry it over.
    func move(_ id: CGWindowID, to dst: Place) {
        guard !busy, let w = seen[id] else { return }
        let displays = Spaces.displays()
        guard let (_, src) = Spaces.place(ofWindow: id, in: displays), canMove(from: src, to: dst),
              let dstLayout = displays.first(where: { $0.id == dst.display })?.layout else { return }
        mem.pin(w.key, appName: w.appName, to: dst.number, in: dstLayout)
        save()
        hidePanel()
        busy = true
        Task { @MainActor in
            let ok = await carryAll({ $0.id == id }, from: src, to: dst, reason: "dragged in panel").failed == 0
            busy = false
            refresh(); updateTitle()
            if !ok { notify("Couldn't move \(w.appName) to that desktop. It is still pinned there; Restore will try again. Details are in the log.") }
        }
    }

    /// Move every window on desktop `src` (and its pins) to desktop `dst`.
    func moveAll(from src: Place, to dst: Place) {
        guard !busy, canMove(from: src, to: dst) else { return }
        hidePanel()
        busy = true
        Task { @MainActor in
            let (moved, failed, pins) = await moveEverything(from: src, to: dst)
            busy = false
            refresh(); updateTitle()
            if failed > 0 || moved + pins == 0 {
                notify(moved + failed == 0 ? "There were no windows to move."
                       : "Moved \(moved) window(s); \(failed) could not be moved (see the log).")
            }
        }
    }

    func moveEverything(from src: Place, to dst: Place) async -> (moved: Int, failed: Int, pins: Int) {
        Log.write("move all windows from \(src.key.prefix(4)) to \(dst.key.prefix(4))")
        let (moved, failed) = await carryAll({ _ in true }, from: src, to: dst, reason: "move all")
        let pins = mem.movePins(from: src.key, to: dst.key, number: dst.number)
        save()
        return (moved, failed, pins)
    }

    /// App windows on a desktop (any window big enough to matter, titled or not).
    func windowCount(onSpace sid: Int) -> Int {
        let all = CGWindowListCopyWindowInfo([.optionAll, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] ?? []
        return all.filter { info in
            guard (info[kCGWindowLayer as String] as? Int) == 0, let n = info[kCGWindowNumber as String] as? Int,
                  let b = info[kCGWindowBounds as String] as? [String: Double], (b["Height"] ?? 0) > 50,
                  let pid = info[kCGWindowOwnerPID as String] as? pid_t, pid != getpid(),
                  NSRunningApplication(processIdentifier: pid)?.activationPolicy == .regular else { return false }
            return Spaces.spaceID(of: CGWindowID(n)) == sid
        }.count
    }

    /// Remove an empty desktop through Mission Control. Refuses if it has
    /// windows or is the only desktop on its display. Mission Control won't
    /// remove the desktop a display is showing, so the display first switches
    /// to `showInstead` (if given) or the desktop next to it.
    func removeDesktop(_ p: Place, showInstead: Int? = nil) async -> String? {
        guard let d = Spaces.displays().first(where: { $0.id == p.display }),
              let n = d.layout.number(ofSpace: p.spaceID) else { return "that desktop no longer exists" }
        guard d.layout.count > 1 else { return "it is the only desktop on that display" }
        let left = windowCount(onSpace: p.spaceID)
        guard left == 0 else { return "it still has \(left) window(s)" }
        if d.layout.currentSpaceID == p.spaceID {
            let other = [showInstead, d.layout.spaceID(of: n - 1), d.layout.spaceID(of: n + 1)]
                .compactMap { $0 }.first { $0 != p.spaceID && d.layout.number(ofSpace: $0) != nil }
            if let other, let place = Spaces.place(ofSpace: other, in: Spaces.displays())?.1 {
                let pointer = CGEvent(source: nil)?.location
                await show(place)
                if let pointer { Input.mouse(.mouseMoved, pointer) }
            }
        }
        guard let now = Spaces.displays().first(where: { $0.id == p.display }),
              now.layout.number(ofSpace: p.spaceID) == n else { return "the desktops changed; did nothing" }
        let error = await MissionControl.removeDesktop(n, on: now.frame, desktops: now.layout.count)
        let gone = await MissionControl.wait(until: {
            Spaces.displays().first { $0.id == p.display }?.layout.number(ofKey: p.key) == nil
        }, seconds: 6)
        if gone {
            Log.write("removed desktop \(n) (\(p.key.prefix(4))) on \(d.isMain ? "the main display" : d.name)")
            mem.store.desktopNames[p.key] = nil
            save()
            return nil
        }
        return error ?? "it was still there afterwards"
    }

    /// From the panel: remove an empty desktop.
    func removeDesktopNow(_ p: Place) {
        guard !busy else { return }
        hidePanel()
        busy = true
        Task { @MainActor in
            await sleep(0.15)
            let error = await removeDesktop(p)
            busy = false
            refresh(); updateTitle()
            if let error {
                Log.write("could not remove desktop \(p.key.prefix(4)): \(error)")
                notify("Couldn't remove that desktop: \(error).")
            }
        }
    }

    /// Move every window of an app on desktop `src` (and their pins there) to desktop `dst`.
    func moveApp(_ bundle: String, appName: String, from src: Place, to dst: Place) {
        guard !busy, canMove(from: src, to: dst) else { return }
        hidePanel()
        busy = true
        Log.write("move all \(appName) windows from \(src.key.prefix(4)) to \(dst.key.prefix(4))")
        Task { @MainActor in
            let (moved, failed) = await carryAll({ $0.bundle == bundle }, from: src, to: dst, reason: "move app")
            mem.movePins(from: src.key, to: dst.key, number: dst.number, app: bundle)
            save()
            busy = false
            refresh(); updateTitle()
            if failed > 0 { notify("Moved \(moved) \(appName) window(s); \(failed) could not be moved (see the log).") }
        }
    }

    /// Add a desktop at the end of a display, then move everything on desktop
    /// `src` there: its windows, its pins and its name.
    func moveAllToNewDesktop(from src: Place, display: String) {
        guard !busy, let d = Spaces.displays().first(where: { $0.id == display }) else { return }
        hidePanel()
        busy = true
        let srcWasShowing = Spaces.displays().first { $0.id == src.display }?.layout.currentSpaceID
        Task { @MainActor in
            await sleep(0.15)   // let the panel close first
            guard let dst = await addDesktop(on: d) else { busy = false; return }
            if let name = mem.store.desktopNames[src.key] {
                mem.store.desktopNames[dst.key] = name
                mem.store.desktopNames[src.key] = nil
            }
            save()
            let (moved, failed, _) = await moveEverything(from: src, to: dst)
            // The old desktop is empty now: remove it.
            // If it is the only desktop on its display, it stays, without its name.
            var removeError: String?
            let alone = (Spaces.displays().first { $0.id == src.display }?.layout.count ?? 0) <= 1
            if failed == 0 && !alone { removeError = await removeDesktop(src, showInstead: srcWasShowing) }
            busy = false
            refresh(); updateTitle()
            if failed > 0 {
                notify("Moved \(moved) window(s) to the new desktop; \(failed) could not be moved, so the old desktop was kept. Details are in the log.")
            } else if let removeError {
                Log.write("could not remove the old desktop \(src.key.prefix(4)): \(removeError)")
                notify("Moved everything to the new desktop, but couldn't remove the old one: \(removeError).")
            }
        }
    }

    /// Add a desktop at the end of display `d`. Tells you (and returns nil) if that fails.
    func addDesktop(on d: Display) async -> Place? {
        let before = Set(d.layout.desktops.map(\.key))
        let error = await MissionControl.addDesktop(on: d.frame, desktops: d.layout.count)
        var dst: Place?
        if error == nil {
            _ = await MissionControl.wait(until: {
                guard let now = Spaces.displays().first(where: { $0.id == d.id }),
                      let i = now.layout.desktops.lastIndex(where: { !before.contains($0.key) }) else { return false }
                let desk = now.layout.desktops[i]
                dst = Place(display: d.id, spaceID: desk.spaceID, number: i + 1, key: desk.key)
                return true
            }, seconds: 8)
        }
        guard let dst else {
            Log.write("could not add a desktop: \(error ?? "no new desktop appeared")")
            notify("Couldn't add a desktop (\(error ?? "no new desktop appeared")). Details are in the log.")
            return nil
        }
        Log.write("added desktop \(dst.number) (\(dst.key.prefix(4))) on \(d.isMain ? "the main display" : d.name)")
        return dst
    }

    /// A desktop that was removed: add a new one on `display`, give it the old
    /// one's name and pins, and restore, so its windows go there.
    func recreate(_ oldKey: String, on display: String) {
        guard !busy, let d = Spaces.displays().first(where: { $0.id == display }) else { return }
        hidePanel()
        busy = true
        Task { @MainActor in
            await sleep(0.15)
            guard let dst = await addDesktop(on: d) else { busy = false; return }
            reassign(oldKey, to: dst, takeName: true)
        }
    }

    /// Point the pins (and, if `takeName`, the name) of a removed desktop at
    /// another desktop, then restore so the windows go there.
    func reassign(_ oldKey: String, to dst: Place, takeName: Bool) {
        let n = mem.movePins(from: oldKey, to: dst.key, number: dst.number)
        if takeName, let name = mem.store.desktopNames[oldKey] { mem.store.desktopNames[dst.key] = name }
        mem.store.desktopNames[oldKey] = nil
        save()
        Log.write("pins of removed desktop \(oldKey.prefix(4)) (\(n)) now point to \(dst.key.prefix(4))")
        busy = false
        if Spaces.displays().first?.id == dst.display { restore(manual: true) } else { reloadModel() }
    }

    /// Carry the windows on desktop `src` that pass `which` to desktop `dst`. You end up on `dst`.
    func carryAll(_ which: @escaping (Win) -> Bool, from src: Place, to dst: Place, reason: String) async -> (moved: Int, failed: Int) {
        var moved = 0, failed = 0
        func windowsOnSource() -> [Win] {
            readWindows().values
                .filter { Spaces.spaceID(of: $0.id) == src.spaceID && which($0) }
                .sorted { $0.id < $1.id }
        }
        let displays = Spaces.displays()
        if src.display == dst.display {
            // On the main display: hold each window's title bar while switching desktops.
            var tried = Set<CGWindowID>()
            while true {
                await show(src)
                guard let w = windowsOnSource().first(where: { !tried.contains($0.id) }) else { break }
                tried.insert(w.id)
                if await carry(w.target, to: dst.number, reason: reason) { moved += 1 } else { failed += 1 }
            }
            await show(dst)
        } else if let from = displays.first(where: { $0.id == src.display }),
                  let to = displays.first(where: { $0.id == dst.display }) {
            // To another display: show both desktops, then put each window onto the other display.
            let pointer = CGEvent(source: nil)?.location
            let wasShowing = from.layout.currentSpaceID
            let shown = await show(dst)
            let shownSrc = await show(src)
            if shown && shownSrc {
                for w in windowsOnSource() {
                    if await moveAcross(w, from: from, to: to, place: dst, reason: reason) { moved += 1 } else { failed += 1 }
                }
            } else {
                failed = max(windowsOnSource().count, 1)
            }
            // Put the source display back on the desktop it was showing.
            if wasShowing != src.spaceID, let back = Spaces.place(ofSpace: wasShowing, in: Spaces.displays())?.1 {
                await show(back)
            }
            if let pointer { Input.mouse(.mouseMoved, pointer) }
        }
        return (moved, failed)
    }

    /// Clicked a window in the panel: go to its desktop and bring it to the front.
    func reveal(_ id: CGWindowID) {
        guard !busy, let w = seen[id] ?? readWindows()[id] else { return }
        hidePanel()
        busy = true
        Task { @MainActor in
            await sleep(0.15)
            if let (_, p) = Spaces.place(ofWindow: id, in: Spaces.displays()) {
                let pointer = CGEvent(source: nil)?.location
                await show(p)
                if let pointer { Input.mouse(.mouseMoved, pointer) }
            }
            if w.isMinimized { AXUIElementSetAttributeValue(w.ax, kAXMinimizedAttribute as CFString, kCFBooleanFalse) }
            w.target.raise()
            busy = false
            updateTitle()
        }
    }

    func pinAll() {
        refresh()
        let displays = Spaces.displays()
        for (id, w) in seen {
            guard let (d, p) = Spaces.place(ofWindow: id, in: displays) else { continue }
            mem.pin(w.key, appName: w.appName, to: p.number, in: d.layout)
        }
        save(); reloadModel()
    }

    /// Switch to a desktop (from clicking its name in the panel).
    func goTo(_ p: Place) {
        hidePanel()
        guard !busy else { return }
        busy = true
        Task { @MainActor in
            await sleep(0.15)   // let the panel close first
            await show(p)
            busy = false
            updateTitle()
        }
    }

    func setEnforce(_ on: Bool) { mem.store.enforce = on; save(); reloadModel() }

    func setLogin(_ on: Bool) {
        do { if on { try SMAppService.mainApp.register() } else { try SMAppService.mainApp.unregister() } }
        catch { notify("Couldn't change login item: \(error.localizedDescription)") }
        reloadModel()
    }

    func fixSettings() {
        hidePanel()
        let alert = NSAlert()
        alert.messageText = "Stop macOS from shuffling Spaces?"
        alert.informativeText = """
        This turns off two settings in Desktop & Dock → Mission Control:
        • "Automatically rearrange Spaces based on most recent use"
        • "When switching to an application, switch to a Space with open windows"
        The Dock restarts briefly. You can turn them back on in System Settings.
        """
        alert.addButton(withTitle: "Turn Off"); alert.addButton(withTitle: "Cancel")
        NSApp.activate()
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/bin/sh")
        p.arguments = ["-c", "defaults write com.apple.dock mru-spaces -bool false; defaults write -g AppleSpacesSwitchOnActivate -bool false; killall Dock"]
        try? p.run()
    }

    func editRules() {
        save()
        hidePanel()
        NSWorkspace.shared.open(URL(fileURLWithPath: savePath))
    }

    func openLog() {
        hidePanel()
        if !FileManager.default.fileExists(atPath: Log.url.path) { Log.write("log created") }
        NSWorkspace.shared.open(Log.url)
    }

    func openAXSettings() {
        NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility")!)
    }

    func notify(_ text: String) {
        hidePanel()
        let alert = NSAlert()
        alert.messageText = "Spaces Memory"
        alert.informativeText = text
        alert.addButton(withTitle: "OK")
        NSApp.activate()
        alert.runModal()
    }

    // MARK: self-test (checks moving works on this Mac, using a window of its own)

    func selfTest() {
        hidePanel()
        guard !busy, AXIsProcessTrusted() else { return }
        let layout = Spaces.layout()
        guard let start = layout.currentNumber, layout.count >= 2 else {
            notify("The self-test needs at least two desktops."); return
        }
        busy = true
        let other = start < layout.count ? start + 1 : start - 1
        let win = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 420, height: 120),
                           styleMask: [.titled], backing: .buffered, defer: false)
        win.title = "Spaces Memory self-test"
        win.isReleasedWhenClosed = false
        win.contentView = NSHostingView(rootView:
            Text("Testing window moves… please don't touch the mouse or keyboard.")
                .padding(20).frame(width: 420, height: 120))
        win.center()
        NSApp.activate()
        win.makeKeyAndOrderFront(nil)

        let target = MoveTarget(
            id: CGWindowID(win.windowNumber), bundle: Bundle.main.bundleIdentifier ?? "local.spaces-memory",
            appName: "Spaces Memory", title: win.title,
            frame: {
                // AppKit frames start bottom-left of the main screen; the window server's start top-left.
                let h = NSScreen.screens.first?.frame.height ?? 0
                return CGRect(x: win.frame.minX, y: h - win.frame.maxY, width: win.frame.width, height: win.frame.height)
            },
            raise: { NSApp.activate(); win.makeKeyAndOrderFront(nil) })

        Log.write("self-test started on desktop \(start) of \(layout.count)")
        Task { @MainActor in
            await sleep(0.6)
            var lines = ["Desktops found: \(layout.count). You were on \(start)."]
            let there = await carry(target, to: other, reason: "self-test")
            lines.append("Carry a window to desktop \(other): " + (there ? "passed" : "FAILED"))
            var back = false
            if there { back = await carry(target, to: start, reason: "self-test") }
            lines.append("Carry it back to desktop \(start): " + (there ? (back ? "passed" : "FAILED") : "not run"))
            win.orderOut(nil)
            await go(to: other)
            let switched = Spaces.layout().currentNumber == other
            await go(to: start)
            let returned = Spaces.layout().currentNumber == start
            lines.append("Switch desktops with ⌃→ / ⌃←: " + (switched && returned ? "passed" : "FAILED"))
            let passed = there && back && switched && returned
            Log.write("self-test " + (passed ? "passed" : "FAILED") + ": " + lines.joined(separator: " | "))
            busy = false
            notify((passed ? "Self-test passed.\n\n" : "Self-test found a problem.\n\n") + lines.joined(separator: "\n")
                   + (passed ? "" : "\n\nIf switching failed, check that \"Move left/right a space\" is on in Keyboard Shortcuts → Mission Control."))
        }
    }

    // MARK: panel
    //
    // The panel is a non-activating window, not a popover: macOS often refuses
    // to make a menu bar app active, and then the first click in a popover
    // activates the app, which dismisses the right-click menu it just opened.
    // A non-activating panel takes clicks, menus and typing without that.

    @objc func togglePanel() {
        if panel.isVisible { hidePanel(); return }
        reloadModel()
        guard let b = statusItem.button, let bw = b.window else { return }
        let icon = bw.convertToScreen(b.convert(b.bounds, to: nil))
        let screen = bw.screen?.visibleFrame ?? NSScreen.main?.visibleFrame ?? .zero
        panel.fit()
        let w = panel.frame.width
        let x = min(max(icon.midX - w / 2, screen.minX + 8), screen.maxX - w - 8)
        panelAnchor = CGPoint(x: x, y: icon.minY - 6)
        panel.setFrameTopLeftPoint(panelAnchor)
        panel.makeKeyAndOrderFront(nil)

        // Close on any click outside the app (clicks in the panel are this app's
        // and don't reach this monitor), and on Escape.
        clickMonitor = NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown, .otherMouseDown]) { [weak self] _ in
            let p = NSEvent.mouseLocation
            if NSApp.windows.contains(where: { $0.isVisible && $0.frame.contains(p) }) { return }
            self?.closePanel("clicked outside it")
        }
        keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] e in
            if e.keyCode == 53, self?.panel.isVisible == true, NSApp.keyWindow == self?.panel {
                self?.hidePanel(); return nil
            }
            return e
        }
    }

    /// Keep the panel's top edge under the menu bar icon as its content grows or shrinks.
    func windowDidResize(_ n: Notification) {
        if panel.isVisible { panel.setFrameTopLeftPoint(panelAnchor) }
    }

    /// Close the panel if it's open, writing why to the log.
    func closePanel(_ why: String) {
        guard panel?.isVisible == true else { return }
        if menuOpen { return }
        Log.write("panel closed: \(why)")
        hidePanel()
    }

    func hidePanel() {
        guard let panel, panel.isVisible else { return }
        panel.orderOut(nil)
        if let m = clickMonitor { NSEvent.removeMonitor(m); clickMonitor = nil }
        if let m = keyMonitor { NSEvent.removeMonitor(m); keyMonitor = nil }
    }
}

/// The drop-down panel under the menu bar icon: a borderless, non-activating
/// window with the menu's translucent background.
final class DropPanel: NSPanel {
    init<V: View>(content: V) {
        super.init(contentRect: NSRect(x: 0, y: 0, width: 360, height: 200),
                   styleMask: [.nonactivatingPanel, .borderless, .fullSizeContentView],
                   backing: .buffered, defer: true)
        isFloatingPanel = true
        level = .popUpMenu
        hidesOnDeactivate = false
        collectionBehavior = [.moveToActiveSpace, .fullScreenAuxiliary, .transient]
        isOpaque = false
        backgroundColor = .clear
        hasShadow = true
        isReleasedWhenClosed = false

        let bg = NSVisualEffectView()
        bg.material = .popover
        bg.state = .active
        bg.wantsLayer = true
        bg.layer?.cornerRadius = 10
        bg.layer?.masksToBounds = true
        let host = NSHostingView(rootView: content)
        host.translatesAutoresizingMaskIntoConstraints = false
        bg.addSubview(host)
        NSLayoutConstraint.activate([
            host.leadingAnchor.constraint(equalTo: bg.leadingAnchor),
            host.trailingAnchor.constraint(equalTo: bg.trailingAnchor),
            host.topAnchor.constraint(equalTo: bg.topAnchor),
            host.bottomAnchor.constraint(equalTo: bg.bottomAnchor),
        ])
        contentView = bg
    }

    override var canBecomeKey: Bool { true }

    /// Size the window to its content.
    func fit() {
        contentView?.layoutSubtreeIfNeeded()
        if let size = contentView?.fittingSize, size.width > 0 { setContentSize(size) }
    }
}

// MARK: - Panel (SwiftUI)


struct WinRow: Identifiable {
    enum Kind { case window, appRule, missing }
    let id: String
    let windowID: CGWindowID?
    let ruleIndex: Int?
    let bundle: String
    let appName: String
    let title: String
    let pinned: Bool
    let note: String?
    let kind: Kind
}

struct DesktopSection: Identifiable {
    let id: String
    let place: Place?        // nil: pins whose desktop was removed
    let isMain: Bool         // on the main display
    let name: String?
    let title: String        // its name, or "Desktop 2"; says the display if it's another one
    let displayHeader: String?   // shown above the first desktop of each display, when there are several
    let isCurrent: Bool
    let rows: [WinRow]
    let unreadApps: [String]
    var number: Int { place?.number ?? 0 }
    var hasWindows: Bool { rows.contains { $0.windowID != nil } || !unreadApps.isEmpty }
    var canRemove = false     // empty, and not the only desktop on its display
    var goneKey: String?      // for a removed desktop: its key
}

struct DisplayInfo: Identifiable {
    let id: String
    let name: String
    let isMain: Bool
}

final class Model: ObservableObject {
    @Published var sections: [DesktopSection] = []
    @Published var displays: [DisplayInfo] = []
    @Published var trusted = true
    @Published var enforce = true
    @Published var loginEnabled = false
}

private var iconCache: [String: NSImage] = [:]
func appIcon(_ bundle: String) -> NSImage {
    if let i = iconCache[bundle] { return i }
    let icon = NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundle)
        .map { NSWorkspace.shared.icon(forFile: $0.path) } ?? NSImage(systemSymbolName: "app", accessibilityDescription: nil)!
    iconCache[bundle] = icon
    return icon
}

struct PanelView: View {
    @ObservedObject var model: Model
    let app: App
    @State private var editing: String?
    @State private var draft = ""
    @State private var dropTarget: String?
    @State private var hovered: String?
    @FocusState private var nameFocused: Bool

    var body: some View {
        VStack(spacing: 0) {
            if !model.trusted {
                VStack(alignment: .leading, spacing: 8) {
                    Text("Spaces Memory needs Accessibility permission to see and move windows.")
                    Button("Open Accessibility Settings") { app.openAXSettings() }
                }.padding(12)
            } else {
                ScrollView {
                    VStack(alignment: .leading, spacing: 2) {
                        ForEach(model.sections) { section($0) }
                    }.padding(6)
                }
                .frame(maxHeight: 560)
                .fixedSize(horizontal: false, vertical: true)
            }
            Divider()
            footer
        }
        .frame(width: 360)
        .font(.system(size: 12))
    }

    // One desktop: clickable name header, then its windows. The whole block is a drop target.
    /// Displays where a new desktop can be added for the windows of `s`.
    func newDesktopTargets(for s: DesktopSection) -> [DisplayInfo] {
        guard let p = s.place else { return [] }
        return model.displays.filter { $0.id != p.display || $0.isMain }
    }

    /// Desktops the windows of `s` can be moved to.
    func targets(for s: DesktopSection) -> [DesktopSection] {
        model.sections.filter { app.canMove(from: s.place, to: $0.place) }
    }

    func section(_ s: DesktopSection) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            if let h = s.displayHeader {
                Text(h).font(.system(size: 10, weight: .semibold)).foregroundStyle(.secondary)
                    .textCase(.uppercase)
                    .padding(.horizontal, 8).padding(.top, s.id == model.sections.first?.id ? 2 : 8).padding(.bottom, 2)
            }
            HStack(spacing: 6) {
                Text(s.place == nil ? "–" : "\(s.number)").font(.system(size: 11, weight: .semibold).monospacedDigit())
                    .foregroundStyle(.secondary).frame(width: 14)
                if editing == s.id, let p = s.place {
                    TextField("Desktop \(s.number)", text: $draft)
                        .textFieldStyle(.roundedBorder)
                        .focused($nameFocused)
                        .onSubmit { app.rename(p, draft); editing = nil }
                        .onExitCommand { editing = nil }
                    Spacer()
                } else {
                    // Clicking the number/name (anywhere left of the pencil) switches to that desktop.
                    HStack(spacing: 6) {
                        Text(s.place == nil ? s.title + " (removed)" : s.name ?? "Desktop \(s.number)")
                            .font(.system(size: 12, weight: .semibold))
                        Spacer()
                        if s.isCurrent {
                            Text(s.isMain ? "you are here" : "showing").font(.system(size: 10)).foregroundStyle(.secondary)
                        }
                    }
                    .contentShape(Rectangle())
                    .onTapGesture { if let p = s.place { app.goTo(p) } }
                    .help(s.place == nil ? "Pins for a desktop that was removed"
                          : s.isCurrent ? "This desktop is showing" : "Go to this desktop")
                }
                if let k = s.goneKey {
                    Menu {
                        Section("Recreate it, and move its windows there") {
                            ForEach(model.displays) { d in
                                Button("As a new desktop on \(model.displays.count > 1 ? d.name : "this display")") {
                                    app.recreate(k, on: d.id)
                                }
                            }
                        }
                        Section("Move its pins to") {
                            ForEach(model.sections.filter { $0.place != nil }) { t in
                                Button(t.title) { if let p = t.place { app.reassign(k, to: p, takeName: false) } }
                            }
                        }
                    } label: {
                        Image(systemName: "arrow.uturn.backward.circle").foregroundStyle(.secondary)
                    }
                    .menuStyle(.borderlessButton)
                    .menuIndicator(.hidden)
                    .fixedSize()
                    .help("Recreate this desktop, or give its pins to another desktop")
                }
                if s.canRemove, !s.hasWindows, let p = s.place {
                    Button { app.removeDesktopNow(p) } label: {
                        Image(systemName: "trash").foregroundStyle(.secondary)
                    }
                    .buttonStyle(.plain)
                    .help("Remove this empty desktop")
                }
                if s.hasWindows, let p = s.place {
                    Menu {
                        Section("Move all windows to") {
                            ForEach(targets(for: s)) { t in
                                Button(t.title) { if let tp = t.place { app.moveAll(from: p, to: tp) } }
                            }
                        }
                        Section("Move this desktop to") {
                            ForEach(newDesktopTargets(for: s)) { d in
                                Button("A new desktop on \(model.displays.count > 1 ? d.name : "this display")") {
                                    app.moveAllToNewDesktop(from: p, display: d.id)
                                }
                            }
                        }
                    } label: {
                        Image(systemName: "rectangle.portrait.and.arrow.right").foregroundStyle(.secondary)
                    }
                    .menuStyle(.borderlessButton)
                    .menuIndicator(.hidden)
                    .fixedSize()
                    .help("Move all windows on this desktop to another desktop")
                }
                Button {
                    if editing == s.id, let p = s.place { app.rename(p, draft); editing = nil }
                    else { draft = s.name ?? ""; editing = s.id; nameFocused = true }
                } label: {
                    Image(systemName: editing == s.id ? "checkmark" : "pencil")
                        .foregroundStyle(.secondary)
                }
                .buttonStyle(.plain)
                .help(editing == s.id ? "Save name" : "Rename this desktop")
                .opacity(s.place == nil ? 0 : 1)
                .disabled(s.place == nil)
            }
            .background(RoundedRectangle(cornerRadius: 4)
                .fill(hovered == s.id && editing != s.id ? Color.primary.opacity(0.07) : Color.clear))
            .onHover { on in if on { hovered = s.id } else if hovered == s.id { hovered = nil } }
            .padding(.horizontal, 6).padding(.vertical, 3)

            ForEach(s.rows) { row($0, in: s) }
            if !s.unreadApps.isEmpty {
                Text("Also open: \(s.unreadApps.joined(separator: ", ")) (visit this desktop to read titles)")
                    .font(.system(size: 10)).foregroundStyle(.secondary)
                    .padding(.leading, 26).padding(.vertical, 1)
            }
            if s.rows.isEmpty && s.unreadApps.isEmpty {
                Text("Empty").font(.system(size: 10)).foregroundStyle(.tertiary).padding(.leading, 26)
            }
        }
        .padding(.bottom, 4)
        .background(RoundedRectangle(cornerRadius: 6)
            .fill(dropTarget == s.id ? Color.accentColor.opacity(0.18) : Color.clear))
        .dropDestination(for: String.self) { items, _ in
            guard let p = s.place, let first = items.first, let id = UInt32(first) else { return false }
            app.move(CGWindowID(id), to: p)
            return true
        } isTargeted: { on in
            if on && s.place != nil { dropTarget = s.id } else if dropTarget == s.id { dropTarget = nil }
        }
    }

    @ViewBuilder
    func row(_ r: WinRow, in s: DesktopSection) -> some View {
        let line = HStack(spacing: 6) {
            Button {
                app.togglePin(r, place: s.place, wholeApp: NSEvent.modifierFlags.contains(.option))
            } label: {
                Image(systemName: r.pinned ? "checkmark.circle.fill" : "circle")
                    .foregroundStyle(r.pinned ? Color.accentColor : Color.secondary)
            }
            .buttonStyle(.plain)
            .help(r.kind == .window
                  ? "Keep this window on \(s.title). ⌥-click: keep every \(r.appName) window here."
                  : "Click to forget")
            Image(nsImage: appIcon(r.bundle)).resizable().frame(width: 15, height: 15)
            Text(r.title).lineLimit(1).truncationMode(.middle)
                .italic(r.kind == .appRule)
            Spacer(minLength: 4)
            if let note = r.note {
                Text(note).font(.system(size: 10))
                    .foregroundStyle(r.kind == .missing ? Color.secondary : Color.orange)
                    .lineLimit(1)
            }
        }
        .padding(.leading, 8).padding(.trailing, 6).padding(.vertical, 1.5)
        .opacity(r.kind == .missing ? 0.55 : 1)
        .contentShape(Rectangle())
        .onTapGesture { if let id = r.windowID { app.reveal(id) } }
        .help(r.windowID == nil ? "" : "Click to show this window")
        .contextMenu {
            if let id = r.windowID {
                ForEach(targets(for: s)) { other in
                    Button("Move to \(other.title)") { if let p = other.place { app.move(id, to: p) } }
                }
                if s.rows.filter({ $0.bundle == r.bundle && $0.windowID != nil }).count > 1, let p = s.place {
                    Menu("Move all \(r.appName) windows here to") {
                        ForEach(targets(for: s)) { other in
                            Button(other.title) { if let tp = other.place { app.moveApp(r.bundle, appName: r.appName, from: p, to: tp) } }
                        }
                    }
                }
                Divider()
                Button("Keep every \(r.appName) window on \(s.title)") {
                    app.togglePin(r, place: s.place, wholeApp: true)
                }
            }
            if r.pinned { Button("Forget") { app.togglePin(r, place: nil, wholeApp: false) } }
        }

        if let id = r.windowID {
            line.draggable(String(id)) {
                HStack(spacing: 6) {
                    Image(nsImage: appIcon(r.bundle)).resizable().frame(width: 15, height: 15)
                    Text(r.title).lineLimit(1)
                }.padding(4)
            }
        } else {
            line
        }
    }

    var footer: some View {
        HStack {
            Button("Restore layout") { app.restoreNow() }
            Text("Drag windows between desktops")
                .font(.system(size: 10)).foregroundStyle(.secondary).lineLimit(1)
            Spacer()
            Menu {
                Toggle("Send new windows to their desktop",
                       isOn: Binding(get: { model.enforce }, set: { app.setEnforce($0) }))
                Toggle("Open at login",
                       isOn: Binding(get: { model.loginEnabled }, set: { app.setLogin($0) }))
                Divider()
                Button("Keep every open window where it is now") { app.pinAll() }
                Button("Stop macOS from shuffling Spaces…") { app.fixSettings() }
                Button("Run self-test…") { app.selfTest() }
                Button("Edit rules file") { app.editRules() }
                Button("Open log") { app.openLog() }
                Divider()
                Button("Quit Spaces Memory") { NSApp.terminate(nil) }
            } label: {
                Image(systemName: "gearshape")
            }
            .menuStyle(.borderlessButton)
            .menuIndicator(.hidden)
            .fixedSize()
        }
        .padding(8)
    }
}

// MARK: - README overview image (sample data, no real windows)

struct OverviewView: View {
    let model: Model
    let app: App

    var body: some View {
        HStack(alignment: .top, spacing: 28) {
            VStack(alignment: .leading, spacing: 16) {
                Text("Spaces Memory").font(.system(size: 26, weight: .bold))
                Text("Remembers which windows live on which desktop, and puts them back after a restart.")
                    .font(.system(size: 14)).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                tip("hand.tap", "Click a desktop's name to go there")
                tip("pencil", "Click the pencil to rename it")
                tip("checkmark.circle.fill", "Check a window to keep it on that desktop (⌥-click: the whole app)")
                tip("arrow.up.and.down.and.arrow.left.and.right", "Drag a window onto another desktop to move it")
                tip("arrow.right", "Orange means it's on the wrong desktop; Restore puts it back")
                Spacer()
            }
            .frame(width: 300)
            .padding(.top, 52)

            VStack(alignment: .trailing, spacing: 6) {
                HStack(spacing: 14) {
                    Image(systemName: "wifi")
                    Text("◫ Focus").font(.system(size: 13, weight: .semibold))
                        .padding(.horizontal, 6).padding(.vertical, 2)
                        .background(RoundedRectangle(cornerRadius: 4).fill(Color.black.opacity(0.1)))
                    Text("Fri 9:41")
                }
                .font(.system(size: 13))
                .padding(.horizontal, 12).frame(height: 26)
                .background(RoundedRectangle(cornerRadius: 6).fill(Color.white.opacity(0.75)))
                PanelView(model: model, app: app)
                    .background(Color(nsColor: .windowBackgroundColor))
                    .clipShape(RoundedRectangle(cornerRadius: 10))
                    .overlay(RoundedRectangle(cornerRadius: 10).stroke(Color.black.opacity(0.15)))
                    .shadow(color: .black.opacity(0.25), radius: 12, y: 6)
            }
        }
        .padding(32)
        .background(LinearGradient(colors: [Color(red: 0.86, green: 0.90, blue: 0.97), Color(red: 0.93, green: 0.88, blue: 0.96)],
                                   startPoint: .topLeading, endPoint: .bottomTrailing))
    }

    func tip(_ icon: String, _ text: String) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 10) {
            Image(systemName: icon).frame(width: 18).foregroundStyle(Color.accentColor)
            Text(text).font(.system(size: 13)).fixedSize(horizontal: false, vertical: true)
        }
    }
}

func renderOverview(to path: String) {
    _ = NSApplication.shared
    NSApp.appearance = NSAppearance(named: .aqua)
    let model = Model()
    func w(_ n: Int, _ b: String, _ a: String, _ t: String, pinned: Bool = true, note: String? = nil,
           kind: WinRow.Kind = .window) -> WinRow {
        WinRow(id: "\(n)", windowID: kind == .window ? CGWindowID(n) : nil, ruleIndex: pinned ? n : nil,
               bundle: b, appName: a, title: t, pinned: pinned, note: note, kind: kind)
    }
    let code = "com.microsoft.VSCode", term = "com.apple.Terminal", preview = "com.apple.Preview"
    let edit = "com.apple.TextEdit", books = "com.apple.iBooksX"
    model.sections = [
        DesktopSection(id: "1", place: Place(display: "Main", spaceID: 1, number: 1, key: "1"), isMain: true,
                       name: "Focus", title: "Focus", displayHeader: nil, isCurrent: true, rows: [
            w(1, term, "Terminal", "All Terminal windows", kind: .appRule),
            w(2, code, "Code", "SpacesMemory.swift — spaces-memory"),
            w(3, code, "Code", "train.py — xray-models"),
            w(4, term, "Terminal", "spaces-memory — -zsh — 120×32"),
        ], unreadApps: []),
        DesktopSection(id: "2", place: Place(display: "Main", spaceID: 2, number: 2, key: "2"), isMain: true,
                       name: "Research", title: "Research", displayHeader: nil, isCurrent: false, rows: [
            w(5, preview, "Preview", "survey-2026.pdf"),
            w(7, books, "Books", "Deep Learning"),
            w(8, code, "Code", "notes.md — paper-draft", pinned: true, note: "→ Writing"),
        ], unreadApps: []),
        DesktopSection(id: "3", place: Place(display: "Main", spaceID: 3, number: 3, key: "3"), isMain: true,
                       name: "Writing", title: "Writing", displayHeader: nil, isCurrent: false, rows: [
            w(9, edit, "TextEdit", "outline.txt", pinned: false),
            w(10, code, "Code", "main.tex — paper-draft", note: "not open", kind: .missing),
        ], unreadApps: ["Finder"]),
    ]
    let view = OverviewView(model: model, app: App()).environment(\.colorScheme, .light)
    let host = NSHostingView(rootView: view)
    host.appearance = NSAppearance(named: .aqua)
    host.frame = NSRect(origin: .zero, size: host.fittingSize)
    let win = NSWindow(contentRect: host.frame, styleMask: .borderless, backing: .buffered, defer: false)
    win.contentView = host
    host.layoutSubtreeIfNeeded()
    guard let rep = host.bitmapImageRepForCachingDisplay(in: host.bounds) else { return }
    host.cacheDisplay(in: host.bounds, to: rep)
    try? rep.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: path))
    print("wrote \(path) \(rep.pixelsWide)×\(rep.pixelsHigh)")
}
