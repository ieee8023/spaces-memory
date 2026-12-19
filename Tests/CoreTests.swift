// Tests for Sources/Core.swift. Run with `./build.sh test` (also run by every build).
// No test framework needed: each test is a function, and a failed check prints
// where it failed and makes the run exit with an error.

import Foundation
import CoreGraphics

// MARK: - Tiny test harness

var failures = 0
var checks = 0
var currentTest = ""

func check(_ ok: Bool, _ what: @autoclosure () -> String, line: Int = #line) {
    checks += 1
    if !ok { failures += 1; print("  FAIL [\(currentTest)] line \(line): \(what())") }
}

func equal<T: Equatable>(_ a: T, _ b: T, _ what: String = "", line: Int = #line) {
    check(a == b, "\(what) expected \(b), got \(a)", line: line)
}

// MARK: - Fixtures

/// Desktops as Mission Control reports them: keyed by space id and UUID.
func spaceEntry(_ id: Int, _ uuid: String, type: Int = 0) -> [String: Any] {
    ["ManagedSpaceID": id, "uuid": uuid, "type": type]
}

let A = "AAAA-1", B = "BBBB-2", C = "CCCC-3", D = "DDDD-4", N = "NNNN-new"

/// main, A, B, C, D, on desktop 1.
func fiveDesktops(current: Int = 1) -> Layout {
    Layout.parse(spaces: [spaceEntry(1, ""), spaceEntry(5, A), spaceEntry(6, B), spaceEntry(7, C), spaceEntry(25, D)],
                 current: current)
}

func win(_ id: UInt32, _ bundle: String, _ title: String) -> WinKey { WinKey(id: id, bundle: bundle, title: title) }

let code = "com.microsoft.VSCode", brave = "com.brave.Browser", term = "com.apple.Terminal"

// MARK: - Tests: desktops

/// Plugging in a monitor that becomes the main display: the laptop keeps
/// desktops A and B. Their pins are not lost, not moved, and not replaced by
/// whatever desktop now has their old number.
func testDesktopsOnAnotherDisplayAreNotGone() {
    var m = Memory()
    m.pin(win(1, code, "pocus"), appName: "Code", to: 2, in: fiveDesktops())
    m.toggleApp(term, appName: "Terminal", on: 3, in: fiveDesktops())
    _ = m.remember(fiveDesktops())
    var monitor = Layout.parse(spaces: [spaceEntry(1, ""), spaceEntry(40, N), spaceEntry(41, "MMMM")], current: 1)
    monitor.elsewhere = [A, B]
    equal(m.number(for: m.store.rules[0], in: monitor), nil, "pin to a laptop desktop has no number on the monitor;")
    check(m.plan([(win(1, code, "pocus"), 2)], in: monitor).isEmpty, "a window is not pulled off another display")
    check(m.plan([(win(5, term, "zsh"), 1)], in: monitor).isEmpty, "nor are windows of an app pinned there")

    // Even if none of the main display's desktops were seen before.
    var fresh = Memory()
    fresh.pin(win(1, code, "pocus"), appName: "Code", to: 2, in: fiveDesktops())
    equal(fresh.number(for: fresh.store.rules[0], in: monitor), nil, "no fallback to desktop numbers;")

    // The laptop's own layout still finds them.
    var laptop = Layout.parse(spaces: [spaceEntry(5, A), spaceEntry(6, B)], current: 5)
    laptop.elsewhere = ["main", N, "MMMM"]
    equal(m.number(for: m.store.rules[0], in: laptop), 1)
}

func testRememberIncludesOtherDisplays() {
    var m = Memory()
    var l = Layout.parse(spaces: [spaceEntry(1, ""), spaceEntry(5, A)], current: 1)
    l.elsewhere = [C, B]
    check(m.remember(l), "should report a change")
    equal(m.store.knownDesktops, [A, B, C])
}

func testMovePinsToAnotherDesktop() {
    var m = Memory()
    m.pin(win(1, code, "a"), appName: "Code", to: 2, in: fiveDesktops())
    m.pin(win(2, code, "b"), appName: "Code", to: 3, in: fiveDesktops())
    m.toggleApp(term, appName: "Terminal", on: 2, in: fiveDesktops())
    equal(m.movePins(from: A, to: N, number: 4), 2)
    equal(m.store.rules.map(\.desktop), [N, B, N])
    equal(m.store.rules.map(\.space), [4, 3, 4])

    equal(m.movePins(from: N, to: C, number: 4, app: term), 1, "only that app's pins;")
    equal(m.store.rules.map(\.desktop), [N, B, C])
}

