// Core logic of Spaces Memory: desktops, pins, matching windows to pins and
// planning moves. No UI and no system calls here, so all of it can be tested
// (see Tests/CoreTests.swift).

import Foundation
import CoreGraphics

// MARK: - Desktops

/// One desktop (Space). `key` is its UUID from the Spaces preferences, which
/// survives reordering and restarts; the first desktop has an empty UUID, so
/// it is called "main".
struct Desktop: Equatable {
    let spaceID: Int
    let key: String
}

/// The desktops on one display (the main one, unless said otherwise), in
/// Mission Control order. `elsewhere` holds the keys of desktops on the other
/// displays: they exist, so pins to them are neither lost nor moved here.
struct Layout: Equatable {
    var desktops: [Desktop]
    var currentSpaceID: Int
    var elsewhere: Set<String> = []

    /// Builds a layout from one display's entry of CGSCopyManagedDisplaySpaces.
    /// Only ordinary desktops (type 0) count; full-screen apps are skipped.
    static func parse(spaces: [[String: Any]], current: Int) -> Layout {
        var seenKeys = Set<String>()
        let desktops: [Desktop] = spaces.compactMap { s in
            guard (s["type"] as? Int) == 0, let id = s["ManagedSpaceID"] as? Int else { return nil }
            var key = (s["uuid"] as? String) ?? ""
            if key.isEmpty { key = "main" }
            if seenKeys.contains(key) { key = "space-\(id)" }   // never expected, but keep keys unique
            seenKeys.insert(key)
            return Desktop(spaceID: id, key: key)
        }
        return Layout(desktops: desktops, currentSpaceID: current)
    }

    var count: Int { desktops.count }
    /// 1-based desktop number of a Space ID.
    func number(ofSpace id: Int) -> Int? { desktops.firstIndex { $0.spaceID == id }.map { $0 + 1 } }
    func number(ofKey key: String) -> Int? { desktops.firstIndex { $0.key == key }.map { $0 + 1 } }
    func spaceID(of number: Int) -> Int? { desktops.indices.contains(number - 1) ? desktops[number - 1].spaceID : nil }
    func key(of number: Int) -> String? { desktops.indices.contains(number - 1) ? desktops[number - 1].key : nil }
    var currentNumber: Int? { number(ofSpace: currentSpaceID) }
    func contains(_ number: Int) -> Bool { number >= 1 && number <= desktops.count }

    /// Short description for the log, e.g. "1:main 2:9F81 3:93BB".
    var summary: String {
        desktops.enumerated().map { "\($0.offset + 1):\($0.element.key.prefix(4))" }.joined(separator: " ")
    }
}

// MARK: - Pins (saved to ~/.spaces-memory.json)

struct Rule: Codable, Equatable {
    static let anyWindow = "*"

    var app: String        // bundle id
    var appName: String
    var title: String      // last known window title; "*" = every window of the app
    var desktop: String?   // desktop key; nil only in files from before keys existed
    var space: Int         // desktop number when last seen (used only if no desktop is recognized)

    var isAppWide: Bool { title == Rule.anyWindow }
}

struct Store: Codable, Equatable {
    var rules: [Rule] = []
    var desktopNames: [String: String] = [:]   // desktop key → name
    var legacyNames: [String: String] = [:]    // desktop number → name (older files)
    var knownDesktops: [String] = []           // every desktop key seen on this Mac
    var enforce = true

    init() {}

    enum CodingKeys: String, CodingKey { case rules, desktopNames, names, knownDesktops, enforce }

    init(from d: Decoder) throws {
        let c = try d.container(keyedBy: CodingKeys.self)
        rules = try c.decodeIfPresent([Rule].self, forKey: .rules) ?? []
        desktopNames = try c.decodeIfPresent([String: String].self, forKey: .desktopNames) ?? [:]
        legacyNames = try c.decodeIfPresent([String: String].self, forKey: .names) ?? [:]
        knownDesktops = try c.decodeIfPresent([String].self, forKey: .knownDesktops) ?? []
        enforce = try c.decodeIfPresent(Bool.self, forKey: .enforce) ?? true
    }

    func encode(to e: Encoder) throws {
        var c = e.container(keyedBy: CodingKeys.self)
        try c.encode(rules, forKey: .rules)
        try c.encode(desktopNames, forKey: .desktopNames)
        if !legacyNames.isEmpty { try c.encode(legacyNames, forKey: .names) }
        try c.encode(knownDesktops, forKey: .knownDesktops)
        try c.encode(enforce, forKey: .enforce)
    }

    static func decode(_ data: Data) throws -> Store { try JSONDecoder().decode(Store.self, from: data) }

    func encoded() throws -> Data {
        let enc = JSONEncoder()
        enc.outputFormatting = [.prettyPrinted, .sortedKeys]
        return try enc.encode(self)
    }
}

// MARK: - Windows and moves

/// What the core needs to know about a live window.
struct WinKey: Hashable {
    let id: UInt32
    let bundle: String
    let title: String
}

struct Move: Equatable {
    let window: WinKey
    let from: Int
    let to: Int
}

