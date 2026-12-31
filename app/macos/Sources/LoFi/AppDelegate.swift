// `AppDelegate` is the top-level coordinator for the long-running LoFi
// daemon. It registers an Alt+Space global hotkey at launch, stays
// resident in the background until the hotkey fires (or `:activate`
// sends a reopen event), then summons the panel — gathering the
// fresh frontmost-non-LoFi window for command targeting on every
// summon. Activating an entry or pressing Esc hides the panel and
// returns LoFi to the background without terminating. Cmd-Q in the
// hidden menu is the explicit quit path.
//
// Daemon lifecycle
// ----------------
// `applicationDidFinishLaunching` does the *summon-stable* setup
// once: open the MRU SQLite store, build the panel + list
// controller, register the hotkey. It does **not** show the panel —
// the user has to summon. The per-summon work (enumerate `.app`
// bundles, gather command target, push entries, apply MRU, reset UI
// state) happens in `summonPanel` so both the app list and the
// command target reflect the system state at summon time, not at
// process-start time — newly installed apps appear without a relaunch.
//
// `applicationShouldHandleReopen` is the Launch Services hook
// `:activate` (and a Dock click on a regular-app LoFi build) uses to
// summon. Returning `false` tells AppKit not to open its default
// window (LSUIElement apps don't have one anyway, but the contract
// is clearer if we say so).
//
// The hotkey handler routes through `toggleOrSummon` so pressing
// Alt+Space while the panel is already up (and LoFi is active)
// dismisses — Spotlight behavior. The visibility check uses
// `NSApp.isActive` rather than `panel.isVisible` because
// `hidesOnDeactivate = true` couples those two states tightly and
// `isActive` is the more direct signal.
//
// Permissions
// -----------
// Window-action commands need the **Accessibility** TCC grant, checked
// at process start (TCC freezes the answer there — gotcha 10). The
// first summon that finds it missing fires the system prompt and returns
// WITHOUT showing the panel: our `.floating`-level panel composites on
// top of the centered TCC dialog (window level beats activation for
// z-order, so `ignoringOtherApps` can't push it behind), so we let the
// dialog own the screen instead. The prompt fires exactly once
// (`promptedForPermission`); later summons in the same process show the
// panel in degraded apps-only mode (apps + power commands; no window
// commands). After the user grants and relaunches, the new process sees
// Accessibility and runs the full path from its first summon. LoFi
// deliberately does NOT request Screen Recording — `WindowDiscovery`
// reads the user's foreground window via AX, so the second TCC grant
// other launchers (and earlier LoFi builds) needed is gone.

import AppKit
import Carbon.HIToolbox

