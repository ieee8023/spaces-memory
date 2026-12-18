// Spaces Memory — a menu bar app that remembers which windows live in which
// macOS Space, puts them back after a restart, and keeps new windows of pinned
// apps in their Space. Uses only system frameworks (AppKit, Accessibility,
// CoreGraphics, and read-only SkyLight calls for Space membership).
//
// Moving a window between Spaces has no public API, and the private one is
// ignored on current macOS, so a move is done like a person would: hold the
// window's title bar and press ⌃→ / ⌃← to carry it to the next Space.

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

enum Spaces {
    static let conn = CGSMainConnectionID()

    /// Ordered desktop Space IDs on the main display (index 0 = Desktop 1), and the current one.
    static func layout() -> (ids: [Int], current: Int) {
        let displays = CGSCopyManagedDisplaySpaces(conn).takeRetainedValue() as? [[String: Any]] ?? []
        let mainUUID = CFUUIDCreateString(nil, CGDisplayCreateUUIDFromDisplayID(CGMainDisplayID())?.takeRetainedValue()) as String? ?? ""
        let display = displays.first { ($0["Display Identifier"] as? String) == mainUUID }
            ?? displays.first { ($0["Display Identifier"] as? String) == "Main" }
            ?? displays.first ?? [:]
        let spaces = display["Spaces"] as? [[String: Any]] ?? []
        let ids = spaces.filter { ($0["type"] as? Int) == 0 }.compactMap { $0["ManagedSpaceID"] as? Int }
        let current = (display["Current Space"] as? [String: Any])?["ManagedSpaceID"] as? Int ?? 0
        return (ids, current)
    }

    /// 1-based desktop number of a window, or nil (other display, minimized, all-Spaces…).
    static func index(of window: CGWindowID, in ids: [Int]) -> Int? {
        let s = CGSCopySpacesForWindows(conn, 0x7, [window] as CFArray).takeRetainedValue() as? [Int] ?? []
        guard s.count == 1, let i = ids.firstIndex(of: s[0]) else { return nil }
        return i + 1
    }
}

// MARK: - Rules (saved to ~/.spaces-memory.json)

struct Rule: Codable, Equatable {
    var app: String        // bundle id
    var appName: String
    var title: String      // last known title; "*" = every window of the app
    var space: Int         // 1-based desktop number
}

struct Store: Codable {
    var rules: [Rule] = []
    var names: [String: String] = [:]
    var enforce = true
}

let savePath = NSHomeDirectory() + "/.spaces-memory.json"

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
    var frame: CGRect? {
        var p: CFTypeRef?, s: CFTypeRef?
        guard AXUIElementCopyAttributeValue(ax, kAXPositionAttribute as CFString, &p) == .success,
              AXUIElementCopyAttributeValue(ax, kAXSizeAttribute as CFString, &s) == .success else { return nil }
        var pt = CGPoint.zero, sz = CGSize.zero
        AXValueGetValue(p as! AXValue, .cgPoint, &pt)
        AXValueGetValue(s as! AXValue, .cgSize, &sz)
        return CGRect(origin: pt, size: sz)
    }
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
              bundle != Bundle.main.bundleIdentifier else { continue }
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

// MARK: - App

@main
final class App: NSObject, NSApplicationDelegate {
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

    var store = Store()
    var statusItem: NSStatusItem!
    /// Titles seen per window this session (filled in as you visit Spaces).
    var seen: [CGWindowID: Win] = [:]
    /// Which rule a live window belongs to, so a rule follows its window when the title changes.
    var bound: [CGWindowID: Int] = [:]
    var busy = false
    var observers: [pid_t: AXObserver] = [:]
    let model = Model()
    var popover: NSPopover!

    func applicationDidFinishLaunching(_ n: Notification) {
        load()
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        statusItem.button?.title = "◫"
        statusItem.button?.target = self
        statusItem.button?.action = #selector(togglePanel)
        popover = NSPopover()
        popover.behavior = .transient
        let host = NSHostingController(rootView: PanelView(model: model, app: self))
        host.sizingOptions = .preferredContentSize
        popover.contentViewController = host

        if !AXIsProcessTrustedWithOptions([kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true] as CFDictionary) {
            NSLog("SpacesMemory: waiting for Accessibility permission")
        }

        let nc = NSWorkspace.shared.notificationCenter
        nc.addObserver(forName: NSWorkspace.activeSpaceDidChangeNotification, object: nil, queue: .main) { [weak self] _ in
            guard let self else { return }
            self.refresh(); self.updateTitle()
            if self.popover.isShown { self.reloadModel() }
        }
        nc.addObserver(forName: NSWorkspace.didLaunchApplicationNotification, object: nil, queue: .main) { [weak self] n in
            if let app = n.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication { self?.observe(app) }
        }
        NSWorkspace.shared.runningApplications.forEach(observe)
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
        if let d = FileManager.default.contents(atPath: savePath),
           let s = try? JSONDecoder().decode(Store.self, from: d) { store = s }
    }

