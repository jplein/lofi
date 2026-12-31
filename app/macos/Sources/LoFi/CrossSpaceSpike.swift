// TEMPORARY SPIKE: list the windows on every Space and display, and focus any
// one of them, through private SkyLight / HIServices calls.
//
// Why this exists
// ---------------
// The window switcher was disabled on macOS (README gotchas 13-14) after two
// approaches failed: `SLSManagedDisplaySetCurrentSpace` cannot switch Spaces
// from a process that is not the Dock, and AX-only focusing (activate +
// `kAXRaiseAction` + `kAXMain` / `kAXFocused`) leaves the key window on
// another display. Neither is the route AltTab, yabai and Hammerspoon take.
// They never switch the Space themselves; they front the *window* and let
// WindowServer follow it:
//
//   1. `_SLPSSetFrontProcessWithOptions(psn, wid, userGenerated)`
//   2. two `SLPSPostEventRecordTo` records that make `wid` the key window
//   3. `kAXRaiseAction`
//
// A command-line probe on macOS 27.0.1 confirmed the listing half (every
// symbol below resolves; window ids, owners and Space ids enumerate with no
// TCC grant) but could not confirm the focusing half. Without the
// Accessibility grant, step 1 changes the front app without raising anything
// or switching Space, step 2 is rejected with error 1002, and step 3 is
// unavailable. LoFi holds that grant, so the sequence has to be tried from
// inside LoFi. Answering that one question is the whole purpose of this file;
// the README section "Spike: cross-Space window switcher" says how to run the
// test and read the result.
//
// Why it logs so much
// -------------------
// The test is "pick a row, see what happens", and what happens is easy to
// misread by eye (did the Space switch but focus stay put? did the right
// window come forward?). So `focus` records every return code and then reads
// the system state back at three delays, ending in one `RESULT` line. Logging
// is at `.notice` because that is the lowest level the unified log persists
// by default (README gotcha 25), and window titles are never logged.
//
// What is deliberately rough
// --------------------------
// Discovery runs synchronously on the main thread during a summon, which is
// at odds with LoFi's "instant" goal: the remote-token scan costs one AX
// round trip per candidate element id. It is bounded by a time budget and its
// results are cached for the life of the process, which is enough to judge
// the technique but is not the design a shipped feature should have (that
// would keep the cache warm off the summon path). The total is logged on
// every summon so the cost is measured rather than guessed.

import AppKit
import ApplicationServices
import os

private let log = Logger(subsystem: "dev.jplein.lofi", category: "cross-space-spike")

/// The private symbols this spike depends on. Each is resolved with `dlsym`
/// rather than `@_silgen_name` so that a symbol missing from a future macOS
/// degrades to `nil` (no window rows, or the AX-only raise) instead of failing
/// the launch with an unresolved-symbol error. Same policy, and same reasoning,
/// as `_AXUIElementGetWindow` in `WindowControl.swift`.
private enum SPI {
    typealias MainConnectionID = @convention(c) () -> Int32
    typealias CopyManagedDisplaySpaces = @convention(c) (Int32) -> Unmanaged<CFArray>?
    typealias CopyWindowsWithOptionsAndTags =
        @convention(c) (
            Int32, UInt32, CFArray, UInt32, UnsafeMutablePointer<UInt64>,
            UnsafeMutablePointer<UInt64>
        ) -> Unmanaged<CFArray>?
    typealias GetActiveSpace = @convention(c) (Int32) -> UInt64
    typealias EventRecordLength = @convention(c) () -> UInt32
    typealias SetFrontProcess =
        @convention(c) (UnsafeMutablePointer<ProcessSerialNumber>, UInt32, UInt32) -> Int32
    typealias PostEventRecord =
        @convention(c) (
            UnsafeMutablePointer<ProcessSerialNumber>, UnsafeMutablePointer<UInt8>
        ) -> Int32
    typealias GetProcessForPID =
        @convention(c) (pid_t, UnsafeMutablePointer<ProcessSerialNumber>) -> OSStatus
    typealias CreateWithRemoteToken = @convention(c) (CFData) -> Unmanaged<AXUIElement>?

    static let mainConnectionID: MainConnectionID? = resolve("SLSMainConnectionID")
    static let copyManagedDisplaySpaces: CopyManagedDisplaySpaces? =
        resolve("SLSCopyManagedDisplaySpaces")
    static let copyWindowsWithOptionsAndTags: CopyWindowsWithOptionsAndTags? =
        resolve("SLSCopyWindowsWithOptionsAndTags")
    static let getActiveSpace: GetActiveSpace? = resolve("SLSGetActiveSpace")
    static let eventRecordLength: EventRecordLength? = resolve("SLSEventRecordLength")
    static let setFrontProcess: SetFrontProcess? = resolve("_SLPSSetFrontProcessWithOptions")
    static let postEventRecord: PostEventRecord? = resolve("SLPSPostEventRecordTo")
    static let getProcessForPID: GetProcessForPID? = resolve("GetProcessForPID")
    static let createWithRemoteToken: CreateWithRemoteToken? =
        resolve("_AXUIElementCreateWithRemoteToken")