final class AppDelegate: NSObject, NSApplicationDelegate {
    private let entries = EntryList()
    private var panelController: PanelController?
    // NSTableView holds dataSource and delegate as weak references; if
    // the only strong reference to the list controller is a local var
    // in `applicationDidFinishLaunching`, it deallocates as soon as
    // that method returns and the table silently stops asking for cell
    // views. Pinning it on the delegate keeps it alive for the process
    // lifetime.
    private var listController: AppListController?
    // Held for the process lifetime so the underlying SQLite connection
    // stays open between summons. `nil` when `MruStore.init?` failed —
    // LoFi proceeds without MRU ordering in that case.
    private var mruStore: MruStore?
    // Persistent per-window pre-maximize frame store for the
    // toggle-maximize command. The save (on maximize) and the take
    // (on un-maximize) typically span multiple summons of the same
    // long-running process; UserDefaults is the on-disk backing
    // store so it also survives a quit/relaunch.
    private let savedFrameStore = SavedFrameStore()
    // The user's `~/Library/Preferences/LoFi/config.toml`, re-read by
    // every `summonPanel` so an edit takes effect on the next summon
    // rather than the next relaunch (see `Config.swift`). Starts at the
    // defaults so nothing reads an unset value before the first summon.
    private var config = Config.defaults
    // Globally-frontmost non-LoFi window, captured fresh by every
    // `summonPanel`. `nil` between summons / when there's no target.
    // Pushed into the list controller before the panel is shown.
    private var commandTarget: WindowCommands.CommandTarget?
    // macOS-side companion data for Window entries, rebuilt by every
    // `summonPanel` (`pushWindows`) and handed to the list controller
    // alongside `commandTarget`. It stays Swift-side because neither
    // field means anything to the Rust core: `pid` is what
    // `WindowActivation.focus` addresses the owning process by, and
    // `appLabel` is display text that must not be searchable (see
    // `pushWindows`).
    private var windowAux: [UInt64: (pid: pid_t, appLabel: String)] = [:]
    // Registration token for the Space-change observer that keeps the
    // window catalog warm. Held for the life of the process; nil when
    // Accessibility is missing and there is no catalog to keep warm.
    private var spaceChangeObserver: NSObjectProtocol?
    // Set once, on the first summon that finds a permission missing,
    // right before we fire the TCC prompts and bail without showing
    // the panel (so the panel doesn't bury the system dialogs). Gates
    // that prompt-and-bail path to exactly once per process — later
    // missing-permission summons skip it and show the panel in
    // degraded apps-only mode instead.
    private var promptedForPermission = false
    // Live for the process lifetime; deinit unregisters via Carbon.
    private var hotkey: GlobalHotkey?
    // Bumped on every summon and every dismiss. A `.handoff` dismiss
    // schedules a delayed "is LoFi still active?" check that must only
    // act if nothing else happened in between — a re-summon inside the
    // grace period makes LoFi legitimately active again, and the stale
    // check must not tear that fresh panel down. Comparing generations
    // is cheaper and clearer than tracking/cancelling work items.
    private var dismissGeneration = 0
    // How long a handed-off target gets to activate before we conclude
    // nobody is taking the foreground from us and hide anyway. A running
    // app activates in milliseconds; a cold launch has usually at least
    // registered with the window server inside a second. Long enough
    // that the race this exists to avoid (gotcha 34) has fully settled.
    private static let handoffGracePeriod: TimeInterval = 1.0

    func applicationDidFinishLaunching(_ notification: Notification) {
        installHiddenMenu()

        // Bound every AX cross-process message process-wide so no
        // unresponsive foreground app can hang a summon for the ~6s AX
        // default. The command-target discovery (`WindowDiscovery`) additionally
        // retries transient `.cannotComplete` failures — see README gotcha 33.
        WindowDiscovery.installMessagingTimeout()

        // Get the window switcher's catalog current before anyone asks
        // for it, and keep it current as Spaces change — see
        // `WindowCatalog.warm` for what each of the two buys. The
        // Accessibility state is fixed for the life of the process
        // (README gotcha 10), so checking it once here is enough.
        if Permissions.accessibility() {
            WindowCatalog.warm()
            spaceChangeObserver = NSWorkspace.shared.notificationCenter.addObserver(
                forName: NSWorkspace.activeSpaceDidChangeNotification,
                object: nil,
                queue: .main
            ) { _ in WindowCatalog.warm() }
        }

        // Open the persistent MRU store. Re-applied on every summon
        // (`applyMru` is cheap — just sorts the in-memory entries
        // vec by the SQLite-backed rank).
        mruStore = MruStore(path: MruStore.defaultPath())

        // Build the panel + list controller once, with empty entries.
        // The first summon will populate the list before showing.
        let listController = AppListController(
            entries: entries,
            mruStore: mruStore,
            windowAux: windowAux,
            commandTarget: nil,
            savedFrameStore: savedFrameStore,
            onDismiss: { [weak self] mode in self?.dismissPanel(mode) }
        )
        self.listController = listController
        let controller = PanelController(
            searchView: listController.searchView,
            searchResponder: listController.searchInput,
            listView: listController.listView
        )
        panelController = controller

        // Register Option+Space as the system-wide summon hotkey.
        // Carbon constants: `kVK_Space` from `HIToolbox/Events.h`,
        // `optionKey = 1 << 11` from `HIToolbox/Events.h`. The press
        // handler runs on the main thread (Carbon event dispatch is
        // main-threaded), so no extra hop is needed before touching
        // the panel.
        hotkey = GlobalHotkey(
            keyCode: UInt32(kVK_Space),
            modifiers: UInt32(optionKey)
        ) { [weak self] in
            self?.toggleOrSummon()
        }
    }