func testParseLayout() {
    let l = Layout.parse(spaces: [spaceEntry(1, ""), spaceEntry(9, "X", type: 4), spaceEntry(5, A)], current: 5)
    equal(l.count, 2, "full-screen spaces are not desktops;")
    equal(l.key(of: 1), "main", "desktop 1 has an empty UUID, so it is 'main';")
    equal(l.key(of: 2), A)
    equal(l.currentNumber, 2)
    equal(l.number(ofSpace: 9), nil)
    equal(l.key(of: 0), nil); equal(l.key(of: 3), nil)
}

func testDuplicateKeysStayUnique() {
    let l = Layout.parse(spaces: [spaceEntry(1, ""), spaceEntry(2, "")], current: 1)
    check(l.key(of: 1) != l.key(of: 2), "two desktops must never share a key")
}

/// The bug that was reported: a new desktop is inserted at position 2, so
/// the POCUS desktop goes from 4th to 5th. Its pins and its name must follow it.
func testPinsAndNamesFollowDesktopWhenOneIsInserted() {
    let before = fiveDesktops()
    var m = Memory()
    m.pin(win(10, code, "main.pdf — pocus-analysis"), appName: "Code", to: 4, in: before)
    m.rename(4, to: "POCUS", in: before)

    let after = Layout.parse(spaces: [spaceEntry(1, ""), spaceEntry(44, N), spaceEntry(5, A), spaceEntry(6, B),
                                      spaceEntry(7, C), spaceEntry(25, D)], current: 1)
    equal(m.number(for: m.store.rules[0], in: after), 5, "pin follows its desktop;")
    equal(m.name(of: 5, in: after), "POCUS", "name follows its desktop;")
    equal(m.name(of: 4, in: after), nil, "the desktop now 4th is a different one;")
}

func testPinsFollowDesktopsWhenReordered() {
    var m = Memory()
    m.pin(win(1, term, "a"), appName: "Terminal", to: 2, in: fiveDesktops())
    let reordered = Layout.parse(spaces: [spaceEntry(1, ""), spaceEntry(6, B), spaceEntry(7, C), spaceEntry(5, A),
                                          spaceEntry(25, D)], current: 1)
    equal(m.number(for: m.store.rules[0], in: reordered), 4)
}

func testRemovedDesktopIsNotReplacedBySomeOtherOne() {
    var m = Memory()
    m.pin(win(1, term, "a"), appName: "Terminal", to: 3, in: fiveDesktops())   // desktop B
    m.pin(win(2, term, "b"), appName: "Terminal", to: 2, in: fiveDesktops())   // desktop A
    let withoutB = Layout.parse(spaces: [spaceEntry(1, ""), spaceEntry(5, A), spaceEntry(7, C), spaceEntry(25, D)], current: 1)
    equal(m.number(for: m.store.rules[0], in: withoutB), nil, "pin on a removed desktop must not move windows elsewhere;")
    equal(m.number(for: m.store.rules[1], in: withoutB), 2)
}

func testFallsBackToNumbersWhenNoDesktopIsRecognized() {
    var m = Memory()
    m.pin(win(1, term, "a"), appName: "Terminal", to: 3, in: fiveDesktops())
    let fresh = Layout.parse(spaces: [spaceEntry(1, "Q1"), spaceEntry(2, "Q2"), spaceEntry(3, "Q3")], current: 1)
    equal(m.number(for: m.store.rules[0], in: fresh), 3, "all desktops new (e.g. another Mac): use the number;")
    let small = Layout.parse(spaces: [spaceEntry(1, "Q1")], current: 1)
    equal(m.number(for: m.store.rules[0], in: small), nil, "number beyond the last desktop;")
}

func testRememberKeepsFallbackCurrent() {
    var m = Memory()
    m.pin(win(1, term, "a"), appName: "Terminal", to: 5, in: fiveDesktops())
    let inserted = Layout.parse(spaces: [spaceEntry(1, ""), spaceEntry(44, N), spaceEntry(5, A), spaceEntry(6, B),
                                         spaceEntry(7, C), spaceEntry(25, D)], current: 1)
    check(m.remember(inserted), "should report a change")
    equal(m.store.rules[0].space, 6)
    equal(m.store.knownDesktops, [N, A, B, C, D], "every desktop except main is remembered;")
    check(!m.remember(inserted), "no change the second time")
}

