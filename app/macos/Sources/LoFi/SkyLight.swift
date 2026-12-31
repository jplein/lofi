// The private WindowServer (SkyLight) and HIServices calls behind the window
// switcher: which windows are on which Space, and making one of them the
// focused window wherever it is.
//
// Why private API
// ---------------
// No public API does either half. The public window list does not say which
// Space a window is on, and the public ways to focus another app's window
// (`NSRunningApplication.activate`, `kAXRaiseAction`, `kAXMain`,
// `kAXFocused`) can neither follow a window to another Space nor move
// keyboard focus to a window whose sibling on another display holds it. The
// README records both failures (gotchas 13-14) and the evidence that the
// calls below get past them.
//
// What they do instead is what AltTab, yabai and Hammerspoon do: never switch
// the Space themselves, but front the *window* and let WindowServer follow it.
//
//   1. `_SLPSSetFrontProcessWithOptions(psn, wid, userGenerated)`
//   2. two `SLPSPostEventRecordTo` records that make `wid` its app's key window
//   3. `kAXRaiseAction` (the caller's job: `WindowActivation.focus`)
//
// All of it runs with SIP on and nothing injected into the Dock, but steps 1
// and 2 do nothing useful without the Accessibility grant, which is why Window
// rows sit behind the same gate as the window-action commands.
//
// Why `dlsym`
// -----------
// Every symbol is looked up at run time instead of being declared with
// `@_silgen_name`. A declared symbol that a future macOS drops stops LoFi
// from launching at all (an unresolved-symbol error from dyld); a looked-up
// one comes back `nil`, and the launcher loses its Window rows and keeps
// everything else. Same policy as `_AXUIElementGetWindow` in
// `WindowControl.swift`.

import AppKit
import ApplicationServices

enum SkyLight {
    private typealias MainConnectionID = @convention(c) () -> Int32
    private typealias CopyManagedDisplaySpaces = @convention(c) (Int32) -> Unmanaged<CFArray>?
    private typealias CopyWindowsWithOptionsAndTags =
        @convention(c) (
            Int32, UInt32, CFArray, UInt32, UnsafeMutablePointer<UInt64>,
            UnsafeMutablePointer<UInt64>
        ) -> Unmanaged<CFArray>?
    private typealias SetFrontProcess =
        @convention(c) (UnsafeMutablePointer<ProcessSerialNumber>, UInt32, UInt32) -> Int32
    private typealias PostEventRecord =
        @convention(c) (
            UnsafeMutablePointer<ProcessSerialNumber>, UnsafeMutablePointer<UInt8>
        ) -> Int32
    private typealias GetProcessForPID =
        @convention(c) (pid_t, UnsafeMutablePointer<ProcessSerialNumber>) -> OSStatus
    private typealias CreateWithRemoteToken = @convention(c) (CFData) -> Unmanaged<AXUIElement>?

    private static let mainConnectionID: MainConnectionID? = resolve("SLSMainConnectionID")
    private static let copyManagedDisplaySpaces: CopyManagedDisplaySpaces? =
        resolve("SLSCopyManagedDisplaySpaces")
    private static let copyWindowsWithOptionsAndTags: CopyWindowsWithOptionsAndTags? =
        resolve("SLSCopyWindowsWithOptionsAndTags")
    private static let setFrontProcess: SetFrontProcess? =
        resolve("_SLPSSetFrontProcessWithOptions")
    private static let postEventRecord: PostEventRecord? = resolve("SLPSPostEventRecordTo")
    private static let getProcessForPID: GetProcessForPID? = resolve("GetProcessForPID")
    private static let createWithRemoteToken: CreateWithRemoteToken? =
        resolve("_AXUIElementCreateWithRemoteToken")

    private static func resolve<T>(_ name: String) -> T? {
        // RTLD_DEFAULT (-2) searches every loaded image; SkyLight and
        // HIServices are both loaded transitively by AppKit.
        let rtldDefault = UnsafeMutableRawPointer(bitPattern: -2)
        guard let symbol = dlsym(rtldDefault, name) else { return nil }
        return unsafeBitCast(symbol, to: T.self)
    }

