// The window switcher's list: every window of every regular app, on every
// Space and display, with the AX element needed to focus it.
//
// Two sources, and why both
// -------------------------
// *Which* windows exist, who owns them and which Space each is on comes from
// WindowServer (`SkyLight` plus the public `CGWindowList`). That needs no TCC
// grant and costs about 3 ms.
//
// *What they are called*, and whether each is a window at all, comes from AX.
// The WindowServer routes to a title (`kCGWindowName`, `kCGSWindowTitle`) sit
// behind Screen Recording, a grant LoFi deliberately does not ask for, and
// WindowServer cannot tell a document window from the helper and offscreen
// surfaces apps keep at the same layer. AX can: a real window has the subrole
// `AXStandardWindow` or `AXDialog`.
//
// Why the AX half runs off the main thread, under a deadline
// ----------------------------------------------------------
// Every AX read is a message the *other* app's main thread has to answer. An
// app that is busy answers late, and one that is hung does not answer until
// the 250 ms messaging timeout (README gotcha 33), per read. A summon that
// waited on those reads in turn would stall for as long as the slowest app
// took, and a hung app is exactly when someone reaches for a launcher to get
// away from it.
//
// So a summon starts one refresh per app, all at once, and waits for them only
// until `summonDeadline`. An app that answers in time is listed from what it
// just said. One that does not is listed from what it said last time, and its
// refresh carries on in the background for the next summon. An app that did
// not answer at all is still refreshed at every summon but is not waited for
// again until it has answered, so a hung app costs one summon the deadline and
// not every summon. And the wait usually costs nothing, because
// `AppDelegate.summonPanel` starts the refreshes first and spends longer than
// they take on discovering the installed apps.
//
// The alternative that was not built is the one AltTab uses: an `AXObserver`
// per app and per window, keeping a live model that a summon only has to
// read. It answers in zero time, but it is a second, permanently running
// subsystem with its own lifecycle bugs, and the measurements did not call
// for it: reading every app in turn, as the spike before this did, took
// 4-34 ms on 56 of the 61 summons in its two longest test logs and 48-62 ms
// on the other five. What needed designing out was the worst case, not the
// typical one.
//
// Windows on other Spaces
// -----------------------
// `kAXWindowsAttribute` lists only the windows on the Spaces being shown. The
// AX element of any other window is found by `remoteTokenScan`, which is
// brute force: up to 1000 round trips to the app. Elements are therefore kept
// for as long as their window stays off the Spaces being shown, and `warm`
// refreshes the catalog at launch and on every Space change, when a newly
// shown Space's windows can be read the cheap way. Between them a scan almost
// never coincides with a summon, and when one does it runs in that app's own
// refresh, beside the others and under the same deadline.
//
// On a Space being shown the app's own list is the authority, and a cached
// element counts for nothing there. WindowServer goes on listing a window that
// has closed while its app kept the surface, and a tab that is no longer the
// selected one; the app's list is what leaves them out.
//
// A window with no AX element is not listed. Without an element there is no
// subrole to tell a window from a helper surface, no title to show, and
// nothing to raise. The spike this grew out of showed such windows as
// placeholder rows so that its test stayed runnable. One of its logs has a
// placeholder in six summons, and it bears the rule out: it was a Chrome
// surface that a full scan could not find, and that Chrome's own window list
// left out in both summons taken while its Space was the one being shown. It
// was never a window.

import AppKit
import ApplicationServices
import os

// Failure sites log at `.error`, a summon that did not wait for every app at
// `.notice`, and the routine per-summon figures at `.info`, which the unified
// log keeps only briefly (README gotcha 25). The README's *Window switcher*
// section has the command that reads them back. Window titles are never
// logged.
private let log = Logger(subsystem: "dev.jplein.lofi", category: "window-switcher")

private func milliseconds(since start: DispatchTime) -> Int {
    Int((DispatchTime.now().uptimeNanoseconds - start.uptimeNanoseconds) / 1_000_000)
}