    /// Launch Services delivers a reopen event when an already-running
    /// LSUIElement app is `open`-ed again (the `:activate` target uses
    /// `open -b dev.jplein.lofi` for exactly this). Treat it as an
    /// explicit summon request.
    ///
    /// Returning `false` keeps AppKit from trying to open its default
    /// window (we don't have one — the panel is owned by the
    /// `PanelController`).
    func applicationShouldHandleReopen(
        _ sender: NSApplication,
        hasVisibleWindows flag: Bool
    ) -> Bool {
        summonPanel()
        return false
    }

    /// Hotkey entry point. Spotlight-style toggle: if LoFi is the
    /// foreground app, the user wants the panel to go away;
    /// otherwise summon it. `NSApp.isActive` is the right
    /// discriminator (rather than `panel.isVisible`) because
    /// `hidesOnDeactivate = true` couples key status and visibility,
    /// and isActive is the cleaner signal for "the user is
    /// currently interacting with LoFi."
    private func toggleOrSummon() {
        if NSApp.isActive {
            dismissPanel(.hideApp)
        } else {
            summonPanel()
        }
    }

    /// Rebuild the entry list from the cached app set + freshly
    /// gathered commands, apply MRU, hand the new state to the list
    /// controller, then activate + show.
    ///
    /// The `entries.clear()` at the top is critical: without it,
    /// every summon would *append* a fresh copy of apps + commands
    /// to the list, the user would see duplicates, and stale
    /// command targets would linger from earlier summons. The
    /// `lofi_entries_clear` FFI was added specifically for this
    /// call.
    ///
    /// Command-target gathering happens *before* `NSApp.activate`
    /// so `WindowDiscovery.frontmostNonLoFi` reads
    /// `NSWorkspace.frontmostApplication` while LoFi is still
    /// background — meaning the foreground app is the one the user
    /// was just using, not LoFi itself. (`WindowDiscovery` filters
    /// by pid and bundle id anyway as belt-and-suspenders.)
    private func summonPanel() {
        // Window-action commands are gated on the Accessibility TCC grant
        // (AX raise/move/resize). It's captured at process start, so
        // freshly-granted access only takes effect on the next launch
        // (relaunch via `:close` + `:launch`, or Cmd-Q + `:launch`).
        // Screen Recording is no longer needed — `WindowDiscovery` reads
        // the foreground window via AX.
        let canSeeWindows = Permissions.accessibility()

        // First summon that finds Accessibility missing: fire the TCC
        // prompt and bail BEFORE showing the panel. Our `.floating` panel
        // composites on top of the centered system dialog (window level
        // beats activation for z-order, so `ignoringOtherApps` can't push
        // it behind), so showing it would bury the dialog. Runs once per
        // process (`promptedForPermission`); the user grants, relaunches
        // (gotcha 10), and the next process takes the full path. Later
        // missing-permission summons fall through and show the panel in
        // degraded apps-only mode.
        if !canSeeWindows && !promptedForPermission {
            promptedForPermission = true
            Permissions.requestAccessibility()
            return
        }

        // Start reading the open windows before anything else. The reads
        // are messages to other apps and run off the main thread, so
        // everything this function does between here and `pushWindows` is
        // time the window list does not cost — see `WindowCatalog`. Behind
        // the Accessibility gate because the titles come from AX, and
        // before `NSApp.activate` so that the front-to-back order the rows
        // take is the user's, not one with LoFi in it.
        let windowRefresh = canSeeWindows ? WindowCatalog.beginRefresh() : nil

        // Reset state from the previous summon.
        entries.clear()
        commandTarget = nil
        windowAux = [:]

        // Pick up any edit to the config file since the last summon. The
        // whole file is optional; a missing one is the defaults, silently.
        config = Config.load()

        // Bundle ids of currently-running processes, used to stamp
        // `isRunning` on app rows. `runningApplications` returns every
        // process regardless of which macOS Space its windows live on, so
        // an app whose only window is on a different Space (e.g. Firefox
        // Developer Edition on Space 2 while the user is on Space 1) is
        // still reported as running. The trade: menu-bar agents
        // (Karabiner, Rectangle, …) show the dot whenever their process
        // is alive, even without a window — a small semantic shift from
        // "has a window" to "process is up." No TCC grant required, so
        // the indicator works in degraded (apps-only) mode too.
        var runningBundleIds: Set<String> = []
        for running in NSWorkspace.shared.runningApplications {
            if let bid = running.bundleIdentifier {
                runningBundleIds.insert(bid)
            }
        }

        // Re-discover the installed apps on every summon so apps
        // installed (or removed) while LoFi is resident show up without
        // a relaunch. The file-system walk + bundle reads cost ~50ms on
        // a typical Mac — small enough to absorb on each Alt+Space press,
        // and it keeps the list always-correct rather than frozen at
        // launch. `isRunning` is recomputed every summon from the
        // freshly-gathered window list above.
        for app in AppDiscovery.discover() {
            _ = entries.pushApplication(
                name: app.name,
                bundleId: app.bundleId,
                icon: app.bundlePath,
                isRunning: runningBundleIds.contains(app.bundleId)
            )
        }

        if canSeeWindows {
            pushCommands()
            pushWindows(windowRefresh)
        }

        // Power commands (Lock / Log Out / Sleep / Restart / Shutdown)
        // are unconditional — they don't depend on the focused window,
        // permissions, or any runtime state, so the rows always appear.
        // Matches GNOME's `power::gather_power_commands` shape.
        pushPowerCommands()

        // Apply MRU after every push so the user's recent picks
        // bubble to the top. Cheap (in-memory sort against the
        // SQLite-backed rank).
        if let store = mruStore {
            entries.applyMru(store: store)
        }

        // Hand the fresh command target to the list controller and
        // reset its UI state (search input, table selection) before
        // the panel becomes visible. Order matters here: if we
        // showed the panel first the user might briefly see the
        // *previous* summon's state.
        listController?.setCommandTarget(commandTarget)
        listController?.setWindowAux(windowAux)
        listController?.reset()

        // Invalidate any pending handoff check from the previous dismiss
        // (see `dismissPanel`): we're about to be active on purpose. The
        // same goes for the window switcher's check on its last activation.
        dismissGeneration += 1
        WindowActivation.summoned()

        // `LSUIElement=YES` keeps LoFi out of the Dock; `activate`
        // is what brings it forward each summon. We always ignore
        // other apps here — the one case that must not cover the
        // system permission dialog (the first missing-permission
        // summon) returns above before reaching this point.
        NSApp.activate(ignoringOtherApps: true)
        panelController?.show()
    }