/// Only one desktop has pins and it gets deleted: its windows must stay put,
/// not go to whichever desktop now has its old number.
func testDeletedOnlyPinnedDesktopDoesNotFallBack() {
    var m = Memory()
    _ = m.remember(fiveDesktops())
    m.pin(win(1, code, "x"), appName: "Code", to: 3, in: fiveDesktops())   // desktop B
    let withoutB = Layout.parse(spaces: [spaceEntry(1, ""), spaceEntry(5, A), spaceEntry(7, C)], current: 1)
    equal(m.number(for: m.store.rules[0], in: withoutB), nil)
}

/// Every desktop except the first got a new ID: "main" alone doesn't count as
/// recognizing the layout, so pins fall back to their numbers.
func testMainAloneDoesNotCountAsRecognized() {
    var m = Memory()
    _ = m.remember(fiveDesktops())
    m.pin(win(1, code, "x"), appName: "Code", to: 3, in: fiveDesktops())
    let regenerated = Layout.parse(spaces: [spaceEntry(1, ""), spaceEntry(2, "R1"), spaceEntry(3, "R2")], current: 1)
    equal(m.number(for: m.store.rules[0], in: regenerated), 3)
}

func testRenameClearsWithBlankName() {
    var m = Memory()
    let l = fiveDesktops()
    m.rename(2, to: "  Research  ", in: l)
    equal(m.name(of: 2, in: l), "Research", "trimmed;")
    m.rename(2, to: "   ", in: l)
    equal(m.name(of: 2, in: l), nil)
    m.rename(9, to: "Nope", in: l)
    check(m.store.desktopNames.isEmpty, "renaming a desktop that doesn't exist does nothing")
}

// MARK: - Tests: saved file

func testReadsFileFromPreviousVersionAndMigrates() throws {
    let old = """
    {"enforce": true, "names": {"2": "ATorrents", "4": "POCUS"},
     "rules": [{"app": "com.microsoft.VSCode", "appName": "Code", "space": 4, "title": "main.pdf — pocus-analysis"},
               {"app": "com.apple.Terminal", "appName": "Terminal", "space": 1, "title": "*"}]}
    """
    let store = try Store.decode(Data(old.utf8))
    equal(store.rules.count, 2)
    equal(store.rules[0].desktop, nil, "old files have no desktop keys;")
    equal(store.legacyNames["4"], "POCUS")

    var m = Memory(store: store)
    let l = fiveDesktops()
    check(m.migrate(to: l), "migration reports a change")
    equal(m.store.rules[0].desktop, C)
    equal(m.store.rules[1].desktop, "main")
    equal(m.name(of: 4, in: l), "POCUS")
    equal(m.name(of: 2, in: l), "ATorrents")
    check(m.store.legacyNames.isEmpty, "old names are converted")
    check(!m.migrate(to: l), "second migration changes nothing")
}

func testMigrationKeepsNamesAlreadySet() throws {
    var s = Store()
    s.desktopNames[A] = "Kept"
    s.legacyNames["2"] = "Old"
    var m = Memory(store: s)
    _ = m.migrate(to: fiveDesktops())
    equal(m.store.desktopNames[A], "Kept")
}

func testSaveAndLoadRoundTrip() throws {
    var m = Memory()
    let l = fiveDesktops()
    m.pin(win(1, code, "x — proj"), appName: "Code", to: 3, in: l)
    m.toggleApp(term, appName: "Terminal", on: 2, in: l)
    m.rename(3, to: "Work", in: l)
    m.store.enforce = false
    let back = try Store.decode(m.store.encoded())
    equal(back, m.store)
    let json = String(decoding: try m.store.encoded(), as: UTF8.self)
    check(!json.contains("\"names\""), "no legacy names written")
}

func testEmptyOrPartialFileGivesDefaults() throws {
    let s = try Store.decode(Data("{}".utf8))
    equal(s.rules.count, 0); equal(s.enforce, true)
}

func testCorruptFileThrows() {
    check((try? Store.decode(Data("{not json".utf8))) == nil, "corrupt file must throw (so it is not overwritten)")
}