    func save() {
        let enc = JSONEncoder()
        enc.outputFormatting = [.prettyPrinted, .sortedKeys]
        try? enc.encode(store).write(to: URL(fileURLWithPath: savePath))
    }

    // MARK: tracking

    /// Re-read visible windows, keep window→rule bindings, and keep each pinned
    /// rule's title in step with its window, so after a restart (when apps
    /// reopen with their last titles) the rule still recognizes it.
    func refresh() {
        guard AXIsProcessTrusted() else { return }
        let live = readWindows()
        let infos = CGWindowListCopyWindowInfo([.optionAll], kCGNullWindowID) as? [[String: Any]] ?? []
        let aliveSet = Set(infos.compactMap { ($0[kCGWindowNumber as String] as? Int).map { CGWindowID($0) } })
        seen = seen.filter { aliveSet.contains($0.key) }
        bound = bound.filter { aliveSet.contains($0.key) }
        for (id, w) in live { seen[id] = w }

        var changed = false
        for (id, w) in seen {
            if let i = bound[id], i < store.rules.count {
                if store.rules[i].title != "*" && store.rules[i].title != w.title {
                    store.rules[i].title = w.title; changed = true
                }
            } else if let i = matchRule(for: w, exact: true) {
                bound[id] = i
            }
        }
        if changed { save() }
    }

    func boundIDs(rule i: Int) -> Set<CGWindowID> { Set(bound.filter { $0.value == i }.keys) }

    /// Index of the rule that owns this window. Exact title first; with
    /// exact=false an app's leftover window can claim an unclaimed rule.
    func matchRule(for w: Win, exact: Bool = false) -> Int? {
        if let i = bound[w.id], i < store.rules.count { return i }
        let rules = store.rules.enumerated()
        let free = { (i: Int) in self.boundIDs(rule: i).isEmpty }
        if let r = rules.first(where: { $0.element.app == w.bundle && $0.element.title == w.title && free($0.offset) }) {
            return r.offset
        }
        if exact { return nil }
        if let r = rules.first(where: { $0.element.app == w.bundle && $0.element.title == "*" }) { return r.offset }
        return nil
    }

    // MARK: moving

    func grabPoint(_ w: Win) -> CGPoint? {
        guard let f = w.frame else { return nil }
        switch w.bundle {
        case "com.brave.Browser", "com.google.Chrome", "com.microsoft.edgemac", "company.thebrowser.Browser":
            return CGPoint(x: f.maxX - 150, y: f.minY + 6)   // empty strip right of the tabs
        case "com.microsoft.VSCode":
            return CGPoint(x: f.minX + f.width * 0.22, y: f.minY + 12)
        default:
            return CGPoint(x: f.midX, y: f.minY + 12)
        }
    }

    /// Carry a window on the current Space to desktop `target`. You end up on `target`.
    func carry(_ w: Win, to target: Int) async -> Bool {
        let (ids, cur) = Spaces.layout()
        guard let from = ids.firstIndex(of: cur).map({ $0 + 1 }), target >= 1, target <= ids.count else { return false }
        if from == target { return true }
        guard let p = grabPoint(w) else { return false }

        NSRunningApplication(processIdentifier: w.pid)?.activate()
        AXUIElementPerformAction(w.ax, kAXRaiseAction as CFString)
        await sleep(0.3)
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
        return Spaces.index(of: w.id, in: Spaces.layout().ids) == target
    }

    func go(to target: Int) async {
        let (ids, cur) = Spaces.layout()
        guard var at = ids.firstIndex(of: cur).map({ $0 + 1 }) else { return }
        while at != target {
            Input.ctrlArrow(right: target > at)
            at += target > at ? 1 : -1
            await sleep(0.45)
        }
        await sleep(0.3)
    }

    // MARK: restore

    /// Walk each desktop; anything that belongs elsewhere gets carried there.
    @objc func restoreNow() { restore(manual: true) }