    /// Whether the switcher can work on this OS: every symbol needed to list
    /// windows by Space *and* every symbol needed to focus one.
    ///
    /// It is all or nothing on purpose. Listing windows that can then only be
    /// focused through the public calls is the switcher that was shipped and
    /// withdrawn: a row that raises the right window and leaves keyboard focus
    /// on another one is worse than no row (README gotcha 14). So if any part
    /// of the focusing sequence is gone, there are no Window rows at all.
    ///
    /// `_AXUIElementCreateWithRemoteToken` is not on the list: without it
    /// `remoteElement` returns nil and windows on other Spaces are simply
    /// found later, the first time their Space is shown.
    static let isAvailable: Bool =
        mainConnectionID != nil && copyManagedDisplaySpaces != nil
        && copyWindowsWithOptionsAndTags != nil && setFrontProcess != nil
        && postEventRecord != nil && getProcessForPID != nil

    // MARK: - Spaces

    struct Spaces {
        /// Space ids in Mission Control order, display by display.
        var order: [UInt64] = []
        /// The Space each display is showing right now.
        var shown: Set<UInt64> = []
        /// `"Desktop 2"` or `"Full screen"`, with `", display 2"` appended
        /// when there is more than one display.
        var labels: [UInt64: String] = [:]
    }

    /// Every Space on every display, or nil when the symbols are missing.
    static func spaces() -> Spaces? {
        guard let cid = mainConnectionID?(),
            let displays = copyManagedDisplaySpaces?(cid)?.takeRetainedValue()
                as? [[String: Any]]
        else { return nil }
        var spaces = Spaces()
        var desktop = 0
        for (index, display) in displays.enumerated() {
            if let id = (display["Current Space"] as? [String: Any])?["id64"] as? UInt64 {
                spaces.shown.insert(id)
            }
            for space in (display["Spaces"] as? [[String: Any]]) ?? [] {
                guard let id = space["id64"] as? UInt64 else { continue }
                // Type 0 is a user desktop; anything else is a full-screen or
                // tiled-full-screen Space, which Mission Control does not
                // number. Desktops are numbered across displays, as Mission
                // Control numbers them.
                let isDesktop = (space["type"] as? Int) == 0
                if isDesktop { desktop += 1 }
                var label = isDesktop ? "Desktop \(desktop)" : "Full screen"
                if displays.count > 1 { label += ", display \(index + 1)" }
                spaces.order.append(id)
                spaces.labels[id] = label
            }
        }
        return spaces
    }

    /// Ids of the windows on `space`, of every process and layer.
    static func windowIds(on space: UInt64) -> [CGWindowID] {
        guard let cid = mainConnectionID?(), let copy = copyWindowsWithOptionsAndTags
        else { return [] }
        var setTags: UInt64 = 0
        var clearTags: UInt64 = 0
        let spaces = [NSNumber(value: space)] as CFArray
        // Options 0x7 include minimized windows; 0x2 alone lists only the
        // ones currently drawn.
        let ids = copy(cid, 0, spaces, 0x7, &setTags, &clearTags)?.takeRetainedValue()
        return (ids as? [CGWindowID]) ?? []
    }

    // MARK: - Focus

    /// What WindowServer answered to each call of `front`. Zero is success.
    struct FrontStatus {
        let setFront: Int32
        let keyDown: Int32
        let keyUp: Int32

        var succeeded: Bool { setFront == 0 && keyDown == 0 && keyUp == 0 }
    }