/// One window the switcher lists and can focus.
struct SwitcherWindow {
    let id: CGWindowID
    let pid: pid_t
    /// The AX title, or the app's name when the window has none.
    let title: String
    let appName: String
    let bundleId: String?
    let bundlePath: String?
    /// `"Desktop 2"` / `"Full screen"` for a window that is not on a Space
    /// being shown, so the row can say that picking it will switch Space;
    /// nil for a window that is.
    let spaceLabel: String?
}

enum WindowCatalog {
    // MARK: - Tunables

    /// How long a summon waits for the per-app refreshes, counted from when
    /// they were started. It is more than the slowest whole-list read in the
    /// spike's logs (62 ms, with every app read in turn and one of them given
    /// a full, fruitless remote-token scan), and one app's share of that is
    /// smaller still. And it is well under the 250 ms AX messaging timeout,
    /// so an app that is not answering misses the deadline instead of holding
    /// the summon to it.
    private static let summonDeadline: TimeInterval = 0.1
    /// AX element ids to try per app. AltTab's figure: high enough to reach
    /// the windows of long-lived processes, low enough to stay affordable.
    private static let remoteTokenIdLimit: UInt64 = 1000
    /// Ceiling on one app's scan within one refresh. It runs off the main
    /// thread, so this bounds how long an app that answers slowly keeps its
    /// queue busy, not the summon. A scan it cuts short carries on from the
    /// same id at the next refresh (`AppFacts.scanProgress`).
    private static let scanBudget: TimeInterval = 0.2

    // MARK: - State

    /// What AX has said about one app's windows.
    private struct AppFacts {
        /// AX elements of the app's real windows (subrole standard window or
        /// dialog). For a window on a Space being shown, the one the app
        /// listed at the last refresh; for any other window, the one found
        /// for it earlier, kept for as long as WindowServer lists the window.
        var elements: [CGWindowID: AXUIElement] = [:]
        var titles: [CGWindowID: String] = [:]
        /// Window ids a *completed* scan failed to find. Plenty of layer-0
        /// windows are not AX windows at all, and without this every refresh
        /// would spend a full scan on them again.
        var scannedWithoutMatch: Set<CGWindowID> = []
        /// Where a scan that ran out of budget stopped, and what it was
        /// looking for. Without it every refresh would cover the same first
        /// ids again and an app too slow to be scanned inside one budget
        /// would never be scanned to the end.
        var scanProgress: ScanProgress?
        /// Set when `wake` has been tried and cleared when the app next lists
        /// a window, so an app that stays empty-handed is tried only once.
        var woken = false
        /// The app did not answer the last refresh. A summon does not wait
        /// for an app in this state; see `begin`.
        var silent = false
    }

    private struct ScanProgress {
        /// Ids below `nextId` have been tried for every one of these.
        let wanted: Set<CGWindowID>
        let nextId: UInt64
    }

    /// Guards `facts` and `outstanding`, which the refreshes write from
    /// background threads and the summon reads on the main one.
    private static let lock = NSLock()
    private static var facts: [pid_t: AppFacts] = [:]
    /// Refreshes started and not yet finished, per app.
    private static var outstanding: [pid_t: Int] = [:]

    /// One serial queue per app, all feeding `pool`. Serial, so that two
    /// refreshes of one app finish in the order they were started and the
    /// newer one's answer is the one that stays; separate, so that a slow app
    /// delays nobody else. Main thread only.
    private static var queues: [pid_t: DispatchQueue] = [:]
    private static let pool = DispatchQueue(
        label: "dev.jplein.lofi.window-catalog", qos: .userInteractive, attributes: .concurrent)
    /// Main thread only.
    private static var reportedUnavailable = false

    // MARK: - WindowServer snapshot

    fileprivate struct WindowSnapshot {
        let id: CGWindowID
        let pid: pid_t
        /// On a Space some display is showing.
        let onShownSpace: Bool
        let spaceLabel: String?
    }