    private static func resolve<T>(_ name: String) -> T? {
        // RTLD_DEFAULT (-2) searches every loaded image; SkyLight and
        // HIServices are both loaded transitively by AppKit.
        let rtldDefault = UnsafeMutableRawPointer(bitPattern: -2)
        guard let symbol = dlsym(rtldDefault, name) else { return nil }
        return unsafeBitCast(symbol, to: T.self)
    }
}

/// One window found by the spike, on any Space or display.
struct SpikeWindow {
    let id: CGWindowID
    let pid: pid_t
    /// The AX title, or a placeholder naming the app when the window has no
    /// title or no AX element was found for it.
    let title: String
    let appName: String
    let bundleId: String?
    let bundlePath: String?
    /// `"Desktop 2"` / `"Full screen"` for a window that is not on a Space
    /// currently shown on some display; `nil` for one that is. Shown in the
    /// row label so the tester can tell which rows exercise a Space switch.
    let spaceLabel: String?
}

enum CrossSpaceSpike {
    /// AX elements by window id, kept for the life of the process. Windows on
    /// other Spaces are missing from `kAXWindowsAttribute`, so finding their
    /// element means the remote-token scan below; caching makes that a
    /// one-time cost per window instead of a per-summon one.
    private static var elements: [CGWindowID: AXUIElement] = [:]
    /// Window ids a *completed* remote-token scan failed to find. Plenty of
    /// layer-0 windows are not AX windows at all (helper and offscreen
    /// surfaces), and without this every summon would rescan for them.
    private static var scannedWithoutMatch: Set<CGWindowID> = []
    /// Space of each window as of the last `discover`, for `focus` to log.
    private static var spaceOfWindow: [CGWindowID: UInt64] = [:]
    /// Windows `focus` could not raise because it had no AX element yet. The
    /// verification ticks retry once the Space switch has made the window
    /// visible to `kAXWindowsAttribute`.
    private static var awaitingRaise: Set<CGWindowID> = []
    /// Space labels as of the last `discover`, for `focus` to log.
    private static var spaceLabels: [UInt64: String] = [:]
    /// Bumped by every `discover`, which is to say by every summon. `verify`
    /// compares it with the value at `focus` time to notice that LoFi was
    /// summoned again before a read-back. A summon makes LoFi itself the
    /// frontmost app, so such a read-back says nothing about whether the
    /// activation worked, and the first test run scored three good
    /// activations as failures because of it.
    private static var summonCount = 0
    /// Numbers each `focus`, keying `lastCleanReadBack`.
    private static var activationCount = 0
    /// The latest read-back of each in-flight activation that was not
    /// overtaken by a new summon. The `RESULT` line is judged on this.
    private static var lastCleanReadBack: [Int: ReadBack] = [:]
    /// Activations for which `verify` had to run `publicActivation`, so the
    /// `RESULT` line can say the private sequence did not do it alone.
    private static var fellBack: Set<Int> = []

    private struct ReadBack {
        let delayMs: Int
        let spaceIsCurrent: Bool
        let appFrontmost: Bool
        let windowFocused: Bool

        var passed: Bool { spaceIsCurrent && appFrontmost && windowFocused }
    }

    /// `kCPSUserGenerated`: front the process as if the user had asked for
    /// this window, which is what makes WindowServer honor the window id.
    private static let userGenerated: UInt32 = 0x200
    /// The length `postKeyWindowEvents` declares in its hand-built record.
    /// AltTab and yabai hard-code this same value on every macOS version;
    /// macOS 27.0.1 also reports it from `SLSEventRecordLength`.
    private static let recordLength: UInt32 = 0xf8
    /// Bytes allocated for that record, all zero past the declared length.
    /// WindowServer can read beyond the length it is told (AltTab pads to
    /// 0x100 for that reason, citing macOS 14.7.4 and later), and a Swift
    /// array of exactly 0xf8 bytes would hand it whatever follows on the
    /// heap. The margin is generous because a later macOS may use a longer
    /// record than the one declared.
    private static let recordCapacity = 0x400
    /// Where the synthetic click in `postKeyWindowEvents` lands, in both
    /// global and window-local coordinates: far outside any window's content,
    /// so that it makes the window key without pressing anything in it. The
    /// value is AltTab's.
    private static let offContentPoint = CGPoint(x: 300_000, y: 300_000)
    /// AX element ids to try per app. AltTab's figure: high enough to reach
    /// the windows of long-lived processes, low enough to stay affordable.
    private static let remoteTokenIdLimit: UInt64 = 1000
    private static let perAppScanBudget: TimeInterval = 0.2
    private static let perSummonScanBudget: TimeInterval = 0.5
    /// Delays at which `focus` reads the outcome back. The last one is past
    /// the Space-switch animation and produces the `RESULT` line.
    private static let verificationDelays: [TimeInterval] = [0.15, 0.4, 1.0]
    /// The read-back (an index into `verificationDelays`) at which a window
    /// that is still not active gets `publicActivation`. Not the first one:
    /// on macOS 27.0.1 a cross-Space activation had not landed at +150 ms but
    /// always had at +400 ms, so falling back any sooner would take the credit
    /// for activations the private sequence was about to complete.
    private static let fallbackStep = 1