    /// Hide the panel and step LoFi back to the background without
    /// terminating. Two paths reach this: explicit dismiss (Esc, or
    /// the `onDismiss` callback after an entry activation) and
    /// implicit dismiss via `hidesOnDeactivate = true` (the panel
    /// vanishes when LoFi loses key — the dismissPanel call here is
    /// then mostly redundant, but `NSApp.hide` cleans up the
    /// "inactive but technically frontmost" state cmd-tab would
    /// otherwise show).
    ///
    /// `NSApp.hide` runs immediately only for `.hideApp`. When the user
    /// picked an entry that activates another app (`.handoff`), hiding
    /// LoFi right away would make macOS activate the *previous* app in a
    /// race with the target's own activation — the "Safari ends up second
    /// in the Cmd-Tab order" bug. See `DismissMode` in
    /// `AppListController.swift`.
    ///
    /// `.handoff` instead schedules a check `handoffGracePeriod` later:
    /// if LoFi is *still* the active app by then, the target never took
    /// the foreground (background-only agent app, launch that failed
    /// silently, user cancelled a launch prompt) and we hide after all.
    /// Without this, LoFi would linger as an active app with no windows —
    /// swallowing keystrokes, and making the next Option+Space read as a
    /// toggle-off instead of a summon. By the time the check fires any
    /// activation that was going to land has landed, so hiding then
    /// cannot re-create the race. `dismissGeneration` guards against a
    /// stale check acting after a re-summon.
    private func dismissPanel(_ mode: DismissMode) {
        panelController?.hide()
        dismissGeneration += 1
        switch mode {
        case .hideApp:
            NSApp.hide(nil)
        case .handoff:
            let generation = dismissGeneration
            DispatchQueue.main.asyncAfter(
                deadline: .now() + Self.handoffGracePeriod
            ) { [weak self] in
                guard let self, self.dismissGeneration == generation,
                    NSApp.isActive
                else { return }
                NSApp.hide(nil)
            }
        }
    }