    fileprivate struct AppSnapshot {
        let pid: pid_t
        let name: String
        let bundleId: String?
        let bundlePath: String?
        var windows: [WindowSnapshot] = []
        /// WindowServer is drawing something of this app's that looks like a
        /// window. See `wake`.
        var showsAWindow = false
    }

    private struct LayerZeroWindow {
        let pid: pid_t
        /// Big enough and opaque enough to be something a user sees. Only
        /// `wake` relies on it; what gets *listed* is decided by AX subrole.
        let looksLikeAWindow: Bool
    }

    /// Layer-0 windows of every process, from the public `CGWindowList`. Ids,
    /// owners and bounds need no TCC grant; only the titles (never read here)
    /// sit behind Screen Recording.
    private static func layerZeroWindows() -> [CGWindowID: LayerZeroWindow] {
        let list =
            (CGWindowListCopyWindowInfo([.optionAll], kCGNullWindowID) as? [[String: Any]]) ?? []
        var out: [CGWindowID: LayerZeroWindow] = [:]
        for entry in list {
            guard (entry[kCGWindowLayer as String] as? Int) == 0,
                let id = entry[kCGWindowNumber as String] as? CGWindowID,
                let pid = entry[kCGWindowOwnerPID as String] as? pid_t
            else { continue }
            let bounds = (entry[kCGWindowBounds as String] as? [String: CGFloat]) ?? [:]
            let alpha = (entry[kCGWindowAlpha as String] as? Double) ?? 0
            out[id] = LayerZeroWindow(
                pid: pid,
                looksLikeAWindow: (bounds["Width"] ?? 0) >= 200 && (bounds["Height"] ?? 0) >= 100
                    && alpha > 0)
        }
        return out
    }

    /// Front-to-back position of each window being drawn right now.
    ///
    /// A second `CGWindowList` call because the `.optionAll` list above is not
    /// in front-to-back order, and does not even put the drawn windows first
    /// (checked on macOS 27.3.1). Only `.optionOnScreenOnly` is ordered.
    private static func frontToBackRanks() -> [CGWindowID: Int] {
        let list =
            (CGWindowListCopyWindowInfo([.optionOnScreenOnly], kCGNullWindowID)
                as? [[String: Any]]) ?? []
        var ranks: [CGWindowID: Int] = [:]
        for entry in list {
            guard let id = entry[kCGWindowNumber as String] as? CGWindowID else { continue }
            ranks[id] = ranks.count
        }
        return ranks
    }

    /// The windows of every regular app as WindowServer has them now, in the
    /// order the rows will take: what is being drawn first, front to back
    /// (the nearest thing macOS has to the most-recently-used order the Linux
    /// backends list windows in), then everything else by Space, in Mission
    /// Control order.
    ///
    /// Nil when the private symbols are missing. Main thread only.
    private static func snapshot() -> (apps: [AppSnapshot], windows: [WindowSnapshot])? {
        guard SkyLight.isAvailable, let spaces = SkyLight.spaces() else {
            if !reportedUnavailable {
                reportedUnavailable = true
                log.error("SkyLight symbols unavailable on this macOS; no window rows")
            }
            return nil
        }
        let layerZero = layerZeroWindows()
        let ranks = frontToBackRanks()

        // Window id -> index into `spaces.order`. A window can sit on several
        // Spaces ("assign to all desktops"); prefer one being shown, so that
        // it counts as reachable without a switch.
        var spaceIndexOf: [CGWindowID: Int] = [:]
        for (index, space) in spaces.order.enumerated() {
            for id in SkyLight.windowIds(on: space) where layerZero[id] != nil {
                if spaceIndexOf[id] == nil || spaces.shown.contains(space) {
                    spaceIndexOf[id] = index
                }
            }
        }

        var apps: [pid_t: AppSnapshot] = [:]
        var skipped: Set<pid_t> = [getpid()]
        var windows: [WindowSnapshot] = []
        let ordered = spaceIndexOf.sorted { lhs, rhs in
            let lhsKey = (ranks[lhs.key] ?? Int.max, lhs.value, lhs.key)
            let rhsKey = (ranks[rhs.key] ?? Int.max, rhs.value, rhs.key)
            return lhsKey < rhsKey
        }
        for (id, spaceIndex) in ordered {
            guard let info = layerZero[id], !skipped.contains(info.pid) else { continue }
            if apps[info.pid] == nil {
                // Regular apps only: agents and system UI own layer-0 windows
                // too.
                guard let app = NSRunningApplication(processIdentifier: info.pid),
                    app.activationPolicy == .regular
                else {
                    skipped.insert(info.pid)
                    continue
                }
                apps[info.pid] = AppSnapshot(
                    pid: info.pid, name: app.localizedName ?? "",
                    bundleId: app.bundleIdentifier, bundlePath: app.bundleURL?.path)
            }
            let space = spaces.order[spaceIndex]
            let onShownSpace = spaces.shown.contains(space)
            let window = WindowSnapshot(
                id: id, pid: info.pid, onShownSpace: onShownSpace,
                spaceLabel: onShownSpace ? nil : spaces.labels[space])
            windows.append(window)
            apps[info.pid]?.windows.append(window)
            if ranks[id] != nil && info.looksLikeAWindow {
                apps[info.pid]?.showsAWindow = true
            }
        }
        return (Array(apps.values), windows)
    }

