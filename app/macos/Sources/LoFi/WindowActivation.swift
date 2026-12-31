// Focusing the window a Window row stands for, on whatever Space and display
// it is.
//
// The sequence
// ------------
//   1. un-minimize, if the window is in the Dock
//   2. `SkyLight.front`: front the process through the window, then post the
//      synthetic click that makes the window its app's key window
//   3. `kAXRaiseAction`
//
// Steps 2 and 3 are the order AltTab and yabai use. LoFi never switches Space
// itself: WindowServer does, as a consequence of step 2, when the window is
// not on a Space being shown. `SkyLight.swift` says why the calls are private
// and what the click is for; the README's *Window switcher* section has the
// evidence that the sequence works and what was tried before it.
//
// Why there is no fallback
// ------------------------
// The spike this replaced fell back on the public calls
// (`NSRunningApplication.activate`, then AX raise, main and focused) when a
// window had not become active 400 ms after the private sequence. That
// fallback never ran in any of the 32 activations logged on macOS 27.3.1,
// across two machines, so it is gone. Kept, it would be unexercised code that
// fires on a timer; and what it does is the AX-only sequence README gotcha 14
// describes, which raised every window of the app on every display and left
// keyboard focus where it was. That is a worse outcome to hand someone than a
// window that plainly did not come forward.
//
// A failure is therefore reported and not papered over. `focus` returns false
// when WindowServer refuses the request, the caller dismisses the panel the
// way it does for Esc, and the user is back where they started.
//
// Why it checks its own work
// --------------------------
// The sequence rests on a hand-built event record whose layout Apple does not
// publish, and macOS 27.3.1 already reports a different size for that record
// from the one this code declares (see `recordLength` in `SkyLight.swift`).
// When a future macOS stops honoring it, the likely symptom is not an error
// code: every call still returns zero and the window simply is not focused.
// So one second after each activation `focus` reads back which app is
// frontmost and which window that app says is focused, and logs at `.error`
// if either is not the one asked for. It changes nothing; it is there so that
// "the switcher stopped working after an OS update" arrives with a log line
// that says which step to look at.

import AppKit
import ApplicationServices
import os

private let log = Logger(subsystem: "dev.jplein.lofi", category: "window-switcher")

enum WindowActivation {
    /// Past the Space-switch animation: in the logged tests a switch to
    /// another Space had never finished 150 ms after the sequence and always
    /// had by 400 ms.
    private static let checkDelay: TimeInterval = 1.0
    /// Bumped by every `focus` and every summon, so that the check for an
    /// earlier activation stands down when the user has since done something
    /// that moves focus on purpose. Main thread only.
    private static var generation = 0

    /// LoFi has been summoned: whatever is focused a moment from now is the
    /// user's doing, so a check still pending for the last activation would
    /// have nothing to say. Main thread only.
    static func summoned() {
        generation += 1
    }

    /// Focus the window `windowId` of the app at `pid`. Returns whether
    /// WindowServer accepted the request to front it, which is what tells
    /// the caller whether another app is about to take the foreground.
    ///
    /// Main thread only. The AX calls here are synchronous messages to the
    /// target app, so an app that is not answering holds each for up to the
    /// 250 ms messaging timeout. That is accepted: the three steps have only
    /// been tested in this order with nothing in between, and a window whose
    /// app is not answering cannot usefully be switched to anyway.
    static func focus(windowId: CGWindowID, pid: pid_t) -> Bool {
        let element = WindowCatalog.element(windowId: windowId, pid: pid)
        if let element, isMinimized(element) {
            // Fronting a minimized window leaves it in the Dock.
            _ = AXUIElementSetAttributeValue(
                element, kAXMinimizedAttribute as CFString, false as CFTypeRef)
        }

        guard let front = SkyLight.front(pid: pid, windowId: windowId) else {
            log.error("focus: cannot address pid \(pid, privacy: .public); it may have exited")
            return false
        }
        // The catalog only lists windows it holds an element for, so a
        // missing one means the app's entry was dropped between the summon
        // and this call, which takes the window closing.
        let raise = element.map { AXUIElementPerformAction($0, kAXRaiseAction as CFString) }
        let raiseStatus = raise.map { String($0.rawValue) } ?? "no AX element"
        let steps =
            "wid=\(windowId) pid=\(pid) setFront=\(front.setFront) "
            + "keyEvents=\(front.keyDown),\(front.keyUp) raise=\(raiseStatus)"
        if front.succeeded {
            log.info("focus: \(steps, privacy: .public)")
        } else {
            log.error("focus: WindowServer refused a step: \(steps, privacy: .public)")
        }

        generation += 1
        let activation = generation
        DispatchQueue.main.asyncAfter(deadline: .now() + checkDelay) {
            check(windowId: windowId, pid: pid, steps: steps, activation: activation)
        }
        return front.setFront == 0
    }

    /// Log when the window `focus` was asked for is not the focused one.
    ///
    /// Stands down when LoFi has been summoned again or another window has
    /// been picked since: either makes a different window focused on
    /// purpose. What it cannot tell apart is a failed activation from one
    /// that worked and was followed, inside the second, by the user moving
    /// on; the message says so.
    ///
    /// LoFi itself still being the active app is not a reason to stand down.
    /// That is what a front request WindowServer accepted and then did
    /// nothing about looks like: after a `.handoff` dismiss LoFi stays
    /// active until some other app takes over (`AppDelegate.dismissPanel`).
    private static func check(windowId: CGWindowID, pid: pid_t, steps: String, activation: Int) {
        guard activation == generation else { return }
        let frontmost = NSWorkspace.shared.frontmostApplication?.processIdentifier
        // Off the main thread: this is one more message to the target app,
        // and nothing is waiting for the answer.
        DispatchQueue.global(qos: .utility).async {
            let focused = focusedWindowId(pid: pid)
            // No answer from the app is not evidence either way.
            guard frontmost != pid || (focused != nil && focused != windowId) else { return }
            let frontmostPid = frontmost.map { String($0) } ?? "none"
            let focusedWid = focused.map { String($0) } ?? "unknown"
            let report =
                "focus did not land (or focus moved on within \(Int(checkDelay)) s): "
                + "\(steps) | frontmostPid=\(frontmostPid) appFocusedWid=\(focusedWid)"
            log.error("\(report, privacy: .public)")
        }
    }

    private static func isMinimized(_ element: AXUIElement) -> Bool {
        var value: CFTypeRef?
        guard
            AXUIElementCopyAttributeValue(element, kAXMinimizedAttribute as CFString, &value)
                == .success
        else { return false }
        return (value as? Bool) ?? false
    }

    /// The id of the window the app at `pid` reports as focused, or nil.
    private static func focusedWindowId(pid: pid_t) -> CGWindowID? {
        let app = AXUIElementCreateApplication(pid)
        _ = AXUIElementSetMessagingTimeout(app, WindowDiscovery.messagingTimeoutSeconds)
        var value: CFTypeRef?
        guard
            AXUIElementCopyAttributeValue(app, kAXFocusedWindowAttribute as CFString, &value)
                == .success,
            let value, CFGetTypeID(value) == AXUIElementGetTypeID()
        else { return nil }
        // CFTypeRef -> AXUIElement is an unchecked CoreFoundation downcast,
        // made safe by the type-id check above.
        return AXWindowFinder.cgWindowId(of: value as! AXUIElement)
    }
}