    // MARK: - Discovery

    /// Every window of every regular app, on every Space and display.
    ///
    /// Which windows exist, who owns them and which Space each is on comes
    /// from SkyLight plus the public `CGWindowList`, none of which needs a TCC
    /// grant. Titles come from AX, because the window-server routes to a title
    /// (`kCGWindowName`, `kCGSWindowTitle`) need Screen Recording, a grant
    /// LoFi deliberately does not ask for.
    ///
    /// A window with no AX element still gets a placeholder row when it is on
    /// another Space, so the focus test stays runnable even if the
    /// remote-token scan turns out not to work on this OS.
    static func discover() -> [SpikeWindow] {
        let started = CFAbsoluteTimeGetCurrent()
        summonCount += 1
        guard let cid = SPI.mainConnectionID?(), let tree = spaceTree(cid) else {
            log.error("discover: SkyLight symbols unavailable; no window rows")
            return []
        }
        spaceLabels = tree.labels
        let layerZero = layerZeroWindows()

        // Window id -> Space. A window can sit on several Spaces ("assign to
        // all desktops"); prefer a current one so it counts as reachable
        // without a switch.
        var spaceOf: [CGWindowID: UInt64] = [:]
        for space in tree.order {
            for id in windowIds(cid, space: space) where layerZero[id] != nil {
                if spaceOf[id] == nil || tree.current.contains(space) { spaceOf[id] = space }
            }
        }
        spaceOfWindow = spaceOf
        elements = elements.filter { spaceOf[$0.key] != nil }
        scannedWithoutMatch = scannedWithoutMatch.filter { spaceOf[$0] != nil }

        var idsByPid: [pid_t: [CGWindowID]] = [:]
        for id in spaceOf.keys {
            guard let pid = layerZero[id]?.pid, pid != getpid() else { continue }
            idsByPid[pid, default: []].append(id)
        }

        var windows: [SpikeWindow] = []
        var scanBudgetLeft = perSummonScanBudget
        var scanSeconds = 0.0
        var scannedApps = 0
        var scanTotals = ScanResult()
        var wantedByScan = 0
        var placeholders = 0
        for (pid, ids) in idsByPid.sorted(by: { $0.key < $1.key }) {
            // Regular apps only: agents and system UI own layer-0 windows too.
            guard let app = NSRunningApplication(processIdentifier: pid),
                app.activationPolicy == .regular
            else { continue }

            // The public list: authoritative for the Spaces currently shown.
            var publicIds: Set<CGWindowID> = []
            for element in publicWindows(pid: pid) where isWindow(element) {
                guard let id = AXWindowFinder.cgWindowId(of: element) else { continue }
                elements[id] = element
                publicIds.insert(id)
            }

            // The remote-token scan, for off-Space windows not yet known.
            let unknown = Set(
                ids.filter { id in
                    guard let space = spaceOf[id] else { return false }
                    return !tree.current.contains(space) && elements[id] == nil
                        && !scannedWithoutMatch.contains(id)
                })
            if !unknown.isEmpty && scanBudgetLeft > 0 {
                let scanStarted = CFAbsoluteTimeGetCurrent()
                let scan = remoteTokenScan(
                    pid: pid, wanted: unknown, budget: min(perAppScanBudget, scanBudgetLeft))
                let spent = CFAbsoluteTimeGetCurrent() - scanStarted
                scanBudgetLeft -= spent
                scanSeconds += spent
                scannedApps += 1
                wantedByScan += unknown.count
                scanTotals.tried += scan.tried
                scanTotals.live += scan.live
                scanTotals.windows += scan.windows
                for (id, element) in scan.found {
                    elements[id] = element
                    scanTotals.found[id] = element
                }
                // Only a scan that ran the whole id range proves a window has
                // no AX element; one cut short by the budget proves nothing.
                if scan.completed {
                    scannedWithoutMatch.formUnion(unknown.subtracting(scan.found.keys))
                }
            }

            let appName = app.localizedName ?? ""
            for id in ids.sorted() {
                guard let space = spaceOf[id], let info = layerZero[id] else { continue }
                let onCurrentSpace = tree.current.contains(space)
                let title: String
                if let element = elements[id] {
                    let axTitle = string(element, kAXTitleAttribute as String) ?? ""
                    title = axTitle.isEmpty ? appName : axTitle
                } else if (!onCurrentSpace || publicIds.isEmpty) && info.looksLikeAWindow {
                    // Off-Space with no element (scan failed or was cut
                    // short), or an app whose AX runtime reports no windows.
                    title = "\(appName) window \(id) (no AX element)"
                    placeholders += 1
                } else {
                    // On a shown Space but absent from a non-empty public AX
                    // list: a helper surface, not a window the user can see.
                    continue
                }
                windows.append(
                    SpikeWindow(
                        id: id,
                        pid: pid,
                        title: title,
                        appName: appName,
                        bundleId: app.bundleIdentifier,
                        bundlePath: app.bundleURL?.path,
                        spaceLabel: onCurrentSpace ? nil : tree.labels[space]
                    ))
            }
        }

        let offSpace = windows.filter { $0.spaceLabel != nil }.count
        let totalMs = Int((CFAbsoluteTimeGetCurrent() - started) * 1000)
        // The scan figures are spelled out so that "found nothing" can be
        // read: `live` is how many of the ids tried named a real AX element.
        // Zero there means remote tokens resolve to nothing on this OS, which
        // is a different finding from "there was no such window to find".
        let summary =
            "discover: \(windows.count) windows (\(offSpace) on other Spaces, "
            + "\(placeholders) without an AX element) across \(tree.order.count) Spaces on "
            + "\(tree.displayCount) displays; remote-token scan: \(scannedApps) apps wanting "
            + "\(wantedByScan) windows, \(scanTotals.tried) ids tried, \(scanTotals.live) live, "
            + "\(scanTotals.windows) windows, \(scanTotals.found.count) found, "
            + "\(Int(scanSeconds * 1000)) ms; total \(totalMs) ms"
        log.notice("\(summary, privacy: .public)")
        return windows
    }