    // MARK: - Refreshing

    /// A refresh in flight. `windows()` waits for it, up to the deadline.
    struct Refresh {
        fileprivate let apps: [pid_t: AppSnapshot]
        fileprivate let ordered: [WindowSnapshot]
        fileprivate let group: DispatchGroup
        /// `DispatchTime` and not the wall clock, which can be stepped while
        /// a summon is waiting on it.
        fileprivate let started: DispatchTime

        /// The window rows for this summon. Call on the main thread, once,
        /// as late in the summon as possible: the refreshes have been running
        /// since `beginRefresh`, so whatever the summon does in between is
        /// time this does not have to wait.
        func windows() -> [SwitcherWindow] {
            let waitedFrom = DispatchTime.now()
            _ = group.wait(timeout: started + WindowCatalog.summonDeadline)

            var out: [SwitcherWindow] = []
            WindowCatalog.lock.lock()
            for window in ordered {
                guard let app = apps[window.pid],
                    let known = WindowCatalog.facts[window.pid],
                    known.elements[window.id] != nil
                else { continue }
                let title = known.titles[window.id] ?? ""
                out.append(
                    SwitcherWindow(
                        id: window.id, pid: window.pid,
                        title: title.isEmpty ? app.name : title, appName: app.name,
                        bundleId: app.bundleId, bundlePath: app.bundlePath,
                        spaceLabel: window.spaceLabel))
            }
            // Apps with a refresh still running: the ones that missed the
            // deadline, and the ones this summon did not wait for at all
            // (see `begin`).
            let late = apps.keys.filter { WindowCatalog.outstanding[$0] != nil }.sorted()
            WindowCatalog.lock.unlock()

            let totalMs = milliseconds(since: started)
            let waitedMs = milliseconds(since: waitedFrom)
            let summary =
                "listed \(out.count) of \(ordered.count) candidate windows across "
                + "\(apps.count) apps, \(totalMs) ms after the refresh began; the summon "
                + "waited \(waitedMs) ms"
            if late.isEmpty {
                log.info("\(summary, privacy: .public)")
            } else {
                // Worth a persisted line: these apps were listed from what
                // they said at an earlier summon, so a stale title or a
                // missing new window traces back to here.
                let stale = "\(summary); pids \(late) had not answered and are listed from before"
                log.notice("\(stale, privacy: .public)")
            }
            return out
        }
    }