    func restore(manual: Bool = false) {
        guard !busy, AXIsProcessTrusted() else { return }
        busy = true
        Task { @MainActor in
            let (ids, cur) = Spaces.layout()
            let start = (ids.firstIndex(of: cur) ?? 0) + 1
            var moved = 0, failed = 0
            for d in 1...max(ids.count, 1) {
                // Skip desktops with nothing to move (no need to visit them).
                let here = { () -> [(Win, Int)] in
                    let ids = Spaces.layout().ids
                    return readWindows().values.compactMap { w in
                        guard Spaces.index(of: w.id, in: ids) == d, let i = self.matchRule(for: w) else { return nil }
                        let target = self.store.rules[i].space
                        if self.store.rules[i].title != "*" { self.bound[w.id] = i }
                        return target != d ? (w, target) : nil
                    }
                }
                if here().isEmpty { continue }
                await go(to: d)
                for (w, target) in here() {
                    if await carry(w, to: target) { moved += 1 } else { failed += 1 }
                    await go(to: d)
                }
            }
            await go(to: start)
            busy = false
            refresh()
            if manual || failed > 0 { notify(moved + failed == 0 ? "Everything is already in place." : "Moved \(moved) window(s)" + (failed > 0 ? ", \(failed) failed." : ".")) }
        }
    }

    // MARK: enforce (new windows)