    // MARK: - Focus

    /// Front `windowId` with the three-call sequence, letting WindowServer
    /// switch Space if the window is elsewhere, then schedule the read-backs
    /// that report whether it worked.
    ///
    /// Returns `nil` when the private symbols are unavailable, so the caller
    /// can fall back to the AX-only `WindowActivation.raise`. Otherwise
    /// returns whether WindowServer accepted the front-process request.
    static func focus(windowId: CGWindowID, pid: pid_t) -> Bool? {
        guard let cid = SPI.mainConnectionID?(), let setFront = SPI.setFrontProcess,
            let getPSN = SPI.getProcessForPID
        else {
            log.error("focus: private symbols unavailable; caller falls back to the AX raise")
            return nil
        }
        var psn = ProcessSerialNumber()
        let psnStatus = getPSN(pid, &psn)
        guard psnStatus == noErr else {
            log.error("focus: GetProcessForPID failed: \(psnStatus, privacy: .public)")
            return nil
        }

        let targetSpace = spaceOfWindow[windowId]
        let currentBefore = spaceTree(cid)?.current ?? []
        let wasOnCurrentSpace = targetSpace.map { currentBefore.contains($0) } ?? true
        let activeBefore = SPI.getActiveSpace?(cid) ?? 0
        // Which of the app's windows had focus going in. For the gotcha 14
        // case this is the sibling on the other display, and the read-backs
        // show whether focus actually left it.
        let focusedBefore = appWindowId(pid: pid, kAXFocusedWindowAttribute)
        activationCount += 1
        let activation = activationCount
        let summon = summonCount

        let element = elements[windowId]
        if let element, isMinimized(element) {
            // Fronting a minimized window leaves it in the Dock.
            _ = AXUIElementSetAttributeValue(
                element, kAXMinimizedAttribute as CFString, false as CFTypeRef)
        }

        // The order yabai and AltTab use: front the process through the
        // window, retarget the key window, then raise.
        let frontStatus = setFront(&psn, windowId, userGenerated)
        let keyEvents = postKeyWindowEvents(&psn, windowId)
        let raise: String
        if let element {
            let status = AXUIElementPerformAction(element, kAXRaiseAction as CFString)
            raise = String(status.rawValue)
        } else {
            awaitingRaise.insert(windowId)
            raise = "deferred (no AX element yet)"
        }
        let report =
            "focus: wid=\(windowId) pid=\(pid) targetSpace=\(describe(targetSpace)) "
            + "onCurrentSpace=\(wasOnCurrentSpace) activeSpaceBefore=\(activeBefore) "
            + "appFocusedBefore=\(describe(window: focusedBefore)) | "
            + "setFront=\(frontStatus) keyEvents=\(keyEvents) raise=\(raise)"
        log.notice("\(report, privacy: .public)")

        for (step, delay) in verificationDelays.enumerated() {
            DispatchQueue.main.asyncAfter(deadline: .now() + delay) {
                verify(
                    windowId: windowId, pid: pid, targetSpace: targetSpace,
                    wasOnCurrentSpace: wasOnCurrentSpace, activation: activation,
                    summon: summon, step: step)
            }
        }
        return frontStatus == 0
    }