    /// Take a WindowServer snapshot and start one AX refresh per app. Returns
    /// at once; `Refresh.windows()` collects the result. Nil when the switcher
    /// is unavailable on this OS. Main thread only.
    ///
    /// The caller must hold the Accessibility grant: without it every AX read
    /// fails and nothing would be listed.
    static func beginRefresh() -> Refresh? {
        // A summon may queue one refresh behind a running one, so that a
        // summon right after a warm-up still gets an answer newer than
        // itself. Past that the app is evidently not answering, and queueing
        // more would only build a backlog for it to work through later.
        begin(maxOutstanding: 2)
    }

    /// Refresh the catalog with nobody waiting, so that the next summon finds
    /// it current. Called at launch and whenever the Space being shown
    /// changes. Main thread only; same grant requirement as `beginRefresh`.
    ///
    /// Launch matters for two reasons: the first `CGWindowList` call in a
    /// process costs ~35 ms against ~3 ms for later ones, and windows already
    /// on other Spaces need the remote-token scan. A Space change matters
    /// because the newly shown Space's windows can now be read from
    /// `kAXWindowsAttribute`, including any a scan could not find.
    static func warm() {
        // Purely opportunistic, so it yields to anything already under way.
        _ = begin(maxOutstanding: 1)
    }

    private static func begin(maxOutstanding: Int) -> Refresh? {
        let started = DispatchTime.now()
        guard let snapshot = snapshot() else { return nil }
        let live = Set(snapshot.apps.map(\.pid))

        var toRefresh: [(app: AppSnapshot, awaited: Bool)] = []
        lock.lock()
        // Forget apps that have no windows left and no refresh still running.
        facts = facts.filter { live.contains($0.key) || outstanding[$0.key] != nil }
        queues = queues.filter { live.contains($0.key) || outstanding[$0.key] != nil }
        for app in snapshot.apps where outstanding[app.pid, default: 0] < maxOutstanding {
            outstanding[app.pid, default: 0] += 1
            // An app that did not answer its last refresh gets another, but
            // nobody waits for it. A hung app's refresh ends at the AX
            // timeout, long before the next summon, so without this every
            // summon made while the app stayed hung would wait out the whole
            // deadline for it. The first refresh it answers puts it back
            // among the apps a summon waits for.
            toRefresh.append((app, !(facts[app.pid]?.silent ?? false)))
        }
        lock.unlock()

        let group = DispatchGroup()
        for (app, awaited) in toRefresh {
            let queue =
                queues[app.pid]
                ?? DispatchQueue(label: "dev.jplein.lofi.window-catalog.\(app.pid)", target: pool)
            queues[app.pid] = queue
            queue.async(group: awaited ? group : nil) { refresh(app) }
        }
        return Refresh(
            apps: Dictionary(uniqueKeysWithValues: snapshot.apps.map { ($0.pid, $0) }),
            ordered: snapshot.windows, group: group, started: started)
    }