// MARK: - Memory: pins plus which live window belongs to which pin

struct Memory {
    var store: Store
    /// Live window id → index of the pin it belongs to. Lets a pin follow its
    /// window when the title changes (browser tabs, editor files…).
    var bound: [UInt32: Int] = [:]

    init(store: Store = Store()) { self.store = store }

    // Desktops

    /// Fills in desktop keys for pins and names saved by older versions, using
    /// the desktop numbers as they are now. Returns true if anything changed.
    mutating func migrate(to layout: Layout) -> Bool {
        var changed = false
        for i in store.rules.indices where store.rules[i].desktop == nil {
            if let k = layout.key(of: store.rules[i].space) { store.rules[i].desktop = k; changed = true }
        }
        for (n, name) in store.legacyNames {
            if let num = Int(n), let k = layout.key(of: num), store.desktopNames[k] == nil {
                store.desktopNames[k] = name
            }
            changed = true
        }
        store.legacyNames = [:]
        return changed
    }

    /// True if any desktop seen before (other than "main", which every Mac has)
    /// is in this layout. If none is, the desktops were all recreated (or this
    /// is another Mac), and pins fall back to desktop numbers.
    func recognizes(_ layout: Layout) -> Bool {
        var keys = Set(store.knownDesktops)
        keys.formUnion(store.rules.compactMap(\.desktop))
        keys.formUnion(store.desktopNames.keys)
        keys.remove("main")
        return keys.contains { layout.number(ofKey: $0) != nil || layout.elsewhere.contains($0) }
    }

    /// Desktop number a pin points to now, or nil if its desktop no longer
    /// exists or is on another display.
    func number(for rule: Rule, in layout: Layout) -> Int? {
        if let k = rule.desktop {
            if let n = layout.number(ofKey: k) { return n }
            if layout.elsewhere.contains(k) || recognizes(layout) { return nil }
        }
        return layout.contains(rule.space) ? rule.space : nil
    }

    /// Records the desktops that exist and keeps each pin's fallback number
    /// current. Returns true if anything changed.
    mutating func remember(_ layout: Layout) -> Bool {
        var changed = false
        for k in layout.desktops.map(\.key) + layout.elsewhere.sorted()
        where k != "main" && !store.knownDesktops.contains(k) {
            store.knownDesktops.append(k); changed = true
        }
        for i in store.rules.indices {
            if let k = store.rules[i].desktop, let n = layout.number(ofKey: k), store.rules[i].space != n {
                store.rules[i].space = n; changed = true
            }
        }
        return changed
    }

    func name(of number: Int, in layout: Layout) -> String? {
        layout.key(of: number).flatMap { store.desktopNames[$0] }
    }

    mutating func rename(_ number: Int, to name: String, in layout: Layout) {
        guard let k = layout.key(of: number) else { return }
        let t = name.trimmingCharacters(in: .whitespacesAndNewlines)
        store.desktopNames[k] = t.isEmpty ? nil : t
    }

    // Pins

    func boundIDs(rule i: Int) -> Set<UInt32> { Set(bound.filter { $0.value == i }.keys) }

    /// Index of the pin that owns this window: the pin it is bound to, else a
    /// free pin with exactly its title, else (unless `exact`) its app's
    /// whole-app pin.
    func match(_ w: WinKey, exact: Bool = false) -> Int? {
        if let i = bound[w.id], store.rules.indices.contains(i) { return i }
        if let i = store.rules.indices.first(where: {
            let r = store.rules[$0]
            return r.app == w.bundle && !r.isAppWide && r.title == w.title && boundIDs(rule: $0).isEmpty
        }) { return i }
        if exact { return nil }
        return store.rules.indices.first { store.rules[$0].app == w.bundle && store.rules[$0].isAppWide }
    }

    /// Forget windows that no longer exist.
    mutating func prune(alive: Set<UInt32>) {
        bound = bound.filter { alive.contains($0.key) }
    }

    /// Bind windows to pins with their exact title, and let bound pins follow
    /// title changes. Returns true if a saved title changed.
    mutating func track(_ windows: [WinKey]) -> Bool {
        var changed = false
        for w in windows.sorted(by: { $0.id < $1.id }) {
            if let i = bound[w.id], store.rules.indices.contains(i) {
                if !store.rules[i].isAppWide && store.rules[i].title != w.title {
                    store.rules[i].title = w.title; changed = true
                }
            } else if let i = match(w, exact: true) {
                bound[w.id] = i
            }
        }
        return changed
    }

    /// Pin a window to a desktop (or move its existing pin there). Returns the pin's index.
    @discardableResult
    mutating func pin(_ w: WinKey, appName: String, to number: Int, in layout: Layout) -> Int {
        let key = layout.key(of: number)
        if let i = bound[w.id], store.rules.indices.contains(i), !store.rules[i].isAppWide {
            store.rules[i].desktop = key
            store.rules[i].space = number
            store.rules[i].title = w.title
            return i
        }
        store.rules.append(Rule(app: w.bundle, appName: appName, title: w.title, desktop: key, space: number))
        bound[w.id] = store.rules.count - 1
        return store.rules.count - 1
    }