// MARK: - Tests: matching windows to pins

func testExactTitleWinsOverWholeApp() {
    var m = Memory()
    let l = fiveDesktops()
    m.toggleApp(code, appName: "Code", on: 2, in: l)
    m.pin(win(1, code, "notes — paper"), appName: "Code", to: 4, in: l)
    m.bound = [:]   // as after a restart
    equal(m.target(for: win(50, code, "notes — paper"), in: l)?.number, 4)
    equal(m.target(for: win(51, code, "other — thing"), in: l)?.number, 2, "other windows use the whole-app pin;")
    equal(m.target(for: win(52, brave, "notes — paper"), in: l)?.number, nil, "other apps don't match;")
}

func testTwoWindowsCannotClaimOnePin() {
    var m = Memory()
    let l = fiveDesktops()
    m.pin(win(1, term, "bash"), appName: "Terminal", to: 3, in: l)
    m.bound = [:]
    let moves = m.plan([(win(100, term, "bash"), 1), (win(101, term, "bash"), 1)], in: l)
    equal(moves.count, 1, "only one of two identical windows moves;")
    equal(moves.first?.window.id, 100)
}

func testTitleFollowingSurvivesRestart() {
    var m = Memory()
    let l = fiveDesktops()
    m.pin(win(7, brave, "Inbox - Mail - Brave"), appName: "Brave", to: 2, in: l)
    check(m.track([win(7, brave, "Calendar - Brave")]), "title change is saved")
    equal(m.store.rules[0].title, "Calendar - Brave")
    // Restart: new window ids, window reopens with its last title.
    m.bound = [:]
    let moves = m.plan([(win(900, brave, "Calendar - Brave"), 1)], in: l)
    equal(moves, [Move(window: win(900, brave, "Calendar - Brave"), from: 1, to: 2)])
}

func testTrackBindsExactTitlesOnly() {
    var m = Memory()
    let l = fiveDesktops()
    m.pin(win(1, code, "a — x"), appName: "Code", to: 2, in: l)
    m.toggleApp(term, appName: "Terminal", on: 3, in: l)
    m.bound = [:]
    _ = m.track([win(5, code, "a — x"), win(6, term, "zsh")])
    equal(m.bound[5], 0)
    equal(m.bound[6], nil, "whole-app pins are not bound to one window;")
}

func testPruneForgetsClosedWindows() {
    var m = Memory()
    m.pin(win(1, term, "a"), appName: "Terminal", to: 2, in: fiveDesktops())
    m.prune(alive: [2, 3])
    check(m.bound.isEmpty, "closed window unbound")
}

func testRemoveShiftsBindings() {
    var m = Memory()
    let l = fiveDesktops()
    m.pin(win(1, term, "a"), appName: "Terminal", to: 2, in: l)
    m.pin(win(2, term, "b"), appName: "Terminal", to: 3, in: l)
    m.pin(win(3, term, "c"), appName: "Terminal", to: 4, in: l)
    m.remove(at: 1)
    equal(m.bound[1], 0); equal(m.bound[2], nil); equal(m.bound[3], 1)
    equal(m.store.rules[1].title, "c")
    m.remove(at: 99)   // out of range is ignored
    equal(m.store.rules.count, 2)
}

func testPinningAgainMovesTheSamePin() {
    var m = Memory()
    let l = fiveDesktops()
    let w = win(1, code, "x")
    m.pin(w, appName: "Code", to: 2, in: l)
    m.pin(w, appName: "Code", to: 5, in: l)
    equal(m.store.rules.count, 1, "no duplicate pin;")
    equal(m.store.rules[0].desktop, D)
}

func testToggleAppPinTwiceRemovesIt() {
    var m = Memory()
    let l = fiveDesktops()
    m.toggleApp(term, appName: "Terminal", on: 2, in: l)
    m.toggleApp(term, appName: "Terminal", on: 3, in: l)
    equal(m.store.rules.count, 1); equal(m.store.rules[0].desktop, B, "moved to the new desktop;")
    m.toggleApp(term, appName: "Terminal", on: 3, in: l)
    check(m.store.rules.isEmpty, "same desktop again removes it")
}

// MARK: - Tests: planning restores

