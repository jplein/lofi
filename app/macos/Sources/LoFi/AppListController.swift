// `NSTableView` data source + delegate backed by a Rust-owned
// `EntryList`. Owns the panel's search field — a borderless `NSTextField`
// inside `SearchHeaderView` (this controller is the field's delegate;
// every keystroke flows through to `entries.setQuery(...)` and then
// triggers a `tableView.reloadData()`).
//
// Interaction model (Spotlight-style):
//   - The search field stays first responder the whole time. Typing
//     filters the list; arrow keys move the table's selection without
//     ever taking focus away from the field.
//   - Row 0 is auto-selected after every reload so the user can hit
//     Enter immediately on the most-likely match. A rounded pill
//     highlight makes the selected row visible (drawn by
//     `RoundedSelectionRowView`; see its note for why we draw it
//     ourselves rather than rely on the table style).
//   - Enter or a single click launches the highlighted app via
//     `NSWorkspace.openApplication(at:configuration:)` and quits LoFi.
//   - Esc quits LoFi without launching anything.
//
// The view hierarchy is built programmatically rather than via a NIB so
// the project has no .xib artifact to keep in sync.
//
// Each row renders `[icon] name … [category]`:
//   - `NSImageView` (24×24), icon resolved via
//     `IconCache.shared.icon(forFile: bundlePath)` where `bundlePath`
//     comes from `entries.icon(at:)`. macOS pushes the `.app` bundle
//     path into the Rust core's icon field; `IconCache` memoizes the
//     `NSWorkspace.shared.icon(forFile:)` result for the process
//     lifetime so repeated summons don't re-hit IconServices per row
//     (see `IconCache.swift`).
//   - Name `NSTextField`, label color, system font.
//   - Flexible spacer (provided by the stack view's distribution +
//     hugging-priority math).
//   - Category `NSTextField`, `.secondaryLabelColor`, smaller font,
//     trailing-aligned.
//
// Lifetime note: `NSTableView.dataSource` and `.delegate` are weak
// references (and the search field's `NSTextField.delegate` is too).
// Whoever creates an
// `AppListController` must keep a strong reference for the table's
// lifetime, or the table silently stops asking for cell views and rows
// render blank. See `AppDelegate`.

import AppKit

// Row height is 44pt (vs. 36pt before the running-indicator slice). The
// icon-plus-dot column is 29pt tall (24 + 2 + 3) and sits slightly below
// the row's vertical center (`kIconColumnVerticalOffset`), so the row has
// ~10pt of padding above the icon and ~4pt below the dot. The padding is
// uniform across every row — command rows with no dot still see the
// same margins, because the dot view is always part of the icon column
// (only its layer's `backgroundColor` toggles). The selection pill
// (`RoundedSelectionRowView`) stays inset 2pt vertically, so it grows
// in lockstep with the row height.
private let kRowHeight: CGFloat = 44
// Nudge the icon+dot column slightly below the row's vertical center.
// The text in the row (aligned to the icon's center) reads as noticeably
// high when the block is exactly centered, because the dot occupies the
// lower half of the column. Offsetting the whole block downward by a
// couple of points trades a bit of bottom padding for text that visually
// sits near the row's vertical center.
private let kIconColumnVerticalOffset: CGFloat = 3
private let kIconSize: CGFloat = 24
private let kCategoryFontSize: CGFloat = 11
// Running-indicator dot under the icon. Mirrors the GNOME launcher's
// `.running-indicator` (`app/gnome/src/ui.rs`): a 3pt circular pip,
// `secondaryLabelColor` so it adapts to light/dark mode and reads
// quieter than the app name. The dot is a sibling of the icon in the
// row view — not an arranged subview of the outer stack — so its
// presence doesn't shift the icon's vertical position. The dot view
// is always created and pinned at its full size; only the layer's
// `backgroundColor` toggles between `secondaryLabelColor` and clear,
// so running and not-running rows look pixel-identical above the
// baseline.
private let kRunningDotSize: CGFloat = 3
// Vertical gap between the bottom of the icon (≈ text baseline, see
// `.lastBaseline` alignment in `EntryRowView`) and the top of the dot.
private let kRunningDotTopGap: CGFloat = 2
// Leading/trailing inset for row content AND the search header, so the
// magnifier/icons and the text share one column. Sized so content clears
// the panel's rounded corners and sits inside the rounded selection pill
// (see `RoundedSelectionRowView`).
private let kCellHorizontalPadding: CGFloat = 16
private let kCellSpacing: CGFloat = 8
// SF Symbol point size for the search magnifier. Centered in the same
// `kIconSize`-wide column the list icons use (see `SearchHeaderView`) so
// the glyph lines up with the app icons below.
private let kSearchGlyphSize: CGFloat = 18
// SF Symbol point size for command rows (whose icon is an SF Symbol, not
// a bundle icon). Sized to read like the app icons in the same 24×24 box.
private let kCommandGlyphSize: CGFloat = 16
// Search input font size. Larger than the list rows' default body text
// for a Spotlight-like prompt.
private let kSearchFontSize: CGFloat = 22
// Top/bottom inset for the search header row.
private let kSearchRowVerticalInset: CGFloat = 6
// Rounded selection pill geometry. We draw selection ourselves (see
// `RoundedSelectionRowView`) because the `.inset` table style that draws
// it for free also adds a hidden horizontal content inset, which pushed
// the rows out of line with the search header. `.plain` + custom drawing
// keeps the pill look without that inset.
private let kSelectionHorizontalInset: CGFloat = 8
private let kSelectionVerticalInset: CGFloat = 2
private let kSelectionCornerRadius: CGFloat = 8
// Opacity applied to `selectedMenuItemTextColor` for the *secondary*
// elements of a selected row (category label, command glyph, running
// dot). AppKit has no "selected secondary label" system color, so this
// stands in for the tone difference `secondaryLabelColor` gives an
// unselected row.
private let kSelectedSecondaryAlpha: CGFloat = 0.75