    /// Pin every window of an app to a desktop; doing it again on the same desktop removes the pin.
    mutating func toggleApp(_ bundle: String, appName: String, on d: Int, in layout: Layout) {
        if let i = store.rules.firstIndex(where: { $0.app == bundle && $0.isAppWide }) {
            if number(for: store.rules[i], in: layout) == d { remove(at: i) }
            else { store.rules[i].desktop = layout.key(of: d); store.rules[i].space = d }
        } else {
            store.rules.append(Rule(app: bundle, appName: appName, title: Rule.anyWindow,
                                    desktop: layout.key(of: d), space: d))
        }
    }

    /// Point every pin on desktop `from` (only an app's, if `app` is given) at
    /// desktop `to` (number `n` on its display), e.g. after moving all of a
    /// desktop's windows. Returns how many moved.
    @discardableResult
    mutating func movePins(from: String, to: String, number n: Int, app: String? = nil) -> Int {
        var moved = 0
        for i in store.rules.indices where store.rules[i].desktop == from && (app == nil || store.rules[i].app == app) {
            store.rules[i].desktop = to; store.rules[i].space = n; moved += 1
        }
        return moved
    }

    mutating func remove(at i: Int) {
        guard store.rules.indices.contains(i) else { return }
        store.rules.remove(at: i)
        bound = bound.compactMapValues { $0 == i ? nil : ($0 > i ? $0 - 1 : $0) }
    }

    /// The pin and desktop number a window belongs on, if any.
    func target(for w: WinKey, in layout: Layout) -> (rule: Int, number: Int)? {
        guard let i = match(w), let n = number(for: store.rules[i], in: layout) else { return nil }
        return (i, n)
    }

    /// Which of these windows (each with the desktop it is on) must move, and where.
    /// Binds windows to their pins as it goes, so two windows can't claim one pin.
    mutating func plan(_ windows: [(WinKey, Int)], in layout: Layout) -> [Move] {
        var moves: [Move] = []
        for (w, at) in windows.sorted(by: { $0.0.id < $1.0.id }) {
            guard let (i, n) = target(for: w, in: layout) else { continue }
            if !store.rules[i].isAppWide { bound[w.id] = i }
            if n != at { moves.append(Move(window: w, from: at, to: n)) }
        }
        return moves
    }
}

// MARK: - Grabbing a window to move it

enum Grab {
    /// Where to press on a window's title bar (global coordinates, origin top-left).
    static func point(bundle: String, frame f: CGRect) -> CGPoint {
        switch bundle {
        case "com.brave.Browser", "com.google.Chrome", "com.microsoft.edgemac", "company.thebrowser.Browser":
            return CGPoint(x: f.maxX - 150, y: f.minY + 6)   // empty strip right of the tabs
        case "com.microsoft.VSCode":
            return CGPoint(x: f.minX + f.width * 0.22, y: f.minY + 12)
        default:
            return CGPoint(x: f.midX, y: f.minY + 12)
        }
    }

    struct OnScreen {
        let id: UInt32
        let layer: Int
        let bounds: CGRect
    }

    /// The window that would receive a click at `p`. `windows` is front to back,
    /// as CGWindowListCopyWindowInfo returns them.
    static func topWindow(at p: CGPoint, in windows: [OnScreen]) -> UInt32? {
        windows.first { $0.layer == 0 && $0.bounds.contains(p) }?.id
    }

    /// Only press when the window itself is under the pointer, so a move can
    /// never pick up a different window that is covering it.
    static func isSafe(_ id: UInt32, at p: CGPoint, in windows: [OnScreen]) -> Bool {
        topWindow(at: p, in: windows) == id
    }
}

// MARK: - Moving a window to another display

enum Placement {
    /// True if two rectangles cover mostly the same area. Used to match a
    /// display to its part of Mission Control. Displays that only touch (one
    /// above the other) share an edge but no area, so they never match.
    static func sameArea(_ a: CGRect, _ b: CGRect) -> Bool {
        let i = a.intersection(b)
        guard !i.isNull, a.width > 0, a.height > 0, b.width > 0, b.height > 0 else { return false }
        let area = i.width * i.height
        return area > a.width * a.height * 0.8 && area > b.width * b.height * 0.8
    }

    /// Where a window from display area `from` goes in display area `to`: the
    /// same offset from the top-left corner, shrunk and shifted to fit inside.
    static func frame(_ f: CGRect, from: CGRect, to: CGRect) -> CGRect {
        let w = min(f.width, to.width), h = min(f.height, to.height)
        let x = min(max(to.minX + f.minX - from.minX, to.minX), to.maxX - w)
        let y = min(max(to.minY + f.minY - from.minY, to.minY), to.maxY - h)
        return CGRect(x: x, y: y, width: w, height: h)
    }
}

// MARK: - Log

enum LogLine {
    static func move(reason: String, app: String, title: String, from: Int, to: Int, result: String) -> String {
        "move [\(reason)] \(app) \"\(title.prefix(80))\" \(from)→\(to): \(result)"
    }
}