    /// Read the system state back after a `focus`, finishing a raise that had
    /// to wait for an AX element. The last tick logs the `RESULT` line.
    ///
    /// The verdict is judged on the latest read-back that no new summon had
    /// overtaken (`summon` is `summonCount` as of the `focus`). Without that,
    /// summoning LoFi again inside the verification window reads as "the
    /// target app is not frontmost" and fails an activation that worked. A
    /// read-back cut short that way can still confirm success, but it cannot
    /// prove failure — the Space-switch animation may simply not have
    /// finished — so anything short of a pass is reported as `INCONCLUSIVE`.
    ///
    /// At `fallbackStep` a window that is on a shown Space but is still not
    /// the focused window of the frontmost app gets `publicActivation`, and a
    /// pass after that is reported as `PASS-BY-FALLBACK`. See that function
    /// for why a spike of the private route carries a public fallback.
    private static func verify(
        windowId: CGWindowID, pid: pid_t, targetSpace: UInt64?, wasOnCurrentSpace: Bool,
        activation: Int, summon: Int, step: Int
    ) {
        guard let cid = SPI.mainConnectionID?() else { return }
        let delay = verificationDelays[step]
        let isLast = step == verificationDelays.count - 1

        var lateRaise = ""
        if awaitingRaise.contains(windowId) {
            // Once the Space has switched, the window shows up in the public
            // list and can be raised like any other.
            let match = publicWindows(pid: pid).first {
                AXWindowFinder.cgWindowId(of: $0) == windowId
            }
            if let match {
                let status = AXUIElementPerformAction(match, kAXRaiseAction as CFString)
                elements[windowId] = match
                awaitingRaise.remove(windowId)
                lateRaise = " lateRaise=\(status.rawValue)"
            } else if isLast {
                awaitingRaise.remove(windowId)
                lateRaise = " lateRaise=never (window never appeared in the AX list)"
            }
        }

        let current = spaceTree(cid)?.current ?? []
        let spaceIsCurrent = targetSpace.map { current.contains($0) } ?? true
        let frontPid = NSWorkspace.shared.frontmostApplication?.processIdentifier ?? -1
        let focused = appWindowId(pid: pid, kAXFocusedWindowAttribute)
        let delayMs = Int(delay * 1000)
        let resummoned = summonCount != summon
        let readBack = ReadBack(
            delayMs: delayMs, spaceIsCurrent: spaceIsCurrent, appFrontmost: frontPid == pid,
            windowFocused: focused == windowId)
        if !resummoned { lastCleanReadBack[activation] = readBack }
        // `lofiActive`, `topWid` and `appMainWid` are here to take apart the
        // failure reported on macOS 27.3.1, "the window comes to the front but
        // is not made active". That sentence fits three different states: the
        // target app never became the active app (LoFi or the previous app
        // still is), the app is active but another of its windows is key, or
        // the window is main but not key. Each needs a different fix, and
        // these fields tell them apart.
        let state =
            "verify +\(delayMs)ms: wid=\(windowId) targetSpaceIsCurrent=\(spaceIsCurrent) "
            + "activeSpace=\(SPI.getActiveSpace?(cid) ?? 0) frontmostPid=\(frontPid) "
            + "lofiActive=\(NSApp.isActive) topWid=\(describe(id: topWindowId())) "
            + "appMainWid=\(describe(id: appWindowId(pid: pid, kAXMainWindowAttribute))) "
            + "appFocusedWid=\(describe(id: focused))\(lateRaise)"
            + (resummoned ? " [LoFi summoned again; not counted]" : "")
        log.notice("\(state, privacy: .public)")

        if step == fallbackStep && !resummoned && spaceIsCurrent && !readBack.passed {
            fellBack.insert(activation)
            let fallback =
                "fallback: wid=\(windowId) is on a shown Space but not active at +\(delayMs)ms; "
                + "public activation: \(publicActivation(windowId: windowId, pid: pid))"
            log.notice("\(fallback, privacy: .public)")
        }

        guard isLast else { return }
        let judged = lastCleanReadBack.removeValue(forKey: activation)
        let usedFallback = fellBack.remove(activation) != nil
        let verdict: String
        if judged?.passed == true {
            verdict = usedFallback ? "PASS-BY-FALLBACK" : "PASS"
        } else if judged != nil && !resummoned {
            verdict = "FAIL"
        } else {
            verdict = "INCONCLUSIVE"
        }
        let basis =
            (judged.map { "judged at +\($0.delayMs)ms" } ?? "no clean read-back")
            + (usedFallback ? "; the private sequence alone had not made it active" : "")
            + (resummoned ? "; LoFi was summoned again before the final one" : "")
        let spaceVerdict =
            wasOnCurrentSpace
            ? "n/a (window was already on a shown Space)"
            : (judged.map { String($0.spaceIsCurrent) } ?? "unknown")
        let result =
            "RESULT wid=\(windowId): \(verdict) (\(basis)) spaceSwitched=\(spaceVerdict) "
            + "appFrontmost=\(judged.map { String($0.appFrontmost) } ?? "unknown") "
            + "windowFocused=\(judged.map { String($0.windowFocused) } ?? "unknown")"
        log.notice("\(result, privacy: .public)")
    }