func testPlanOnlyMovesMisplacedWindows() {
    var m = Memory()
    let l = fiveDesktops()
    m.pin(win(1, code, "home"), appName: "Code", to: 1, in: l)
    m.pin(win(2, code, "pocus"), appName: "Code", to: 5, in: l)
    m.bound = [:]
    let moves = m.plan([(win(10, code, "home"), 1), (win(11, code, "pocus"), 3), (win(12, brave, "unpinned"), 3)], in: l)
    equal(moves, [Move(window: win(11, code, "pocus"), from: 3, to: 5)])
}

func testPlanSkipsPinsForRemovedDesktops() {
    var m = Memory()
    _ = m.remember(fiveDesktops())
    m.pin(win(1, code, "x"), appName: "Code", to: 3, in: fiveDesktops())   // desktop B
    m.bound = [:]
    let withoutB = Layout.parse(spaces: [spaceEntry(1, ""), spaceEntry(5, A), spaceEntry(7, C)], current: 1)
    check(m.plan([(win(9, code, "x"), 1)], in: withoutB).isEmpty, "nothing moves to a desktop that is gone")
}

/// After a desktop is inserted, a restore must not move anything: every window is
/// still on its own desktop, only the numbers changed.
func testInsertedDesktopCausesNoMoves() {
    var m = Memory()
    let before = fiveDesktops()
    m.pin(win(1, code, "pocus"), appName: "Code", to: 4, in: before)
    m.pin(win(2, brave, "torrents"), appName: "Brave", to: 2, in: before)
    let after = Layout.parse(spaces: [spaceEntry(1, ""), spaceEntry(44, N), spaceEntry(5, A), spaceEntry(6, B),
                                      spaceEntry(7, C), spaceEntry(25, D)], current: 1)
    m.bound = [:]
    check(m.plan([(win(1, code, "pocus"), 5), (win(2, brave, "torrents"), 3)], in: after).isEmpty,
          "windows on their own desktops stay put")
}

// MARK: - Tests: grabbing windows

func testGrabPointIsInsideTitleBar() {
    let f = CGRect(x: 100, y: 50, width: 1000, height: 700)
    for b in [code, brave, term, "com.google.Chrome", "com.apple.TextEdit"] {
        let p = Grab.point(bundle: b, frame: f)
        check(f.contains(p), "\(b) grab point inside window")
        check(p.y - f.minY <= 20, "\(b) grab point in title bar")
    }
    let bp = Grab.point(bundle: brave, frame: f)
    check(bp.x > f.midX, "browsers grabbed right of the tabs")
}

func testOnlyGrabsWhenWindowIsOnTop() {
    let mine = Grab.OnScreen(id: 1, layer: 0, bounds: CGRect(x: 0, y: 0, width: 500, height: 400))
    let cover = Grab.OnScreen(id: 2, layer: 0, bounds: CGRect(x: 200, y: 0, width: 300, height: 300))
    let menuBar = Grab.OnScreen(id: 3, layer: 25, bounds: CGRect(x: 0, y: 0, width: 2000, height: 30))
    check(Grab.isSafe(1, at: CGPoint(x: 50, y: 10), in: [menuBar, cover, mine]), "uncovered part is safe")
    check(!Grab.isSafe(1, at: CGPoint(x: 250, y: 10), in: [menuBar, cover, mine]), "covered part is not safe")
    check(!Grab.isSafe(1, at: CGPoint(x: 900, y: 10), in: [mine]), "outside the window is not safe")
    equal(Grab.topWindow(at: CGPoint(x: 250, y: 10), in: [menuBar, cover, mine]), 2)
}

func testPlacementKeepsOffsetAndFits() {
    let laptop = CGRect(x: 0, y: 1890, width: 1800, height: 1131)
    let monitor = CGRect(x: 0, y: 31, width: 3360, height: 1859)
    equal(Placement.frame(CGRect(x: 100, y: 1990, width: 800, height: 600), from: laptop, to: monitor),
          CGRect(x: 100, y: 131, width: 800, height: 600), "same offset from the top-left;")
    let big = Placement.frame(CGRect(x: 3000, y: 0, width: 4000, height: 900), from: monitor, to: laptop)
    equal(big.width, 1800, "shrunk to fit;")
    check(laptop.contains(big), "inside the target display: \(big)")
}