    func observe(_ app: NSRunningApplication) {
        guard app.activationPolicy == .regular, observers[app.processIdentifier] == nil else { return }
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
        guard store.enforce, !busy else { return }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.8) { [self] in   // let the title settle
            var id: CGWindowID = 0
            guard !busy, _AXUIElementGetWindow(element, &id) == .success,
                  let w = readWindows()[id], let i = matchRule(for: w) else { return }
            let target = store.rules[i].space
            guard let now = Spaces.index(of: id, in: Spaces.layout().ids), now != target else { return }
            if store.rules[i].title != "*" { bound[id] = i }
            busy = true
            Task { @MainActor in
                _ = await carry(w, to: target)
                busy = false
            }
        }
    }

    // MARK: panel data

    func desktopName(_ d: Int) -> String { store.names[String(d)] ?? "Desktop \(d)" }

    func updateTitle() {
        let (ids, cur) = Spaces.layout()
        guard let i = ids.firstIndex(of: cur) else { statusItem.button?.title = "◫"; return }
        statusItem.button?.title = "◫ " + (store.names[String(i + 1)] ?? "\(i + 1)")
    }

    /// Rebuild what the panel shows: every desktop with its windows.
    func reloadModel() {
        model.trusted = AXIsProcessTrusted()
        model.enforce = store.enforce
        model.loginEnabled = SMAppService.mainApp.status == .enabled
        updateTitle()
        guard model.trusted else { model.sections = []; return }
        refresh()
        let (ids, current) = Spaces.layout()
        // The window server lists every window on every Space (without titles); titles come from `seen`.
        let all = CGWindowListCopyWindowInfo([.optionAll, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] ?? []
        var bySpace: [Int: [Win]] = [:]
        var unread: [Int: Set<String>] = [:]
        for info in all where (info[kCGWindowLayer as String] as? Int) == 0 {
            guard let n = info[kCGWindowNumber as String] as? Int,
                  let d = Spaces.index(of: CGWindowID(n), in: ids) else { continue }
            if let w = seen[CGWindowID(n)] { bySpace[d, default: []].append(w) }
            else if let b = info[kCGWindowBounds as String] as? [String: Double], (b["Height"] ?? 0) > 150,
                    let owner = info[kCGWindowOwnerName as String] as? String,
                    let pid = info[kCGWindowOwnerPID as String] as? pid_t,
                    pid != getpid(),
                    NSRunningApplication(processIdentifier: pid)?.activationPolicy == .regular {
                unread[d, default: []].insert(owner)
            }
        }

        var sections: [DesktopSection] = []
        for d in 1...max(ids.count, 1) {
            var rows: [WinRow] = []
            var shown = Set<Int>()
            for (i, r) in store.rules.enumerated() where r.space == d && r.title == "*" {
                rows.append(WinRow(id: "app-\(i)", windowID: nil, ruleIndex: i, bundle: r.app, appName: r.appName,
                                   title: "All \(r.appName) windows", pinned: true, note: nil, kind: .appRule))
            }
            for w in (bySpace[d] ?? []).sorted(by: { ($0.appName, $0.title) < ($1.appName, $1.title) }) {
                let i = bound[w.id]
                if let i { shown.insert(i) }
                var note: String?
                if let i, store.rules[i].space != d { note = "→ \(desktopName(store.rules[i].space))" }
                else if i == nil, let a = store.rules.first(where: { $0.app == w.bundle && $0.title == "*" }), a.space != d {
                    note = "→ \(desktopName(a.space))"
                }
                rows.append(WinRow(id: "w-\(w.id)", windowID: w.id, ruleIndex: i, bundle: w.bundle, appName: w.appName,
                                   title: w.title, pinned: i != nil, note: note, kind: .window))
            }
            for (i, r) in store.rules.enumerated()
            where r.space == d && r.title != "*" && !shown.contains(i) && boundIDs(rule: i).isEmpty {
                rows.append(WinRow(id: "r-\(i)", windowID: nil, ruleIndex: i, bundle: r.app, appName: r.appName,
                                   title: r.title, pinned: true, note: "not open", kind: .missing))
            }
            sections.append(DesktopSection(id: d, name: store.names[String(d)], isCurrent: ids[d - 1] == current,
                                           rows: rows, unreadApps: (unread[d] ?? []).sorted()))
        }
        model.sections = sections
    }

    // MARK: actions (called from the panel)

    func togglePin(_ row: WinRow, desktop d: Int, wholeApp: Bool) {
        if wholeApp {
            if let i = store.rules.firstIndex(where: { $0.app == row.bundle && $0.title == "*" }) {
                if store.rules[i].space == d { removeRule(at: i) } else { store.rules[i].space = d }
            } else {
                store.rules.append(Rule(app: row.bundle, appName: row.appName, title: "*", space: d))
            }
        } else if let i = row.ruleIndex {
            removeRule(at: i)
        } else if let id = row.windowID {
            store.rules.append(Rule(app: row.bundle, appName: row.appName, title: row.title, space: d))
            bound[id] = store.rules.count - 1
        }
        save(); reloadModel()
    }

    func removeRule(at i: Int) {
        store.rules.remove(at: i)
        bound = bound.compactMapValues { $0 == i ? nil : ($0 > i ? $0 - 1 : $0) }
    }

    func rename(_ d: Int, _ name: String) {
        let t = name.trimmingCharacters(in: .whitespaces)
        store.names[String(d)] = t.isEmpty ? nil : t
        save(); reloadModel()
    }

    /// Dragged (or "Move to") a window onto another desktop: remember it there and carry it over.
    func move(_ id: CGWindowID, to target: Int) {
        guard !busy, let w = seen[id] else { return }
        if let i = bound[id] { store.rules[i].space = target }
        else {
            store.rules.append(Rule(app: w.bundle, appName: w.appName, title: w.title, space: target))
            bound[id] = store.rules.count - 1
        }
        save()
        popover.performClose(nil)
        busy = true
        Task { @MainActor in
            let (ids, cur) = Spaces.layout()
            let start = (ids.firstIndex(of: cur) ?? 0) + 1
            var ok = true
            if let from = Spaces.index(of: id, in: ids), from != target {
                await go(to: from)
                ok = await carry(w, to: target)
                await go(to: start)
            }
            busy = false
            refresh(); updateTitle()
            if !ok { notify("Couldn't move \(w.appName) to \(desktopName(target)). It is still remembered there; try Restore.") }
        }
    }

    func pinAll() {
        refresh()
        let ids = Spaces.layout().ids
        for (id, w) in seen {
            guard let d = Spaces.index(of: id, in: ids) else { continue }
            if let i = bound[id] { store.rules[i].space = d }
            else {
                store.rules.append(Rule(app: w.bundle, appName: w.appName, title: w.title, space: d))
                bound[id] = store.rules.count - 1
            }
        }
        save(); reloadModel()
    }

    /// Switch to desktop `d` (from clicking its name in the panel).
    func goTo(_ d: Int) {
        popover.performClose(nil)
        guard !busy else { return }
        busy = true
        Task { @MainActor in
            await sleep(0.15)   // let the panel close first
            await go(to: d)
            busy = false
            updateTitle()
        }
    }

    func setEnforce(_ on: Bool) { store.enforce = on; save(); reloadModel() }

    func setLogin(_ on: Bool) {
        do { if on { try SMAppService.mainApp.register() } else { try SMAppService.mainApp.unregister() } }
        catch { notify("Couldn't change login item: \(error.localizedDescription)") }
        reloadModel()
    }

    func fixSettings() {
        popover.performClose(nil)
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
        popover.performClose(nil)
        NSWorkspace.shared.open(URL(fileURLWithPath: savePath))
    }

    func openAXSettings() {
        NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility")!)
    }

    func notify(_ text: String) {
        popover?.performClose(nil)
        let alert = NSAlert()
        alert.messageText = "Spaces Memory"
        alert.informativeText = text
        alert.addButton(withTitle: "OK")
        NSApp.activate()
        alert.runModal()
    }

    // MARK: popover

    @objc func togglePanel() {
        if popover.isShown { popover.performClose(nil); return }
        reloadModel()
        if let b = statusItem.button {
            popover.show(relativeTo: b.bounds, of: b, preferredEdge: .minY)
            NSApp.activate()
        }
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
    let id: Int          // desktop number
    let name: String?
    let isCurrent: Bool
    let rows: [WinRow]
    let unreadApps: [String]
}

final class Model: ObservableObject {
    @Published var sections: [DesktopSection] = []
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
    @State private var editing: Int?
    @State private var draft = ""
    @State private var dropTarget: Int?
    @State private var hovered: Int?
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
    func section(_ s: DesktopSection) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 6) {
                Text("\(s.id)").font(.system(size: 11, weight: .semibold).monospacedDigit())
                    .foregroundStyle(.secondary).frame(width: 14)
                if editing == s.id {
                    TextField("Desktop \(s.id)", text: $draft)
                        .textFieldStyle(.roundedBorder)
                        .focused($nameFocused)
                        .onSubmit { app.rename(s.id, draft); editing = nil }
                        .onExitCommand { editing = nil }
                    Spacer()
                } else {
                    // Clicking the number/name (anywhere left of the pencil) switches to that desktop.
                    HStack(spacing: 6) {
                        Text(s.name ?? "Desktop \(s.id)")
                            .font(.system(size: 12, weight: .semibold))
                        Spacer()
                        if s.isCurrent { Text("you are here").font(.system(size: 10)).foregroundStyle(.secondary) }
                    }
                    .contentShape(Rectangle())
                    .onTapGesture { app.goTo(s.id) }
                    .help(s.isCurrent ? "You are on this desktop" : "Go to this desktop")
                }
                Button {
                    if editing == s.id { app.rename(s.id, draft); editing = nil }
                    else { draft = s.name ?? ""; editing = s.id; nameFocused = true }
                } label: {
                    Image(systemName: editing == s.id ? "checkmark" : "pencil")
                        .foregroundStyle(.secondary)
                }
                .buttonStyle(.plain)
                .help(editing == s.id ? "Save name" : "Rename this desktop")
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
            guard let first = items.first, let id = UInt32(first) else { return false }
            app.move(CGWindowID(id), to: s.id)
            return true
        } isTargeted: { on in
            if on { dropTarget = s.id } else if dropTarget == s.id { dropTarget = nil }
        }
    }

    @ViewBuilder
    func row(_ r: WinRow, in s: DesktopSection) -> some View {
        let line = HStack(spacing: 6) {
            Button {
                app.togglePin(r, desktop: s.id, wholeApp: NSEvent.modifierFlags.contains(.option))
            } label: {
                Image(systemName: r.pinned ? "checkmark.circle.fill" : "circle")
                    .foregroundStyle(r.pinned ? Color.accentColor : Color.secondary)
            }
            .buttonStyle(.plain)
            .help(r.kind == .window
                  ? "Keep this window on \(app.desktopName(s.id)). ⌥-click: keep every \(r.appName) window here."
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
        .contextMenu {
            if let id = r.windowID {
                ForEach(model.sections.filter { $0.id != s.id }) { other in
                    Button("Move to \(other.name ?? "Desktop \(other.id)")") { app.move(id, to: other.id) }
                }
                Divider()
                Button("Keep every \(r.appName) window on \(app.desktopName(s.id))") {
                    app.togglePin(r, desktop: s.id, wholeApp: true)
                }
            }
            if r.pinned { Button("Forget") { app.togglePin(r, desktop: s.id, wholeApp: false) } }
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
                Button("Edit rules file") { app.editRules() }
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
        DesktopSection(id: 1, name: "Focus", isCurrent: true, rows: [
            w(1, term, "Terminal", "All Terminal windows", kind: .appRule),
            w(2, code, "Code", "SpacesMemory.swift — spaces-memory"),
            w(3, code, "Code", "train.py — xray-models"),
            w(4, term, "Terminal", "spaces-memory — -zsh — 120×32"),
        ], unreadApps: []),
        DesktopSection(id: 2, name: "Research", isCurrent: false, rows: [
            w(5, preview, "Preview", "survey-2026.pdf"),
            w(7, books, "Books", "Deep Learning"),
            w(8, code, "Code", "notes.md — paper-draft", pinned: true, note: "→ Writing"),
        ], unreadApps: []),
        DesktopSection(id: 3, name: "Writing", isCurrent: false, rows: [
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