/// How the panel should step out of the way once the user is done with
/// it. The two modes exist because of an activation race, visible as
/// "I picked Safari but the app I came from stayed in front, with Safari
/// second in the Cmd-Tab order":
///
/// `NSApp.hide(nil)` on the *active* app makes macOS activate the
/// next-most-recent app — the one the user was in before summoning
/// LoFi. Both `NSWorkspace.openApplication` and
/// `NSRunningApplication.activate()` activate their target
/// asynchronously via the window server. Hiding right after either one
/// therefore queues two competing activations, and whichever lands last
/// wins. On a loaded machine the target's activation often lands first,
/// so the hide-induced activation of the previous app overwrites it.
///
/// - `handoff`: another app is about to become active. Only hide the
///   panel (`orderOut`) and let the target's activation deactivate LoFi;
///   `hidesOnDeactivate = true` would hide the panel anyway, the explicit
///   `orderOut` just removes it a frame earlier. No `NSApp.hide`, so
///   there is nothing to race against.
/// - `hideApp`: no other app is taking over (Esc, window-action and
///   power commands, a failed launch). Hide the panel AND `NSApp.hide`
///   so macOS returns focus to the previous app and LoFi doesn't linger
///   as an "active app with no windows."
enum DismissMode {
    case handoff
    case hideApp
}