    /// Bring `facts` for one app up to date. Runs on that app's queue.
    private static func refresh(_ app: AppSnapshot) {
        let ids = Set(app.windows.map(\.id))
        let offSpace = Set(app.windows.filter { !$0.onShownSpace }.map(\.id))
        lock.lock()
        let before = facts[app.pid] ?? AppFacts()
        lock.unlock()

        var after = AppFacts()
        after.woken = before.woken
        defer {
            lock.lock()
            facts[app.pid] = after
            let left = outstanding[app.pid, default: 1] - 1
            outstanding[app.pid] = left > 0 ? left : nil
            lock.unlock()
        }

        var listed = publicWindows(pid: app.pid)
        if let answer = listed, answer.isEmpty, app.showsAWindow, !before.woken {
            listed = wake(pid: app.pid)
            // A wake-up the app did not answer has not been tried; the next
            // refresh tries it again.
            after.woken = listed != nil
        }
        guard let listed else {
            // The app did not answer. Everything else here would be more
            // questions to the same app, each waiting out the same timeout,
            // so keep what is known and let a later refresh try again.
            after = before
            after.silent = true
            return
        }
        if !listed.isEmpty { after.woken = false }

        // A window on a Space that is not being shown keeps the element found
        // for it earlier, which is the only way to have one. On a Space that
        // is being shown the list the app just gave is the authority, and
        // nothing is carried over: an element that list leaves out belongs to
        // a window that has closed while its app kept the surface, or to a
        // tab that is no longer the selected one, and WindowServer goes on
        // listing both.
        after.elements = before.elements.filter { offSpace.contains($0.key) }
        for element in listed {
            // `ids` leaves out what the snapshot left out (a window floated
            // above the others, say), so nothing is kept, or has its title
            // read at every refresh, that could never get a row.
            guard let id = AXWindowFinder.cgWindowId(of: element), ids.contains(id)
            else { continue }
            // The subrole of a window already known is not asked for again.
            // It does not change, and an app that stops answering part-way
            // through a refresh would otherwise lose its rows to the timeout.
            if before.elements[id] != nil || isWindow(element) {
                after.elements[id] = element
            }
        }

        // Titles are read fresh every time, because terminals and browsers
        // retitle constantly. One that cannot be read just now keeps the
        // title it had.
        for (id, element) in after.elements {
            after.titles[id] = string(element, kAXTitleAttribute as String) ?? before.titles[id]
        }

        // The remote-token scan, for windows on other Spaces not yet known.
        after.scannedWithoutMatch = before.scannedWithoutMatch.intersection(ids)
        let wanted = offSpace.subtracting(after.elements.keys)
            .subtracting(after.scannedWithoutMatch)
        guard !wanted.isEmpty, SkyLight.hasRemoteElements else { return }

        // The scan is the slow part, and a summon may stop waiting during
        // it. Publish what the app has already said, so that such a summon
        // lists this app as of now and not as of the refresh before.
        lock.lock()
        facts[app.pid] = after
        lock.unlock()

        // Carry on where an unfinished scan stopped, provided it was looking
        // for at least these windows. A window that has turned up since has
        // to be looked for from the first id.
        var firstId: UInt64 = 0
        if let progress = before.scanProgress, wanted.isSubset(of: progress.wanted) {
            firstId = progress.nextId
        }
        let scan = remoteTokenScan(pid: app.pid, wanted: wanted, from: firstId)
        for (id, element) in scan.found {
            after.elements[id] = element
            after.titles[id] = string(element, kAXTitleAttribute as String)
        }
        if scan.completed {
            // Only a scan that has covered the whole id range proves a window
            // has no AX element; one cut short by the budget proves nothing.
            after.scannedWithoutMatch.formUnion(wanted.subtracting(scan.found.keys))
        } else {
            after.scanProgress = ScanProgress(wanted: wanted, nextId: scan.nextId)
        }
        let summary =
            "remote-token scan of pid \(app.pid): wanted \(wanted.count), found "
            + "\(scan.found.count), tried ids \(firstId)..<\(scan.nextId), "
            + "completed=\(scan.completed)"
        log.info("\(summary, privacy: .public)")
    }

    /// The AX element of a listed window, for `WindowActivation.focus`.
    static func element(windowId: CGWindowID, pid: pid_t) -> AXUIElement? {
        lock.lock()
        defer { lock.unlock() }
        return facts[pid]?.elements[windowId]
    }

    // MARK: - AX reads

    /// The app's AX windows, or nil when the app did not answer.
    ///
    /// Read without `AXWindowFinder.windowsForApp`'s `AXEnhancedUserInterface`
    /// write. That write is right for the one foreground app a command
    /// targets, but this runs against every running app, and switching all of
    /// them into enhanced-AX mode would make Chromium and Electron apps build
    /// full accessibility trees. `wake` does it for the apps that need it.
    private static func publicWindows(pid: pid_t) -> [AXUIElement]? {
        let app = AXUIElementCreateApplication(pid)
        _ = AXUIElementSetMessagingTimeout(app, WindowDiscovery.messagingTimeoutSeconds)
        var value: CFTypeRef?
        switch AXUIElementCopyAttributeValue(app, kAXWindowsAttribute as CFString, &value) {
        case .success:
            return (value as? [AXUIElement]) ?? []
        case .noValue, .attributeUnsupported:
            // An answer, and the answer is "no windows".
            return []
        default:
            return nil
        }
    }