    /// `kCPSUserGenerated`: front the process as if the user had asked for
    /// this window, which is what makes WindowServer honor the window id.
    private static let userGenerated: UInt32 = 0x200
    /// The length the key-window record declares. AltTab and yabai hard-code
    /// this value on every macOS version. macOS 27.0.1 reports the same
    /// figure from `SLSEventRecordLength`; 27.3.1 reports 288 and accepts
    /// this record anyway, on every activation logged there. Checking the
    /// reported length before posting is what broke the first build of this
    /// on 27.3.1 (windows came forward without becoming active), so the
    /// length is not consulted.
    private static let recordLength: UInt32 = 0xf8
    /// Bytes allocated for the record, all zero past the declared length.
    /// WindowServer can read beyond the length it is told (AltTab pads to
    /// 0x100 for that reason, citing macOS 14.7.4 and later), and a Swift
    /// array of exactly 0xf8 bytes would hand it whatever follows on the
    /// heap. The margin is generous because macOS 27.3.1 already reports a
    /// longer record than the one declared.
    private static let recordCapacity = 0x400
    /// Where the synthetic click lands, in both global and window-local
    /// coordinates: far outside any window's content, so that it makes the
    /// window key without pressing anything in it. The value is AltTab's.
    ///
    /// Finite coordinates matter. The layout AltTab and yabai once shared
    /// filled the window-local point with 0xff, which the receiving app reads
    /// as a click at (NaN, NaN), and apps acted on the garbage: Chrome "app"
    /// windows closed when focused this way (yabai issue 2816), and Telegram
    /// was reported to crash on macOS 27.2.
    private static let offContentPoint = CGPoint(x: 300_000, y: 300_000)

    /// Make `pid` the front process through its window `windowId`, then make
    /// that window the app's key window. WindowServer switches Space, on
    /// whichever display, when the window is not on one being shown.
    ///
    /// The key-window step is the one the withdrawn AX-only switcher lacked,
    /// and it is what moves keyboard focus when the app's previous key window
    /// is on a different display (README gotcha 14).
    ///
    /// Returns nil when the process cannot be addressed at all: the symbols
    /// are missing, or `pid` has exited.
    static func front(pid: pid_t, windowId: CGWindowID) -> FrontStatus? {
        guard let setFront = setFrontProcess, let post = postEventRecord,
            let getPSN = getProcessForPID
        else { return nil }
        var psn = ProcessSerialNumber()
        guard getPSN(pid, &psn) == noErr else { return nil }

        // The order yabai and AltTab use: front the process through the
        // window, then retarget the key window with a synthetic click (mouse
        // down, then up).
        let frontStatus = setFront(&psn, windowId, userGenerated)
        var record = keyWindowRecord(for: windowId)
        record[0x08] = 0x01
        let down = post(&psn, &record)
        record[0x08] = 0x02
        let up = post(&psn, &record)
        return FrontStatus(setFront: frontStatus, keyDown: down, keyUp: up)
    }

    /// The record `front` posts, with the event type at 0x08 left for the
    /// caller to set. The layout is the one AltTab ships today
    /// (`WindowFocusEvent.swift` in lwouis/alt-tab-macos): length at 0x04,
    /// event type at 0x08, the click's global location at 0x10 and its
    /// window-local location at 0x20, 0x10 at 0x3a, the window id at 0x3c.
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

    // MARK: - AX elements by remote token

    /// The AX element numbered `elementId` inside the app at `pid`, built
    /// directly from a "remote token" instead of being handed out by the app.
    /// This is the only route to the AX element of a window on a Space that
    /// is not being shown, because `kAXWindowsAttribute` leaves those out.
    ///
    /// The element may not exist; the caller finds out by asking it
    /// something. The 20-byte token layout (pid, 0, 'coco', id) is AltTab's.
    /// Safe to call off the main thread.
    static func remoteElement(pid: pid_t, elementId: UInt64) -> AXUIElement? {
        guard let create = createWithRemoteToken else { return nil }
        var token = Data(capacity: 20)
        withUnsafeBytes(of: pid) { token.append(contentsOf: $0) }
        withUnsafeBytes(of: Int32(0)) { token.append(contentsOf: $0) }
        withUnsafeBytes(of: Int32(0x636f_636f)) { token.append(contentsOf: $0) }
        withUnsafeBytes(of: elementId) { token.append(contentsOf: $0) }
        return create(token as CFData)?.takeRetainedValue()
    }

    /// False when `remoteElement` can never return anything on this OS.
    static var hasRemoteElements: Bool { createWithRemoteToken != nil }
}