final class AppListController: NSObject, NSTableViewDataSource, NSTableViewDelegate,
    NSTextFieldDelegate
{
    private let entries: EntryList
    /// Optional persistent activation history. When non-nil, every
    /// `launchRow(_:)` records the activation via `bumpMru` before
    /// opening the bundle so the next launch reorders that entry to
    /// the top. Nil means MRU is disabled for this run (store-open
    /// failed in the delegate); the launcher still works, it just
    /// doesn't remember the activation.
    private let mruStore: MruStore?
    /// Macos-side companion data for Window entries, keyed by the
    /// same `CGWindowID` we pushed into Rust. Used at two points:
    /// `launchRow` reads `pid` + `title` to activate the window;
    /// `tableView(_:viewFor:row:)` reads `appName` to render the
    /// Window-row label as `"Title — App"`. See `AppDelegate.windowAux`
    /// for why this lives Swift-side rather than crossing the FFI.
    ///
    /// **Mutable** for the same reason as `commandTarget`: the set of
    /// open windows changes between summons, so `AppDelegate.summonPanel`
    /// replaces it each time via `setWindowAux(_:)`.
    private var windowAux: [UInt64: (pid: pid_t, title: String, appName: String)]
    /// The window-action command target captured at the most recent
    /// summon (frontmost non-LoFi window + its work area + current
    /// frame). `nil` when there is no usable target, in which case
    /// no command rows were pushed and the `"Command"` branch in
    /// `launchRow` is unreachable — it bails safely anyway. Carries
    /// the StandardSize fallback rect that `toggleMaximize` uses
    /// when no previous frame was saved.
    ///
    /// **Mutable** because the daemon refreshes it on every
    /// global-hotkey summon — the previously-frontmost window
    /// changes between summons. `AppDelegate.summonPanel` calls
    /// `setCommandTarget(_:)` after pushing the fresh entries.
    private var commandTarget: WindowCommands.CommandTarget?
    /// Persistent per-window pre-maximize frame store. Held for the
    /// process lifetime so `toggleMaximize`'s save (on maximize) and
    /// take (on un-maximize, possibly in a later run) hit the same backing
    /// store. See `SavedFrameStore`.
    private let savedFrameStore: SavedFrameStore
    /// Called when the user finishes interacting with the panel — either
    /// because they activated an entry (Enter / click) or dismissed it
    /// (Esc). The daemon's `AppDelegate.dismissPanel` hides the panel
    /// and steps LoFi back to background. In the pre-hotkey era this
    /// was `NSApp.terminate(nil)`; now LoFi stays running between
    /// summons.
    ///
    /// The `DismissMode` says whether LoFi should hide itself
    /// (`.hideApp`) or leave activation to another app it just
    /// handed off to (`.handoff`). See `DismissMode` for why the two
    /// must differ.
    private let onDismiss: (DismissMode) -> Void
    private let tableView: NSTableView
    private let scrollView: NSScrollView

    private let searchHeader: SearchHeaderView

    /// The search header row (magnifier + borderless text field) shown
    /// above the list. Exposed so the panel can stack it.
    var searchView: NSView { searchHeader }

    /// The editable field inside `searchView`. Exposed so the panel can
    /// pin it as the initial first responder, and so the controller reads
    /// the typed query from it.
    var searchInput: NSTextField { searchHeader.textField }

    /// The scrolling list view to embed below the search field. A scroll
    /// view wrapping the table so long lists overflow cleanly.
    var listView: NSView { scrollView }

    init(
        entries: EntryList,
        mruStore: MruStore?,
        windowAux: [UInt64: (pid: pid_t, title: String, appName: String)],
        commandTarget: WindowCommands.CommandTarget?,
        savedFrameStore: SavedFrameStore,
        onDismiss: @escaping (DismissMode) -> Void
    ) {
        self.entries = entries
        self.mruStore = mruStore
        self.windowAux = windowAux
        self.commandTarget = commandTarget
        self.savedFrameStore = savedFrameStore
        self.onDismiss = onDismiss

        // Non-zero initial size. NSScrollView does NOT auto-resize its
        // documentView, so without an explicit frame the table sits at
        // 0×0 inside the scroll view and no cells are ever drawn.
        let initialFrame = NSRect(x: 0, y: 0, width: 640, height: 400)
        let table = NSTableView(frame: initialFrame)
        table.headerView = nil
        table.allowsMultipleSelection = false
        table.intercellSpacing = NSSize(width: 0, height: 0)
        table.rowHeight = kRowHeight
        // Transparent table + scroll view so the panel's liquid-glass
        // background shows through the results, not just the search strip.
        table.backgroundColor = .clear
        // `.plain`, not the default `.automatic`/`.inset`, so rows carry no
        // hidden horizontal inset — row content then sits at exactly
        // `kCellHorizontalPadding`, lining up with the search header. The
        // rounded selection the inset style drew for free is reproduced by
        // `RoundedSelectionRowView`.
        table.style = .plain
        table.columnAutoresizingStyle = .uniformColumnAutoresizingStyle
        let column = NSTableColumn(identifier: NSUserInterfaceItemIdentifier("entry"))
        column.resizingMask = .autoresizingMask
        column.width = initialFrame.width
        column.minWidth = 100
        table.addTableColumn(column)

        let scroll = NSScrollView(frame: initialFrame)
        scroll.documentView = table
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.borderType = .noBorder
        scroll.drawsBackground = false
        scroll.autoresizingMask = [.width, .height]

        let header = SearchHeaderView()

        self.tableView = table
        self.scrollView = scroll
        self.searchHeader = header

        super.init()

        header.textField.delegate = self
        table.dataSource = self
        table.delegate = self
        // Single-click on a row launches; double-click would do the
        // same so there's no need to wire `doubleAction` separately.
        table.target = self
        table.action = #selector(rowClicked)
        // Setting dataSource normally triggers a reload, but the table
        // isn't in a window yet at this point, so deferred reload
        // behavior varies. An explicit call here is cheap and removes
        // a class of "blank table" bugs.
        table.reloadData()
        selectFirstRowIfAny()
    }

    // MARK: - NSTableViewDataSource

    func numberOfRows(in tableView: NSTableView) -> Int {
        entries.count
    }

    // MARK: - NSTableViewDelegate

    func tableView(
        _ tableView: NSTableView,
        viewFor tableColumn: NSTableColumn?,
        row: Int
    ) -> NSView? {
        let bareName = entries.name(at: row) ?? ""
        let category = entries.category(at: row) ?? ""
        let iconPath = entries.icon(at: row)
        // Window rows: stitch the owning app's name into the visible
        // label as `Title — App` so that when the user searches by
        // app name (the matcher *does* match on `Window.app_name`),
        // each matched window is identifiable as belonging to that
        // app. Without this the rows read as bare titles ("Hacker
        // News" with category "Window") and the user can't tell from
        // the label which Chrome / Safari / Finder window they're
        // looking at.
        let name: String = {
            guard category == "Window" else { return bareName }
            let id = entries.windowId(at: row)
            guard let aux = windowAux[id], !aux.appName.isEmpty else {
                return bareName
            }
            return "\(bareName) — \(aux.appName)"
        }()
        // Command and PowerCommand rows have no icon path (the Rust core
        // returns null for `get_icon` on either variant), so we render an
        // SF Symbol chosen per kind instead. Every other category keeps
        // using the bundle-path icon. See `commandSymbolName(for:)` and
        // `powerCommandSymbolName(for:)`.
        let symbolName: String? = {
            switch category {
            case "Command":
                return commandSymbolName(for: entries.commandId(at: row) ?? "")
            case "Power":
                return powerCommandSymbolName(for: entries.powerCommandId(at: row) ?? "")
            default:
                return nil
            }
        }()
        // Running-indicator: only Application entries can be "running" on
        // the Rust side (the FFI accessor returns false for every other
        // variant), but we route through the same accessor regardless so
        // the row factory doesn't need to know the variant rules.
        let isRunning = entries.isRunning(at: row)
        return EntryRowView(
            name: name,
            category: category,
            iconPath: iconPath,
            symbolName: symbolName,
            isRunning: isRunning
        )
    }

    /// SF Symbol name for a window-action command row, keyed by the
    /// `CommandKind::as_id` string. Picked to communicate either the
    /// geometry shape (halves / center / inset rectangles) or the action
    /// (minimize / fullscreen). Unknown ids fall back to a generic window
    /// glyph so a future Rust-side kind still renders something rather than
    /// a blank icon column.
    private func commandSymbolName(for id: String) -> String {
        switch id {
        case "center": return "rectangle.center.inset.filled"
        case "center_third": return "rectangle.portrait.center.inset.filled"
        case "center_half": return "rectangle.split.2x1"
        case "center_two_thirds": return "rectangle.split.3x1"
        // Thirds use the dedicated leading/trailing-third glyphs (leading ==
        // left in LoFi's LTR UI). SF Symbols has no "two-thirds" rectangle,
        // so the two-thirds variants reuse the broad half-fill glyph — the
        // row's text label disambiguates them from the plain halves.
        case "left_third": return "rectangle.leadingthird.inset.filled"
        case "left_half": return "rectangle.lefthalf.filled"
        case "left_two_thirds": return "rectangle.lefthalf.filled"
        case "right_third": return "rectangle.trailingthird.inset.filled"
        case "right_half": return "rectangle.righthalf.filled"
        case "right_two_thirds": return "rectangle.righthalf.filled"
        case "standard_size": return "rectangle.inset.filled"
        case "minimize": return "minus.rectangle"
        case "toggle_maximize": return "arrow.up.left.and.arrow.down.right"
        case "toggle_fullscreen": return "arrow.up.left.and.arrow.down.right.rectangle"
        // Move-to-display: directional arrows pointing to a line, the
        // SF Symbol idiom for "send to the next position." Reads
        // alongside the other rectangle-themed glyphs above without
        // being mistaken for half/two-thirds layouts.
        case "next_display": return "arrow.right.to.line"
        case "previous_display": return "arrow.left.to.line"
        default: return "macwindow"
        }
    }

    /// SF Symbol name for a power-command row, keyed by the
    /// `PowerCommandKind::as_id` string. Picked from system-themed glyphs
    /// (lock / sleep / power / restart arrow) so the rows read as
    /// distinct from window-action commands at a glance. Unknown ids fall
    /// back to the generic power glyph.
    private func powerCommandSymbolName(for id: String) -> String {
        switch id {
        case "lock_session": return "lock"
        case "logout": return "rectangle.portrait.and.arrow.right"
        case "suspend": return "moon"
        case "restart": return "arrow.clockwise"
        case "shutdown": return "power"
        default: return "power"
        }
    }

    func tableView(_ tableView: NSTableView, rowViewForRow row: Int) -> NSTableRowView? {
        // Draw selection as a rounded inset pill ourselves; the `.plain`
        // style (chosen to drop the inset style's content offset) would
        // otherwise give a flat full-width highlight. See
        // `RoundedSelectionRowView`.
        RoundedSelectionRowView()
    }

    // MARK: - NSTextFieldDelegate / NSControlTextEditingDelegate

    func controlTextDidChange(_ notification: Notification) {
        // Every keystroke pushes the new query to Rust, then asks the
        // table to redraw. The Rust side recomputes the filter index in
        // `lofi_entries_set_query`; everything downstream (`count`,
        // `name(at:)`, ...) reads through that filter automatically.
        entries.setQuery(searchInput.stringValue)
        tableView.reloadData()
        // After a filter change the previously selected row is almost
        // never the one the user wants; default to the top match.
        selectFirstRowIfAny()
    }

    /// The search field is always first responder, so the four
    /// navigation/activation keys (↓ ↑ ⏎ ⎋) reach the field editor
    /// first. We intercept them here, dispatch to the table or app,
    /// and return `true` to keep the field editor from doing its own
    /// thing (which for ⎋ would be "revert text", and for ⏎ would be
    /// "commit text" — neither is what we want).
    func control(
        _ control: NSControl,
        textView: NSTextView,
        doCommandBy commandSelector: Selector
    ) -> Bool {
        switch commandSelector {
        case #selector(NSResponder.moveDown(_:)):
            moveSelection(by: +1)
            return true
        case #selector(NSResponder.moveUp(_:)):
            moveSelection(by: -1)
            return true
        case #selector(NSResponder.insertNewline(_:)):
            launchRow(tableView.selectedRow)
            return true
        case #selector(NSResponder.cancelOperation(_:)):
            onDismiss(.hideApp)
            return true
        default:
            return false
        }
    }

    /// Update the captured command target. Called by
    /// `AppDelegate.summonPanel` after re-gathering the
    /// frontmost-non-LoFi window on each global-hotkey summon, so
    /// commands like "Center" or "Next display" target the window
    /// the user was just using rather than whichever was front when
    /// the daemon started.
    func setCommandTarget(_ target: WindowCommands.CommandTarget?) {
        self.commandTarget = target
    }

    /// Replace the Window-row companion data. Called by
    /// `AppDelegate.summonPanel` after it has rebuilt the entry list and
    /// before `reset()` reloads the table, so labels and activation always
    /// describe the windows pushed for *this* summon.
    func setWindowAux(_ aux: [UInt64: (pid: pid_t, title: String, appName: String)]) {
        self.windowAux = aux
    }

    /// Re-prepare the list for a fresh summon: empty the search input,
    /// reset the filter on the underlying Rust list, reload the table,
    /// and select row 0 so Enter immediately fires the top match.
    /// Called by `AppDelegate.summonPanel` after the entry list has
    /// been rebuilt.
    func reset() {
        searchInput.stringValue = ""
        _ = entries.setQuery("")
        tableView.reloadData()
        selectFirstRowIfAny()
    }

    // MARK: - Selection + activation

    /// Click handler wired up in `init` via `table.action`. Single
    /// click on a row launches; clicks on empty space leave
    /// `clickedRow == -1` and fall through harmlessly.
    @objc private func rowClicked() {
        launchRow(tableView.clickedRow)
    }

    private func selectFirstRowIfAny() {
        guard entries.count > 0 else { return }
        tableView.selectRowIndexes(IndexSet(integer: 0), byExtendingSelection: false)
        tableView.scrollRowToVisible(0)
    }

    private func moveSelection(by delta: Int) {
        let n = entries.count
        guard n > 0 else { return }
        // Treat "no selection" as one-before-the-first so ↓ goes to
        // row 0 and ↑ does nothing.
        let current = tableView.selectedRow
        let base = current < 0 ? -1 : current
        let next = max(0, min(n - 1, base + delta))
        guard next != current else { return }
        tableView.selectRowIndexes(IndexSet(integer: next), byExtendingSelection: false)
        tableView.scrollRowToVisible(next)
    }

    /// Activate the row at `row` and quit LoFi. Out-of-bounds rows
    /// (incl. the `-1` "no clicked row" sentinel) are silently ignored
    /// — the user's mouse landed somewhere that didn't resolve to an
    /// entry; bailing without any visible response is the right thing.
    ///
    /// Bumps the MRU store *before* dispatching: the bump is a
    /// microsecond local SQLite write; the activation paths
    /// (`NSWorkspace.openApplication`, `WindowActivation.raise`) involve IPC.
    /// If we lose the race we prefer a double-bump (correctly
    /// attributed to "the user tried to activate this") over a
    /// miss-bump.
    ///
    /// Branches on the stable English category label from the FFI:
    ///   - `"Window"` fronts the specific window by its `CGWindowID` through
    ///     the cross-Space spike (`CrossSpaceSpike.focus`), falling back to
    ///     the AX-only `WindowActivation.raise` (pid + title from
    ///     `windowAux` for its AX lookup and title fallback) when the
    ///     spike's private symbols are unavailable.
    ///   - `"Command"` runs a window-action command against the captured
    ///     `commandTarget`: geometry kinds (a non-nil
    ///     `entries.commandGeometry(at:)`) call `WindowControl.move`;
    ///     state-toggle kinds dispatch by command id.
    ///   - every other category (currently only `"Application"`) opens the
    ///     `.app` bundle via LaunchServices.
    ///
    /// Dismissal differs by branch. Window and Application rows hand
    /// activation to another app, so they dismiss with `.handoff` —
    /// the target's activation deactivates LoFi and `hidesOnDeactivate`
    /// drops the panel. Command and Power rows leave no new foreground
    /// app, so they dismiss with `.hideApp` and let `NSApp.hide`
    /// return focus to the app the user came from. See `DismissMode`.
    private func launchRow(_ row: Int) {
        guard row >= 0, row < entries.count else { return }
        if let store = mruStore {
            entries.bumpMru(store: store, at: row)
        }
        let category = entries.category(at: row)
        if category == "Window" {
            let id = entries.windowId(at: row)
            var raised = false
            if let aux = windowAux[id] {
                // SPIKE: front the window through the private SkyLight
                // sequence, which is what can follow it to another Space or
                // display. `focus` returns nil only when those symbols are
                // missing, and then the AX-only raise is still better than
                // doing nothing for a window on the current Space.
                raised =
                    CrossSpaceSpike.focus(windowId: CGWindowID(id), pid: aux.pid)
                    ?? WindowActivation.raise(
                        pid: aux.pid,
                        windowId: CGWindowID(id),
                        title: aux.title
                    )
            }
            onDismiss(raised ? .handoff : .hideApp)
        } else if category == "Command" {
            runCommand(row)
            onDismiss(.hideApp)
        } else if category == "Power" {
            if let id = entries.powerCommandId(at: row) {
                _ = PowerCommands.activate(id: id)
            }
            onDismiss(.hideApp)
        } else {
            // `entries.icon(at:)` returns the bundle path on macOS —
            // see the `DiscoveredApp.bundlePath` comment in
            // `AppDiscovery.swift` for why the icon field carries the
            // path identifier.
            guard let path = entries.icon(at: row) else { return }
            // Launch via `openApplication(at:configuration:)`, not the
            // deprecated `open(_:)`. Passing an `.app` URL to `open(_:)` routes
            // it through the *document-open* path, which makes macOS stamp an
            // access-grant xattr (`com.apple.macl`) onto the target bundle to
            // record the grant. For apps under `/Applications` that write is
            // gated by App Management (`kTCCServiceSystemPolicyAppBundles`),
            // which LoFi — ad-hoc signed, no entitlement — doesn't hold, so it
            // was denied and macOS posted "LoFi was prevented from modifying
            // apps on your Mac" on the first launch after each rebuild (the
            // rebuild changes the cdhash that keys the one-shot TCC
            // notification). `openApplication` uses launch semantics and
            // writes nothing to the target bundle.
            //
            // The launch is async and Launch Services activates the
            // target for us (`OpenConfiguration.activates` defaults to
            // true). We hide the panel right away but deliberately do
            // NOT `NSApp.hide` here — see `DismissMode.handoff`. The
            // completion handler only matters on failure: if the launch
            // errors, nothing is going to take activation from LoFi, so
            // we fall back to the full hide to get out of the way.
            let onDismiss = self.onDismiss
            onDismiss(.handoff)
            NSWorkspace.shared.openApplication(
                at: URL(fileURLWithPath: path),
                configuration: NSWorkspace.OpenConfiguration()
            ) { _, error in
                guard error != nil else { return }
                DispatchQueue.main.async { onDismiss(.hideApp) }
            }
        }
    }

    /// Run the window-action command at `row` against `commandTarget`.
    /// Bails (no-op) when the command id can't be read or there is no
    /// target — both impossible in practice once a command row exists, but
    /// the launcher quits regardless via `launchRow`.
    ///
    /// Geometry kinds (`entries.commandGeometry(at:gaps:)` returns a rect)
    /// call `WindowControl.move` with the precomputed top-left-global rect
    /// from Rust's `compute_geometry_with_gaps`, the target's `gaps`
    /// applied. State-toggle kinds (nil geometry) dispatch by id: minimize
    /// / toggle fullscreen / toggle maximize / next display / previous
    /// display. Toggle maximize is the one state kind the gap reaches: it
    /// fills `target.gappedWorkArea` (all four edges inset) rather than the
    /// raw work area.
    private func runCommand(_ row: Int) {
        guard let commandId = entries.commandId(at: row),
            let target = commandTarget
        else {
            return
        }
        if let geo = entries.commandGeometry(at: row, gaps: target.gaps) {
            _ = WindowControl.move(
                pid: target.pid,
                title: target.title,
                windowId: target.windowId,
                x: geo.x,
                y: geo.y,
                width: geo.w,
                height: geo.h
            )
            return
        }
        switch commandId {
        case "minimize":
            _ = WindowControl.minimize(
                pid: target.pid,
                title: target.title,
                windowId: target.windowId
            )
        case "toggle_fullscreen":
            _ = WindowControl.toggleFullscreen(
                pid: target.pid,
                title: target.title,
                windowId: target.windowId
            )
        case "toggle_maximize":
            _ = WindowControl.toggleMaximize(
                pid: target.pid,
                title: target.title,
                windowId: target.windowId,
                workArea: target.gappedWorkArea,
                fallbackRect: target.standardRect,
                store: savedFrameStore
            )
        case "next_display":
            _ = WindowControl.moveToDisplay(
                pid: target.pid,
                title: target.title,
                windowId: target.windowId,
                direction: +1
            )
        case "previous_display":
            _ = WindowControl.moveToDisplay(
                pid: target.pid,
                title: target.title,
                windowId: target.windowId,
                direction: -1
            )
        default:
            // An unrecognized state-toggle id (a Rust-side kind we don't
            // know how to dispatch yet). Do nothing rather than guess.
            break
        }
    }
}