    /// Wake an AX runtime that is asleep, and read the window list again.
    ///
    /// Firefox, and some Chromium derivatives, answer `kAXWindowsAttribute`
    /// with success and an empty list until `AXEnhancedUserInterface` is set
    /// (README gotcha 12). Left alone, every window of such an app would be
    /// missing from the list until the app happened to be frontmost at a
    /// summon, when the command-target lookup wakes it as a side effect.
    ///
    /// It is done only on evidence: the app reported no windows at all while
    /// WindowServer is drawing something of its that looks like one. Doing it
    /// to every app is what `publicWindows` avoids. And it is not repeated
    /// until the app has listed a window in between, so that an app which
    /// really has no AX windows behind a large surface is asked once, while
    /// one that goes back to sleep can be woken again.
    ///
    /// The wake-up itself is `AXWindowFinder.wakeAccessibility`, the one the
    /// command path uses, so there is one implementation of it. Enhanced mode
    /// is left on afterwards, as it is there; the geometry commands turn it
    /// off before they move a window (README gotcha 20).
    ///
    /// Nil when the app did not answer the read that follows. Building an
    /// accessibility tree is work, and an app can take longer over it than
    /// the messaging timeout allows.
    private static func wake(pid: pid_t) -> [AXUIElement]? {
        let app = AXUIElementCreateApplication(pid)
        _ = AXUIElementSetMessagingTimeout(app, WindowDiscovery.messagingTimeoutSeconds)
        AXWindowFinder.wakeAccessibility(app)
        let windows = publicWindows(pid: pid)
        let outcome = windows.map { "it lists \($0.count)" } ?? "it did not answer"
        let summary =
            "pid \(pid) listed no AX windows while showing one; after the "
            + "AXEnhancedUserInterface wake-up \(outcome)"
        log.notice("\(summary, privacy: .public)")
        return windows
    }

    private struct ScanResult {
        var found: [CGWindowID: AXUIElement] = [:]
        /// False when the time budget ended the scan before the id range did.
        var completed = true
        /// The first id not tried.
        var nextId: UInt64
    }

    /// Find the AX elements of `wanted` windows by trying element ids one at
    /// a time, from `firstId`, and keeping the ones that turn out to be those
    /// windows. Stops early once every wanted window is found.
    private static func remoteTokenScan(
        pid: pid_t, wanted: Set<CGWindowID>, from firstId: UInt64
    ) -> ScanResult {
        var result = ScanResult(nextId: firstId)
        let giveUpAt = DispatchTime.now() + scanBudget
        while result.nextId < remoteTokenIdLimit, result.found.count < wanted.count {
            if DispatchTime.now() > giveUpAt {
                result.completed = false
                break
            }
            let elementId = result.nextId
            result.nextId += 1
            guard let element = SkyLight.remoteElement(pid: pid, elementId: elementId)
            else { continue }
            _ = AXUIElementSetMessagingTimeout(element, WindowDiscovery.messagingTimeoutSeconds)
            // Subrole before id: `_AXUIElementGetWindow` answers for any
            // element *inside* a window too, so the id alone would match
            // buttons and text fields.
            guard isWindow(element), let id = AXWindowFinder.cgWindowId(of: element),
                wanted.contains(id)
            else { continue }
            result.found[id] = element
        }
        return result
    }

    private static func string(_ element: AXUIElement, _ attribute: String) -> String? {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, attribute as CFString, &value) == .success
        else { return nil }
        return value as? String
    }

    /// A real, user-facing window: AX subrole standard window or dialog.
    private static func isWindow(_ element: AXUIElement) -> Bool {
        guard let subrole = string(element, kAXSubroleAttribute as String) else { return false }
        return subrole == (kAXStandardWindowSubrole as String)
            || subrole == (kAXDialogSubrole as String)
    }
}