    /// The public-API activation: `NSRunningApplication.activate`, then AX
    /// raise, main and focused on the window. `verify` runs it once, when the
    /// private sequence has left the window on a shown Space without making
    /// it the focused window of the frontmost app.
    ///
    /// A spike of the private route carries this because of how it has to be
    /// tested. The private sequence made every window active on macOS 27.0.1
    /// and none on a second machine running 27.3.1, a machine whose log is
    /// not readable from where the code is written, and where every rebuild
    /// costs a fresh Accessibility grant. So one build has to both report why
    /// the private sequence fell short (the `verify` line before this runs)
    /// and show whether the public calls can finish the job from that state
    /// (the `verify` line after), instead of spending a rebuild on each
    /// question. Returns the calls' results for the log.
    ///
    /// Unlike `WindowActivation.raise` this uses the cached element, which
    /// exists for windows `kAXWindowsAttribute` does not list.
    private static func publicActivation(windowId: CGWindowID, pid: pid_t) -> String {
        let activated = NSRunningApplication(processIdentifier: pid)?.activate() ?? false
        let element =
            elements[windowId]
            ?? publicWindows(pid: pid).first { AXWindowFinder.cgWindowId(of: $0) == windowId }
        guard let element else { return "activate=\(activated), no AX element for the window" }
        let raise = AXUIElementPerformAction(element, kAXRaiseAction as CFString)
        let main = AXUIElementSetAttributeValue(
            element, kAXMainAttribute as CFString, true as CFTypeRef)
        let focused = AXUIElementSetAttributeValue(
            element, kAXFocusedAttribute as CFString, true as CFTypeRef)
        return "activate=\(activated) raise=\(raise.rawValue) main=\(main.rawValue) "
            + "focused=\(focused.rawValue)"
    }

    /// Post the synthetic click (mouse down, then up) that makes `windowId`
    /// its app's key window. This is the step the earlier AX-only attempt
    /// lacked: it is what moves keyboard focus when the app's previous key
    /// window is on a different display (README gotcha 14).
    ///
    /// The record is hand-built to the layout AltTab ships today
    /// (`WindowFocusEvent.swift` in lwouis/alt-tab-macos): length at 0x04,
    /// event type at 0x08 (1 then 2), the click's global location at 0x10 and
    /// its window-local location at 0x20, 0x10 at 0x3a, the window id at 0x3c.
    ///
    /// The first version of this spike differed from that in three ways, and
    /// each is a candidate for why it raised windows on macOS 27.3.1 without
    /// making them active:
    ///
    /// - It filled 0x20..<0x30 with 0xff, the older layout AltTab and yabai
    ///   once shared. The receiving app reads that as a click at (NaN, NaN).
    ///   Both projects have since moved to finite coordinates outside the
    ///   window, because apps act on the garbage: Chrome "app" windows closed
    ///   when focused this way (yabai issue 2816), and Telegram was reported
    ///   to crash on macOS 27.2. Finite coordinates are right whether or not
    ///   they explain 27.3.1.
    /// - It posted nothing unless `SLSEventRecordLength` reported 0xf8. That
    ///   was this spike's own caution; neither project checks. They declare
    ///   0xf8 on every macOS version, AltTab is in use on 27.3, and skipping
    ///   the post produces exactly the reported symptom. So the record is now
    ///   always posted, and a differing reported length is only logged.
    /// - Its buffer was exactly 0xf8 bytes. See `recordCapacity`.
    ///
    /// Returns the two status codes for the log.
    private static func postKeyWindowEvents(
        _ psn: inout ProcessSerialNumber, _ windowId: CGWindowID
    ) -> String {
        guard let post = SPI.postEventRecord else { return "unavailable" }
        var record = keyWindowRecord(for: windowId)
        var lengthNote = ""
        if let reported = SPI.eventRecordLength?(), reported != recordLength {
            lengthNote = " (this OS reports a \(reported)-byte record)"
            // Logged before the post, not only in the `focus:` line after it,
            // so that the mismatch is on record even if the post never
            // returns: one third-party project says SkyLight aborts a caller
            // that passes a record of the wrong length.
            let warning =
                "focus: posting a \(recordLength)-byte key-window record on an OS that reports "
                + "\(reported) bytes"
            log.notice("\(warning, privacy: .public)")
        }
        record[0x08] = 0x01
        let down = post(&psn, &record)
        record[0x08] = 0x02
        let up = post(&psn, &record)
        return "\(down),\(up)\(lengthNote)"
    }

    /// The record `postKeyWindowEvents` sends, with the event type at 0x08
    /// left for the caller to set. Separate from the posting so the bytes can
    /// be checked without sending anything to another app.
    private static func keyWindowRecord(for windowId: CGWindowID) -> [UInt8] {
        var record = [UInt8](repeating: 0, count: recordCapacity)
        record.withUnsafeMutableBytes { bytes in
            bytes.storeBytes(of: recordLength, toByteOffset: 0x04, as: UInt32.self)
            bytes.storeBytes(of: offContentPoint, toByteOffset: 0x10, as: CGPoint.self)
            bytes.storeBytes(of: offContentPoint, toByteOffset: 0x20, as: CGPoint.self)
            bytes.storeBytes(of: windowId, toByteOffset: 0x3c, as: CGWindowID.self)
        }
        record[0x3a] = 0x10
        return record
    }

    // MARK: - SkyLight helpers

    private struct SpaceTree {
        /// Space ids in Mission Control order, display by display.
        var order: [UInt64] = []
        /// The Space each display is currently showing.
        var current: Set<UInt64> = []
        var labels: [UInt64: String] = [:]
        var displayCount = 0
    }