/// Single row view: `[icon + dot below] name <flexible spacer> [category]`.
///
/// The layout splits into two horizontally-positioned pieces:
///
///   - `iconColumn` — vertical `NSStackView` containing the icon image
///     and a fixed-size running-indicator dot below it. The column has
///     a stable 29pt height (24pt icon + 2pt gap + 3pt dot) regardless
///     of whether the dot is painted, so command and non-running
///     application rows have icons in the same vertical position as
///     running application rows. The column is centered vertically
///     against the row's `centerYAnchor`, which is what gives the
///     ~7.5pt of padding above the icon and below the dot in the 44pt
///     row (before `kIconColumnVerticalOffset` nudges the column down).
///
///   - `textStack` — horizontal `NSStackView` of `[nameField,
///     categoryField]`. Its vertical center is pinned to the **icon's**
///     center, not the row's, so the text reads as visually aligned
///     with the icon (centered on the same y) rather than offset down
///     toward the row's vertical center. Without this pin the text
///     would float ~3pt below the icon center because the icon column
///     sits in the upper half of the row to make room for the dot.
///
/// Mirrors the GNOME launcher's icon-with-running-indicator design in
/// `app/gnome/src/ui.rs`. The cross-platform difference: GTK accepts
/// the icon-text vertical offset that block-centering produces; the
/// macOS version pins the text to the icon center to keep them
/// visually aligned.
private final class EntryRowView: NSView {
    private let imageView: NSImageView
    private let nameField: NSTextField
    private let categoryField: NSTextField
    private let runningDot: RunningDotView
    /// True for command rows, whose icon is a template SF Symbol. Those
    /// are tinted like the dimmed category labels and the search
    /// magnifier so command rows read as actions rather than launchable
    /// apps. A real app icon is never tinted — it has to keep its own
    /// colors, selected or not.
    private let tintsIcon: Bool