/// The bug that removed desktops on the wrong display: the laptop sits right
/// below the monitor, so their rectangles share an edge. That must not match.
func testDisplaysThatTouchDontMatch() {
    let monitor = CGRect(x: 0, y: 0, width: 3360, height: 1890)
    let laptop = CGRect(x: 0, y: 1890, width: 1800, height: 1169)
    check(!Placement.sameArea(monitor, laptop), "touching displays are different displays")
    check(!Placement.sameArea(laptop, monitor), "either way round")
    check(Placement.sameArea(laptop, laptop), "a display matches itself")
    check(Placement.sameArea(CGRect(x: 0, y: 1890, width: 1800, height: 1131), laptop), "nearly the same area matches")
    check(!Placement.sameArea(CGRect(x: 0, y: 0, width: 1800, height: 1169), monitor), "a smaller display inside a bigger one doesn't")
}

func testLogLine() {
    let s = LogLine.move(reason: "restore", app: "Code", title: String(repeating: "x", count: 200), from: 3, to: 5, result: "ok")
    check(s.hasPrefix("move [restore] Code \""), "log line format")
    check(s.hasSuffix("3→5: ok"), "log line ends with result")
    check(s.count < 140, "long titles are shortened")
}

// MARK: - Runner

@main
struct Runner {
    static func main() {
        let tests: [(String, () throws -> Void)] = [
            ("parse layout", testParseLayout),
            ("duplicate keys stay unique", testDuplicateKeysStayUnique),
            ("pins and names follow desktop when one is inserted", testPinsAndNamesFollowDesktopWhenOneIsInserted),
            ("pins follow desktops when reordered", testPinsFollowDesktopsWhenReordered),
            ("removed desktop is not replaced", testRemovedDesktopIsNotReplacedBySomeOtherOne),
            ("fallback to numbers when nothing recognized", testFallsBackToNumbersWhenNoDesktopIsRecognized),
            ("fallback numbers kept current", testRememberKeepsFallbackCurrent),
            ("deleted only-pinned desktop doesn't fall back", testDeletedOnlyPinnedDesktopDoesNotFallBack),
            ("main alone doesn't count as recognized", testMainAloneDoesNotCountAsRecognized),
            ("rename", testRenameClearsWithBlankName),
            ("read and migrate previous file", testReadsFileFromPreviousVersionAndMigrates),
            ("migration keeps names", testMigrationKeepsNamesAlreadySet),
            ("save/load round trip", testSaveAndLoadRoundTrip),
            ("empty file gives defaults", testEmptyOrPartialFileGivesDefaults),
            ("corrupt file throws", testCorruptFileThrows),
            ("exact title wins over whole app", testExactTitleWinsOverWholeApp),
            ("two windows can't claim one pin", testTwoWindowsCannotClaimOnePin),
            ("title following survives restart", testTitleFollowingSurvivesRestart),
            ("track binds exact titles only", testTrackBindsExactTitlesOnly),
            ("prune forgets closed windows", testPruneForgetsClosedWindows),
            ("remove shifts bindings", testRemoveShiftsBindings),
            ("pinning again moves the same pin", testPinningAgainMovesTheSamePin),
            ("whole-app pin toggles", testToggleAppPinTwiceRemovesIt),
            ("plan only moves misplaced windows", testPlanOnlyMovesMisplacedWindows),
            ("plan skips removed desktops", testPlanSkipsPinsForRemovedDesktops),
            ("inserted desktop causes no moves", testInsertedDesktopCausesNoMoves),
            ("grab point inside title bar", testGrabPointIsInsideTitleBar),
            ("only grab when window is on top", testOnlyGrabsWhenWindowIsOnTop),
            ("desktops on another display are not gone", testDesktopsOnAnotherDisplayAreNotGone),
            ("remember includes other displays", testRememberIncludesOtherDisplays),
            ("move pins to another desktop", testMovePinsToAnotherDesktop),
            ("placement keeps offset and fits", testPlacementKeepsOffsetAndFits),
            ("displays that touch don't match", testDisplaysThatTouchDontMatch),
            ("log line", testLogLine),
        ]
        for (name, t) in tests {
            currentTest = name
            let before = failures
            do { try t() } catch { failures += 1; print("  FAIL [\(name)] threw \(error)") }
            print((failures == before ? "ok    " : "FAILED ") + name)
        }
        print("\n\(tests.count) tests, \(checks) checks, \(failures) failures")
        exit(failures == 0 ? 0 : 1)
    }
}