    /// Window-action command ids in display order. Mirrors
    /// `CommandKind::as_id` (`app/core/src/lib.rs`); the GNOME
    /// platform's `commands.rs::ALL_KINDS` is the same order minus
    /// `next_display`/`previous_display` (not implemented in the
    /// GNOME extension yet — they appear only on macOS).
    private static let commandIdsAlwaysAvailable = [
        "center",
        "center_third",
        "center_half",
        "center_two_thirds",
        "left_third",
        "left_half",
        "left_two_thirds",
        "right_third",
        "right_half",
        "right_two_thirds",
        "standard_size",
        "minimize",
        "toggle_maximize",
        "toggle_fullscreen",
    ]

    /// Multi-display command ids appended to `commandIdsAlwaysAvailable`
    /// only when at least 2 displays are attached. Single-display users
    /// never see "Next display" / "Previous display" rows because the
    /// commands would be no-ops there — `WindowControl.moveToDisplay`
    /// would just return `false` for `screens.count < 2`, so showing
    /// the rows would be a dead affordance.
    private static let commandIdsMultiDisplay = [
        "next_display",
        "previous_display",
    ]

    /// Power-command ids in display order. Mirrors `PowerCommandKind::as_id`
    /// (`app/core/src/lib.rs`) and matches GNOME's `power::ALL_KINDS`. These
    /// are always available regardless of permissions — the dispatch path
    /// (`PowerCommands.activate`) doesn't depend on the focused window or
    /// any TCC grant. Lock/Sleep shell out to `CGSession` / `pmset`;
    /// Log Out / Restart / Shutdown go through `loginwindow` via raw Apple
    /// events.
    private static let powerCommandIds = [
        "lock_session",
        "logout",
        "suspend",
        "restart",
        "shutdown",
    ]