    /// Pushed down by `RoundedSelectionRowView` whenever the row's
    /// selection changes. The selection pill is filled with the
    /// emphasized accent color (see `drawSelection(in:)`), and
    /// `labelColor` is near-black in light mode — unreadable on that
    /// fill — so the row's foreground colors have to flip with it, the
    /// way `NSTableCellView` would do automatically for a standard cell
    /// view.
    var isRowSelected: Bool = false {
        didSet {
            guard isRowSelected != oldValue else { return }
            applyForegroundColors()
        }
    }

    /// `iconPath` (the app/window bundle path) takes precedence: if set,
    /// the icon is resolved via `IconCache.shared.icon(forFile:)` — a
    /// process-lifetime memo over `NSWorkspace.shared.icon(forFile:)`.
    /// `symbolName` is the SF Symbol fallback for command rows, which have
    /// no bundle icon — rendered as a template glyph tinted like the dimmed
    /// category labels. Both nil ⇒ an empty (but still 24×24) icon box so
    /// the name column stays aligned with the other rows.
    ///
    /// `isRunning` paints the running-indicator dot below the icon. Only
    /// Application entries can be running on the Rust side; the row
    /// factory passes `false` for every other category, but the view
    /// doesn't enforce that — it just paints the dot when asked.
    init(
        name: String,
        category: String,
        iconPath: String?,
        symbolName: String?,
        isRunning: Bool
    ) {
        imageView = NSImageView()
        nameField = NSTextField(labelWithString: name)
        categoryField = NSTextField(labelWithString: category)
        runningDot = RunningDotView()
        tintsIcon = iconPath == nil && symbolName != nil
        super.init(frame: .zero)

        imageView.imageScaling = .scaleProportionallyDown
        if let path = iconPath {
            imageView.image = IconCache.shared.icon(forFile: path)
        } else if let symbolName = symbolName {
            imageView.image = NSImage(
                systemSymbolName: symbolName,
                accessibilityDescription: nil
            )
            imageView.symbolConfiguration = NSImage.SymbolConfiguration(
                pointSize: kCommandGlyphSize,
                weight: .regular
            )
        }
        imageView.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            imageView.widthAnchor.constraint(equalToConstant: kIconSize),
            imageView.heightAnchor.constraint(equalToConstant: kIconSize),
        ])

        nameField.isBezeled = false
        nameField.drawsBackground = false
        nameField.isEditable = false
        nameField.isSelectable = false
        nameField.lineBreakMode = .byTruncatingTail
        nameField.translatesAutoresizingMaskIntoConstraints = false
        // Let the name field absorb any extra horizontal space so the
        // category sits flush against the trailing edge.
        nameField.setContentHuggingPriority(.defaultLow, for: .horizontal)
        nameField.setContentCompressionResistancePriority(
            .defaultLow,
            for: .horizontal
        )

        categoryField.isBezeled = false
        categoryField.drawsBackground = false
        categoryField.isEditable = false
        categoryField.isSelectable = false
        categoryField.font = NSFont.systemFont(ofSize: kCategoryFontSize)
        categoryField.alignment = .right
        categoryField.translatesAutoresizingMaskIntoConstraints = false
        categoryField.setContentHuggingPriority(.required, for: .horizontal)
        categoryField.setContentCompressionResistancePriority(
            .required,
            for: .horizontal
        )

        // Running-indicator dot — fixed 3x3, always part of the icon column
        // so command and non-running rows have the same icon position.
        runningDot.isOn = isRunning
        runningDot.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            runningDot.widthAnchor.constraint(equalToConstant: kRunningDotSize),
            runningDot.heightAnchor.constraint(equalToConstant: kRunningDotSize),
        ])

        // Vertical icon column: imageView on top, runningDot 2pt below.
        // Width is locked to the icon size so the column is a fixed-width
        // slot (the dot would otherwise have its 3pt width stretched).
        let iconColumn = NSStackView(views: [imageView, runningDot])
        iconColumn.orientation = .vertical
        iconColumn.alignment = .centerX
        iconColumn.spacing = kRunningDotTopGap
        iconColumn.translatesAutoresizingMaskIntoConstraints = false

        // Horizontal text stack: name + flexible space + category.
        let textStack = NSStackView(views: [nameField, categoryField])
        textStack.orientation = .horizontal
        textStack.alignment = .centerY
        textStack.distribution = .fill
        textStack.spacing = kCellSpacing
        textStack.translatesAutoresizingMaskIntoConstraints = false

        addSubview(iconColumn)
        addSubview(textStack)

        NSLayoutConstraint.activate([
            // iconColumn: leading position, centered vertically in the row
            // with a small downward nudge so the text (which follows the
            // icon's centerY below) reads close to the row's visual center
            // instead of floating into the upper half.
            iconColumn.leadingAnchor.constraint(
                equalTo: leadingAnchor,
                constant: kCellHorizontalPadding
            ),
            iconColumn.centerYAnchor.constraint(
                equalTo: centerYAnchor,
                constant: kIconColumnVerticalOffset
            ),
            iconColumn.widthAnchor.constraint(equalToConstant: kIconSize),

            // textStack: starts after the icon column, fills to trailing,
            // and is vertically aligned to the imageView's center (not the
            // row's). The icon column sits in the upper portion of the row
            // (because the dot occupies the lower portion), so pinning the
            // text to the row center would put it visibly below the icon.
            textStack.leadingAnchor.constraint(
                equalTo: iconColumn.trailingAnchor,
                constant: kCellSpacing
            ),
            textStack.trailingAnchor.constraint(
                equalTo: trailingAnchor,
                constant: -kCellHorizontalPadding
            ),
            textStack.centerYAnchor.constraint(equalTo: imageView.centerYAnchor),
        ])

        applyForegroundColors()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("EntryRowView is not loadable from a NIB / coder")
    }

    /// Single place that decides the row's foreground colors, so the
    /// selected and unselected looks can't drift apart. Selected rows use
    /// `selectedMenuItemTextColor` — the text color macOS pairs with the
    /// menu-item accent fill the selection pill is drawn in — because the
    /// normal `labelColor` is near-black in light mode and disappears on
    /// that fill. The command glyph, category label, and running dot are
    /// dimmed by `kSelectedSecondaryAlpha` to keep the hierarchy
    /// `secondaryLabelColor` gives them when the row isn't selected.
    private func applyForegroundColors() {
        let primary: NSColor = isRowSelected ? .selectedMenuItemTextColor : .labelColor
        let secondary: NSColor =
            isRowSelected
            ? resolvedColor(.selectedMenuItemTextColor, alpha: kSelectedSecondaryAlpha)
            : .secondaryLabelColor

        nameField.textColor = primary
        categoryField.textColor = secondary
        runningDot.tint = secondary
        if tintsIcon {
            imageView.contentTintColor = secondary
        }
    }
}