    private static func spaceTree(_ cid: Int32) -> SpaceTree? {
        guard
            let displays = SPI.copyManagedDisplaySpaces?(cid)?.takeRetainedValue()
                as? [[String: Any]]
        else { return nil }
        var tree = SpaceTree()
        tree.displayCount = displays.count
        var desktop = 0
        for (index, display) in displays.enumerated() {
            if let id = (display["Current Space"] as? [String: Any])?["id64"] as? UInt64 {
                tree.current.insert(id)
            }
            for space in (display["Spaces"] as? [[String: Any]]) ?? [] {
                guard let id = space["id64"] as? UInt64 else { continue }
                // Type 0 is a user desktop; anything else is a fullscreen or
                // tiled-fullscreen Space, which Mission Control does not number.
                let isDesktop = (space["type"] as? Int) == 0
                if isDesktop { desktop += 1 }
                var label = isDesktop ? "Desktop \(desktop)" : "Full screen"
                if displays.count > 1 { label += ", display \(index + 1)" }
                tree.order.append(id)
                tree.labels[id] = label
            }
        }
        return tree
    }

    private static func windowIds(_ cid: Int32, space: UInt64) -> [CGWindowID] {
        guard let copy = SPI.copyWindowsWithOptionsAndTags else { return [] }
        var setTags: UInt64 = 0
        var clearTags: UInt64 = 0
        let spaces = [NSNumber(value: space)] as CFArray
        // Options 0x7 include minimized windows; 0x2 alone lists only the
        // ones currently drawn.
        let ids = copy(cid, 0, spaces, 0x7, &setTags, &clearTags)?.takeRetainedValue()
        return (ids as? [CGWindowID]) ?? []
    }

    private struct WindowInfo {
        let pid: pid_t
        let size: CGSize
        let alpha: Double

        /// Rough filter for the placeholder rows, which have no AX subrole to
        /// go by: big enough and opaque enough to be something a user sees.
        var looksLikeAWindow: Bool { size.width >= 200 && size.height >= 100 && alpha > 0 }
    }

    /// Layer-0 windows of every process, from the public `CGWindowList`. No
    /// TCC grant is needed for ids, owners and bounds; only the titles (which
    /// this never reads) sit behind Screen Recording.
    private static func layerZeroWindows() -> [CGWindowID: WindowInfo] {
        let list =
            (CGWindowListCopyWindowInfo([.optionAll], kCGNullWindowID) as? [[String: Any]]) ?? []
        var out: [CGWindowID: WindowInfo] = [:]
        for entry in list {
            guard (entry[kCGWindowLayer as String] as? Int) == 0,
                let id = entry[kCGWindowNumber as String] as? CGWindowID,
                let pid = entry[kCGWindowOwnerPID as String] as? pid_t
            else { continue }
            let bounds = (entry[kCGWindowBounds as String] as? [String: CGFloat]) ?? [:]
            out[id] = WindowInfo(
                pid: pid,
                size: CGSize(width: bounds["Width"] ?? 0, height: bounds["Height"] ?? 0),
                alpha: (entry[kCGWindowAlpha as String] as? Double) ?? 0
            )
        }
        return out
    }

    // MARK: - AX helpers

    /// The app's AX windows, read without `AXWindowFinder.windowsForApp`'s
    /// `AXEnhancedUserInterface` kick. That kick is right for the one
    /// foreground app a command targets, but this runs against every running
    /// app on every summon, and switching all of them into enhanced-AX mode
    /// would make Chromium and Electron apps build full accessibility trees.
    private static func publicWindows(pid: pid_t) -> [AXUIElement] {
        let app = AXUIElementCreateApplication(pid)
        _ = AXUIElementSetMessagingTimeout(app, WindowDiscovery.messagingTimeoutSeconds)
        var value: CFTypeRef?
        guard
            AXUIElementCopyAttributeValue(app, kAXWindowsAttribute as CFString, &value)
                == .success
        else { return [] }
        return (value as? [AXUIElement]) ?? []
    }