    /// Gather the command target and push the command entries. No-op
    /// (and leaves `commandTarget` nil) when there's no usable target,
    /// so the command rows simply don't appear — GNOME parity. The
    /// multi-display ids are appended only when ≥ 2 displays are
    /// attached.
    ///
    /// After the push, fill `target.standardRect` by scanning the pushed
    /// rows for the `standard_size` command and reading its computed
    /// geometry. This single-sources the StandardSize restore rect from
    /// Rust's `compute_geometry` (so the 2/3 math isn't duplicated in
    /// Swift); `toggleMaximize` uses it only as the no-saved-frame
    /// fallback. The scan is BY ID (not a fixed index) and happens before
    /// any filter so it's robust to ordering.
    private func pushCommands() {
        guard var target = WindowCommands.gatherTarget(gaps: config.gaps) else { return }

        var ids = Self.commandIdsAlwaysAvailable
        if NSScreen.screens.count >= 2 {
            ids.append(contentsOf: Self.commandIdsMultiDisplay)
        }
        for id in ids {
            _ = entries.pushCommand(
                kindId: id,
                targetWindowId: target.windowId,
                waX: Int32(target.workArea.minX.rounded()),
                waY: Int32(target.workArea.minY.rounded()),
                waW: Int32(target.workArea.width.rounded()),
                waH: Int32(target.workArea.height.rounded()),
                frameX: Int32(target.currentFrame.minX.rounded()),
                frameY: Int32(target.currentFrame.minY.rounded()),
                frameW: Int32(target.currentFrame.width.rounded()),
                frameH: Int32(target.currentFrame.height.rounded())
            )
        }

        // Scan by id (no filter is active yet, so the filtered index space
        // equals the push order) for the standard_size command's computed
        // rect. Used as the toggle-maximize fallback.
        for row in 0..<entries.count where entries.commandId(at: row) == "standard_size" {
            if let geo = entries.commandGeometry(at: row, gaps: target.gaps) {
                target.standardRect = CGRect(
                    x: CGFloat(geo.x),
                    y: CGFloat(geo.y),
                    width: CGFloat(geo.w),
                    height: CGFloat(geo.h)
                )
            }
            break
        }

        commandTarget = target
    }

    /// Push one Window row per open window, on any Space or display, and
    /// record the Swift-side companion data the row label and activation
    /// need. `refresh` is nil when the switcher is unavailable on this
    /// macOS, and then there are simply no Window rows.
    ///
    /// The Rust entry gets the bare app name, because that is what the
    /// matcher searches. The *label* additionally carries the Space
    /// ("Safari · Desktop 2") for a window that is not on a Space being
    /// shown, so the user can tell that picking it will switch Space. It
    /// is kept out of the searchable text on purpose: typing "desktop"
    /// should not match every window that happens to be elsewhere.
    /// `workspace` stays 0: macOS Spaces are not the Mutter-style
    /// workspaces that field models (see `DiscoveredWindow.workspace`).
    private func pushWindows(_ refresh: WindowCatalog.Refresh?) {
        guard let refresh else { return }
        for window in refresh.windows() {
            let appLabel =
                window.spaceLabel.map { "\(window.appName) · \($0)" } ?? window.appName
            windowAux[UInt64(window.id)] = (pid: window.pid, appLabel: appLabel)
            _ = entries.pushWindow(
                id: UInt64(window.id),
                title: window.title,
                appName: window.appName,
                icon: window.bundlePath,
                workspace: 0,
                appDesktopId: window.bundleId
            )
        }
    }

    /// Push one row per `PowerCommandKind`. Unlike the window-action
    /// commands these don't depend on a target window or permissions,
    /// so they appear unconditionally — the user always has Lock / Log
    /// Out / Sleep / Restart / Shutdown available from the launcher.
    private func pushPowerCommands() {
        for id in Self.powerCommandIds {
            _ = entries.pushPowerCommand(kindId: id)
        }
    }

    private func installHiddenMenu() {
        let mainMenu = NSMenu()
        let appMenuItem = NSMenuItem()
        let appMenu = NSMenu()
        let quit = NSMenuItem(
            title: "Quit LoFi",
            action: #selector(NSApplication.terminate(_:)),
            keyEquivalent: "q"
        )
        quit.keyEquivalentModifierMask = [.command]
        appMenu.addItem(quit)
        appMenuItem.submenu = appMenu
        mainMenu.addItem(appMenuItem)
        NSApp.mainMenu = mainMenu
    }
}