/// Resolves a (possibly appearance-dynamic) system color to a concrete
/// sRGB value with an explicit alpha. `NSColor.withAlphaComponent` is
/// documented to return the receiver unchanged for colors whose color
/// space has no alpha component — which includes the catalog-backed
/// system colors — so alpha has to be applied to a resolved value to be
/// dependable. Call it while the target view's appearance is current
/// (inside a draw, or for a color like `selectedMenuItemTextColor` that
/// is the same tone in light and dark) so the resolution is correct.
private func resolvedColor(_ color: NSColor, alpha: CGFloat) -> NSColor {
    guard let srgb = color.usingColorSpace(.sRGB) else { return color }
    return NSColor(
        srgbRed: srgb.redComponent,
        green: srgb.greenComponent,
        blue: srgb.blueComponent,
        alpha: alpha
    )
}

/// Small layer-backed circle drawn below the row icon to indicate the
/// application is currently running. Always part of the layout at its
/// full 6×6 size so row heights don't shift between running and
/// not-running entries; only the layer's `backgroundColor` toggles
/// between `tint` (on) and clear (off). `tint` is set by the owning
/// `EntryRowView` so the dot dims with the category label and follows
/// the row in and out of selection.
///
/// `updateLayer()` is the right hook for the color toggle: it runs in
/// a context where the view's `effectiveAppearance` has been resolved,
/// so `NSColor.secondaryLabelColor.cgColor` returns the correct concrete
/// value for the current light/dark mode. `viewDidChangeEffectiveAppearance`
/// re-marks the layer dirty so a runtime appearance flip (e.g. user toggles
/// Dark Mode while the panel is up) repaints the dot in the new tone.
private final class RunningDotView: NSView {
    var isOn: Bool = false {
        didSet {
            if isOn != oldValue {
                needsDisplay = true
            }
        }
    }