    /// Find AX elements for windows `kAXWindowsAttribute` will not list
    /// (those on other Spaces) by constructing elements directly from a
    /// "remote token" of pid + element id and keeping the ones that turn out
    /// to be wanted windows. The 20-byte token layout (pid, 0, 'coco', id) is
    /// AltTab's.
    ///
    /// Stops early once every wanted window is found.
    private static func remoteTokenScan(
        pid: pid_t, wanted: Set<CGWindowID>, budget: TimeInterval
    ) -> ScanResult {
        var result = ScanResult()
        guard let create = SPI.createWithRemoteToken else {
            result.completed = false
            return result
        }
        var token = Data(count: 20)
        token.replaceSubrange(0..<4, with: withUnsafeBytes(of: pid) { Data($0) })
        token.replaceSubrange(4..<8, with: withUnsafeBytes(of: Int32(0)) { Data($0) })
        token.replaceSubrange(8..<12, with: withUnsafeBytes(of: Int32(0x636f_636f)) { Data($0) })
        let started = CFAbsoluteTimeGetCurrent()
        for elementId in 0..<remoteTokenIdLimit {
            if result.found.count == wanted.count { break }
            if CFAbsoluteTimeGetCurrent() - started > budget {
                result.completed = false
                break
            }
            result.tried += 1
            token.replaceSubrange(12..<20, with: withUnsafeBytes(of: elementId) { Data($0) })
            guard let element = create(token as CFData)?.takeRetainedValue() else { continue }
            _ = AXUIElementSetMessagingTimeout(element, WindowDiscovery.messagingTimeoutSeconds)
            var value: CFTypeRef?
            let status = AXUIElementCopyAttributeValue(
                element, kAXSubroleAttribute as CFString, &value)
            // An element that exists answers even when it has no subrole; one
            // that does not exist fails with `.invalidUIElement`.
            guard status == .success || status == .noValue || status == .attributeUnsupported
            else { continue }
            result.live += 1
            // Subrole before id: `_AXUIElementGetWindow` answers for any
            // element *inside* a window too, so the id alone would match
            // buttons and text fields.
            guard let subrole = value as? String, isWindowSubrole(subrole) else { continue }
            result.windows += 1
            guard let id = AXWindowFinder.cgWindowId(of: element), wanted.contains(id)
            else { continue }
            result.found[id] = element
        }
        return result
    }

    private struct ScanResult {
        var found: [CGWindowID: AXUIElement] = [:]
        /// False when the time budget ended the scan before the id range did.
        var completed = true
        /// Element ids tried, how many of those named a live AX element of any
        /// kind, and how many of those were windows. Kept because the first
        /// test run's scans found nothing and the log could not say why: with
        /// these, `live == 0` means remote tokens resolve to nothing at all,
        /// while `live > 0` with nothing found means the wanted windows simply
        /// are not AX windows.
        var tried = 0
        var live = 0
        var windows = 0
    }

    private static func string(_ element: AXUIElement, _ attribute: String) -> String? {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, attribute as CFString, &value) == .success
        else { return nil }
        return value as? String
    }

    /// A real, user-facing window: AX subrole standard window or dialog.
    private static func isWindowSubrole(_ subrole: String) -> Bool {
        subrole == (kAXStandardWindowSubrole as String) || subrole == (kAXDialogSubrole as String)
    }

    private static func isWindow(_ element: AXUIElement) -> Bool {
        string(element, kAXSubroleAttribute as String).map(isWindowSubrole) ?? false
    }

    private static func isMinimized(_ element: AXUIElement) -> Bool {
        var value: CFTypeRef?
        guard
            AXUIElementCopyAttributeValue(element, kAXMinimizedAttribute as CFString, &value)
                == .success
        else { return false }
        return (value as? Bool) ?? false
    }

    /// The id of the window the app at `pid` reports under `attribute`
    /// (`kAXFocusedWindowAttribute` or `kAXMainWindowAttribute`), or nil.
    private static func appWindowId(pid: pid_t, _ attribute: String) -> CGWindowID? {
        let app = AXUIElementCreateApplication(pid)
        _ = AXUIElementSetMessagingTimeout(app, WindowDiscovery.messagingTimeoutSeconds)
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(app, attribute as CFString, &value) == .success,
            let value
        else { return nil }
        // CFTypeRef -> AXUIElement is an unchecked CoreFoundation downcast;
        // same pattern as `WindowDiscovery.attemptFrontmostNonLoFi`.
        return AXWindowFinder.cgWindowId(of: value as! AXUIElement)
    }

    /// A Space as `501 (Full screen)`. The label carries the display when
    /// there is more than one, which is what makes a cross-display activation
    /// recognizable in the log.
    private static func describe(_ space: UInt64?) -> String {
        guard let space else { return "unknown" }
        return "\(space) (\(spaceLabels[space] ?? "unlabelled"))"
    }

    private static func describe(window id: CGWindowID?) -> String {
        guard let id else { return "none" }
        return "\(id) on \(describe(spaceOfWindow[id]))"
    }

    private static func describe(id: CGWindowID?) -> String {
        id.map(String.init) ?? "none"
    }

    /// The frontmost ordinary window on screen, by the window server's own
    /// front-to-back order. This is "did it come to the front" measured
    /// rather than observed, and it needs no grant.
    private static func topWindowId() -> CGWindowID? {
        let onScreen: CGWindowListOption = [.optionOnScreenOnly, .excludeDesktopElements]
        let list = (CGWindowListCopyWindowInfo(onScreen, kCGNullWindowID) as? [[String: Any]]) ?? []
        for entry in list where (entry[kCGWindowLayer as String] as? Int) == 0 {
            // Same filter as the placeholder rows: skip the invisible helper
            // surfaces some apps keep on screen at layer 0.
            let bounds = (entry[kCGWindowBounds as String] as? [String: CGFloat]) ?? [:]
            let alpha = (entry[kCGWindowAlpha as String] as? Double) ?? 0
            guard (bounds["Width"] ?? 0) >= 200, (bounds["Height"] ?? 0) >= 100, alpha > 0
            else { continue }
            return entry[kCGWindowNumber as String] as? CGWindowID
        }
        return nil
    }
}