    /// On-state color. Owned by `EntryRowView.applyForegroundColors()`
    /// (`secondaryLabelColor` normally, a dimmed
    /// `selectedMenuItemTextColor` while the row is selected).
    var tint: NSColor = .secondaryLabelColor {
        didSet {
            needsDisplay = true
        }
    }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.cornerRadius = kRunningDotSize / 2
        // `masksToBounds = true` is unnecessary for a solid-color circle
        // (no sublayers to clip) but keeps the corner-radius round when
        // the layer's bounds change at constraint-resolution time.
        layer?.masksToBounds = true
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("RunningDotView is not loadable from a NIB / coder")
    }

    override var wantsUpdateLayer: Bool { true }

    override func updateLayer() {
        // `tint.cgColor` resolves against the current effective
        // appearance. AppKit calls `updateLayer` after appearance
        // changes (we re-trigger it from
        // `viewDidChangeEffectiveAppearance`), so the on-state color
        // tracks light/dark mode automatically.
        if isOn {
            layer?.backgroundColor = tint.cgColor
        } else {
            layer?.backgroundColor = nil
        }
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        needsDisplay = true
    }
}

/// The search input, rendered as a list-style header row: a magnifier in
/// the same icon column the list rows use, then a borderless text field
/// where the row name labels begin.
///
/// Why not `NSSearchField`: its cell positions the magnifier and text via
/// `searchButtonRect`/`searchTextRect`, but stripping the bezel (which we
/// need for the borderless look) makes the cell fall back to plain
/// text-field drawing and ignore those rects — the glyph and text then
/// collide at the left edge. Composing the row from the same
/// `[icon] text` stack as `EntryRowView` (identical insets and spacing)
/// is what guarantees the magnifier and typed text line up with the app
/// icons and names below.
private final class SearchHeaderView: NSView {
    let textField: NSTextField

    init() {
        let magnifier = NSImageView()
        magnifier.image = NSImage(
            systemSymbolName: "magnifyingglass",
            accessibilityDescription: "Search"
        )
        magnifier.symbolConfiguration = NSImage.SymbolConfiguration(
            pointSize: kSearchGlyphSize,
            weight: .regular
        )
        // Template SF Symbol; tint it like the dimmed category labels.
        magnifier.contentTintColor = .secondaryLabelColor
        magnifier.imageScaling = .scaleProportionallyDown
        magnifier.translatesAutoresizingMaskIntoConstraints = false
        // Same 24×24 box as the list icons so the glyph shares their column.
        NSLayoutConstraint.activate([
            magnifier.widthAnchor.constraint(equalToConstant: kIconSize),
            magnifier.heightAnchor.constraint(equalToConstant: kIconSize),
        ])

        let field = NSTextField()
        field.placeholderString = "Search"
        // Borderless: no bezel, border, background, or focus ring so the
        // field reads as plain text on the panel's glass.
        field.isBezeled = false
        field.isBordered = false
        field.drawsBackground = false
        field.focusRingType = .none
        field.font = NSFont.systemFont(ofSize: kSearchFontSize)
        field.usesSingleLineMode = true
        field.lineBreakMode = .byTruncatingTail
        field.cell?.isScrollable = true
        field.translatesAutoresizingMaskIntoConstraints = false
        // Let the field absorb the horizontal slack like the row name field.
        field.setContentHuggingPriority(.defaultLow, for: .horizontal)
        field.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        self.textField = field

        super.init(frame: .zero)

        let stack = NSStackView(views: [magnifier, field])
        stack.orientation = .horizontal
        stack.alignment = .centerY
        stack.distribution = .fill
        stack.spacing = kCellSpacing
        // Identical to EntryRowView's insets so the columns line up.
        stack.edgeInsets = NSEdgeInsets(
            top: kSearchRowVerticalInset,
            left: kCellHorizontalPadding,
            bottom: kSearchRowVerticalInset,
            right: kCellHorizontalPadding
        )
        stack.translatesAutoresizingMaskIntoConstraints = false
        addSubview(stack)
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: trailingAnchor),
            stack.topAnchor.constraint(equalTo: topAnchor),
            stack.bottomAnchor.constraint(equalTo: bottomAnchor),
        ])
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("SearchHeaderView is not loadable from a NIB / coder")
    }
}

/// Draws the row's selection as a rounded, inset pill — the look the
/// `.inset` table style gives for free, reimplemented so the table can
/// run in `.plain` style instead. `.plain` is what removes that style's
/// hidden horizontal content inset, which had pushed the row icons/text
/// to the right of the search header and broke their alignment.
private final class RoundedSelectionRowView: NSTableRowView {
    override var isSelected: Bool {
        didSet {
            guard isSelected != oldValue else { return }
            propagateSelection()
        }
    }

    /// The cell views are plain `NSView`s (`EntryRowView`), not
    /// `NSTableCellView`s, so AppKit's automatic `backgroundStyle`
    /// hand-off never reaches them — the row view has to push the state
    /// down itself. This hook covers the ordering where the table sets
    /// `isSelected` *before* it installs the cell view for the row (row 0
    /// is selected on every reload, see `selectFirstRowIfAny`), which the
    /// `isSelected` observer alone would miss.
    override func didAddSubview(_ subview: NSView) {
        super.didAddSubview(subview)
        (subview as? EntryRowView)?.isRowSelected = isSelected
    }

    private func propagateSelection() {
        for case let cell as EntryRowView in subviews {
            cell.isRowSelected = isSelected
        }
    }

    override func drawSelection(in dirtyRect: NSRect) {
        guard isSelected else { return }
        let rect = bounds.insetBy(
            dx: kSelectionHorizontalInset,
            dy: kSelectionVerticalInset
        )
        let path = NSBezierPath(
            roundedRect: rect,
            xRadius: kSelectionCornerRadius,
            yRadius: kSelectionCornerRadius
        )
        // Use the emphasized "selected content" color — the accent fill
        // macOS paints behind a selected menu item (and the one Spotlight
        // uses for its highlighted result), not the dimmed
        // `unemphasizedSelectedContentBackgroundColor` AppKit would pick
        // on its own. The table is never first responder (the search
        // field keeps focus), so the automatic choice would always be the
        // dim gray variant, which disappears against a busy wallpaper
        // showing through the panel's glass.
        //
        // Force alpha to 1: the pill sits on a translucent glass/vibrant
        // backdrop, so any transparency in the fill lets the desktop bleed
        // through and undoes the contrast we just bought. Resolving here,
        // inside `drawSelection`, means `NSAppearance.current` is the
        // row's effective appearance, so the accent stays correct in both
        // light and dark mode.
        resolvedColor(.selectedContentBackgroundColor, alpha: 1).setFill()
        path.fill()
    }
}
