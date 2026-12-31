# app/core

The platform-agnostic shared crate (`lofi-core`). Defines the cross-platform data model that every platform implementation populates and the UI consumes.

## Why this crate exists

LoFi runs on Linux (Rust + GTK4, under either GNOME or Niri — see `app/linux/README.md`) and macOS (Swift + AppKit on top of a Rust core exposed via a C ABI; see `app/macos/README.md`). The platforms share nothing at the windowing-system level, but they do share the *shape* of the things a launcher cares about: applications, windows, workspaces, commands.

`core` holds those shared types and nothing else. Keeping it free of platform dependencies is the whole point:

- A macOS build of `core` must compile without pulling in `gtk`, `gio`, or any Linux-only crate. Otherwise the C-ABI surface for the Swift side either breaks or has to be `cfg`-forked.
- Conversely, a Linux build must not need anything from `objc2` or the Apple frameworks.

If a type or function needs a platform crate to exist, it does not belong here. It belongs in `app/linux/` or `app/macos/`.

The GNOME/Niri split is *not* a platform boundary in this sense — both are Linux desktops served by the one `app/linux` crate and differ only in which `backend` implementation it selects at run time. What that split does reach into `core` for is `CommandKind`: the two desktops disagree about what a window action is, so the enum carries both vocabularies and each backend emits the subset it can perform. See the `CommandKind` section below.

## What belongs here

- Data types that describe items the launcher can show or act on, independent of how they were gathered.
- Pure logic that operates on those types (matching, ranking, configuration parsing) once it materializes.

## What does not belong here

- Gatherers. Parsing `.desktop` files, calling a Shell extension over D-Bus, reading Niri's IPC socket, walking `/Applications` — all of that is platform-specific and lives in the platform crate. `core` defines the destination type; platforms produce values of it.
- UI code.
- Anything that touches a window system, D-Bus, AppKit, or a specific filesystem layout.

## Current contents

### `Application`

A struct with five fields:

- `name` — the human-readable display string (e.g. `"Firefox"`).
- `desktop_id` — the stable identifier used to launch the app or refer to it across runs (e.g. `"firefox.desktop"`). **Invariant**: always ends in `.desktop`. The platform gatherer is responsible for normalizing this — see `app/linux/src/apps.rs`.
- `icon` — `Option<String>` carrying an icon **identifier**, not bytes. Typically a freedesktop themed-icon name like `"firefox"`, or, less commonly, an absolute filesystem path when the `.desktop` file's `Icon=` line points at a literal file. `None` means the `.desktop` file had no usable `Icon=` line.
- `recent_window_id` — `Option<u64>`. **Runtime-only state**: not persisted, not part of `EntryRef`, and not produced by `apps::gather_applications`. The Linux platform layer (`lofi-linux::main`) sets this after gathering windows, populating it with the most-recently-focused window id for apps that have at least one open window. `launch::activate` uses it to focus the existing window instead of launching a fresh instance. **Always `None` on macOS**: the macOS activation path is `NSWorkspace.openApplication(...)`, which finds an existing window itself (Dock-icon-click semantics), so plumbing a real `CGWindowID` through the FFI would be dead weight.
- `is_running` — `bool`. **Runtime-only state**: not persisted, not part of `EntryRef`. Drives the running-indicator dot in the UI. Logically the boolean projection of `recent_window_id.is_some()`, and the Linux platform layer keeps the two in sync (`lofi-linux::main` sets them together). The field is split out so the macOS platform layer can signal "running" without paying the bookkeeping cost of tracking a window id it would never use — `lofi_entries_push_application` takes `is_running` as its own boolean argument, and the Rust core leaves `recent_window_id = None` on the macOS path. The UI reads `is_running` directly (not `recent_window_id.is_some()`) for cross-platform parity.

The identifier-not-bytes choice is deliberate: rendering happens in the UI layer where the icon theme, scale factor, and target pixel size are all known. Resolving icons here would force eager I/O at gather time and lock in answers that go stale the moment the user switches themes or moves a window between monitors with different scales.

`recent_window_id` is deliberately not on `EntryRef`. The reference is the persistence handle for a launcher item, and a window id from the current shell session has no meaning after a shell restart (see `Window::id` below). Recency is recomputed from a fresh `gather_windows` on every launcher invocation, so there's nothing to persist.

### `Window`

A struct describing an open window. Six fields:

- `id` — `u64`, the compositor's window id (Mutter's on GNOME, Niri's on Niri, a `CGWindowID` from WindowServer on macOS). Session-stable but not persistent: window ids do not survive a compositor restart, so they are appropriate as the payload of `EntryRef::Window` only for the lifetime of a session.
- `title` — `String`, the window title as reported by the compositor. May be empty.
- `app_name` — `Option<String>`, the human-readable name of the owning application (e.g. `"Firefox"`).
- `icon` — `Option<String>`, an icon **identifier** in the same shape as `Application::icon` (a freedesktop themed-icon name, or occasionally an absolute path). The identifier-not-bytes rationale from `Application` applies unchanged.
- `workspace` — `i32`, the 0-based index of the window's workspace within the platform layer's own workspace list. **A negative value means "no single current workspace"** — on GNOME that is a sticky / on-all-workspaces window (the convention the extension uses on the wire); on Niri it is a window whose workspace the backend could not place in its table. `build_workspace_commands` treats both the same way: absolute moves are still offered, relative prev/next ones are not.
- `app_desktop_id` — `Option<String>`, the canonical `.desktop`-suffixed id of the owning application as resolved by the platform layer. On GNOME that resolution is the shell's (`Shell.WindowTracker.get_window_app(win).get_id()`); on Niri there is no window tracker, so the backend resolves the Wayland `app_id` against the installed desktop entries itself (see `app/linux/src/backend/niri/appid.rs`). The platform layer uses this to build the app-to-most-recent-window map that drives `Application::recent_window_id`; it is *not* used by the matcher (the haystack still keys off `app_name`/`title`). `None` when the resolution failed — a system surface or override-redirect child on GNOME, an `app_id` matching no installed desktop entry on Niri.

`app_name`, `icon`, and `app_desktop_id` are all `Option` because neither desktop can always name the application behind a window. On GNOME the extension emits empty strings when `Shell.WindowTracker` cannot resolve an owning app (typically system surfaces and override-redirect windows), and the D-Bus client coerces them to `None`; on Niri the resolver simply returns `None` for an unrecognised `app_id`. Either way consumers see only fully-populated values or `None` — never `Some("")`.

### `Workspace`

A struct describing a workspace surfaced by the platform layer. Two fields:

- `index` — `i32`, a 0-based index that is dense over the gathered workspace list. On GNOME it is Mutter's own workspace index; on Niri it is the backend's *positional* index into its sorted workspace table, because Niri's own workspace ids are not durable enough to key on (it destroys and recreates the trailing empty workspace on each output as focus moves away). Either way it is **session-stable** in the sense that it identifies the same workspace for the duration of a session, but **not durable**: the index of a given workspace can shift when the user adds or removes workspaces above it. This is the same trade-off `Window::id` has — `EntryRef::Workspace(index)` is the MRU key, and a stale row matching a different-but-same-index workspace is acceptable dead weight rather than a correctness problem. The user only ever sees MRU as ordering, never as identity.
- `name` — `String`, the human-readable workspace label. The GNOME extension hardcodes `"Workspace N"` (1-based), and a custom naming extension that overrides Mutter's workspace names flows its label through here verbatim; the Niri backend uses the workspace's own name when it has one and `"Workspace N"` built from Niri's per-output `idx` otherwise. Note the label's number is **not** derived from `index`: on a multi-output Niri session the two diverge, and the number the user's own keybinds use is the one worth showing. This is also the entire matcher haystack for `Entry::Workspace` (see the matcher section below) — typing `"2"`, `"work"`, or `"workspace 2"` all match the default-labelled second workspace.

There is deliberately no `icon` field. Workspaces don't have per-instance icons — neither desktop emits one and there's nothing visual to vary on. `Entry::icon()` returns `Some("view-grid-symbolic")` for the `Workspace` arm as a hardcoded `&'static str` constant; threading an always-`Some` field through the gatherer would be pure ceremony.

The GNOME extension's wire dict also carries `active` and `n_windows`, and Niri's `Workspaces` response carries several more fields again; both are dropped on decode (zvariant's dict decoder and serde alike ignore keys not declared on the target struct). Adding any of them back later is a one-line change in the platform layer; we drop them today because nothing in `core` or the UI uses them yet.

### `Command`

A struct representing a launcher entry that runs a window action (center, half-width tile, minimize, toggle fullscreen, etc.). Four fields:

- `kind` — `CommandKind`, the discriminant. See the `CommandKind` subsection below for the variant list and accessor methods.
- `target_window_id` — `u64`, the compositor id of the window the command acts on. Captured at **gather time** (the previously-focused user window — the first non-LoFi entry of the MRU-ordered window list) so the command runs on the right window regardless of focus state at activation time. On GNOME, by the time the user presses Enter LoFi itself is the focused window, so reading `display.focus_window` in the extension would target the launcher; capturing the id up front sidesteps the race. On Niri the launcher is a layer surface rather than a toplevel, so it never becomes the focused *window* — but no window reports `is_focused` while it holds keyboard focus either, so an at-activation read would be no better there.
- `work_area` — `WorkArea`, the work area of the monitor that owns the target window. Also captured at gather time (GNOME: the extension's `GetWindowWorkArea(id)`; Niri: the logical rectangle of the target's output). Storing it on the struct (rather than re-reading at activation) makes the activation path race-free and lets `compute_geometry` stay a pure function. **Not read at all on the Niri path** — every command that backend emits is a proportion or a state change — but it is filled with a real value anyway rather than a placeholder.
- `current_frame` — `(i32, i32, i32, i32)`, the target window's `(x, y, width, height)` frame at gather time. Captured via the extension's `GetWindowFrame(id)`. Only `CommandKind::Center` reads it (Center keeps the current size and recenters); the other geometry commands compute purely from the work area. It's still captured unconditionally because the platform layer doesn't branch on kind — one `gather_commands` call builds every `Command` entry with the same target / work area / frame. **Zeroed on the Niri path**: Niri reports a tiled window's on-screen position only while it is inside the visible scroll region, so any value there would be right sometimes and silently wrong the rest of the time — and no Niri command reads it.

`Command` is the only entry kind that has different runtime data per launcher invocation. `Window` has a stable id for the lifetime of a session; `Application` has a stable `desktop_id` across sessions; `Workspace` has a stable index for the session — but `Command` captures fresh target state every gather, because the "previously-focused user window" answer changes every time the launcher opens.

### `WorkArea`

A struct with four `i32` fields — `x`, `y`, `width`, `height` — describing the work area of a monitor (the monitor rectangle minus panel/dock struts). Used as the bounding box for every geometry command. The platform layer bakes it into every `Command` at gather time, so `compute_geometry` is a pure function over `(CommandKind, &WorkArea, current_frame)` with no D-Bus dependency. On GNOME it comes from the extension's `GetWindowWorkArea(id)` and really is struts-subtracted; on Niri it is the whole logical output, because Niri exposes a bar's reserved space nowhere in its IPC. That difference is harmless only because no Niri command reads the value.

### `CommandKind`

An enum naming every window-action command any platform can surface. It is a **union, not a menu**: no single platform emits all of them. Each platform layer declares its own `ALL_KINDS` subset, and a kind absent from that list simply never becomes a row.

That union shape is the deliberate call. The alternative — a per-platform enum, or a `#[cfg]`-forked one — would fork `compute_geometry`, `as_id`/`from_id`, and the FFI id table three ways for a type whose whole job is to be the shared vocabulary. Keeping one enum also means every match on it is exhaustive, so adding a kind for one platform forces the others to state, in code, what they do with it.

**Geometry kinds** — a rectangle inside the work area, computed by `compute_geometry`. Surfaced by GNOME and macOS; meaningless under a scrolling tiler, so Niri emits none of them.

- `Center` — keep size, recenter in work area.
- `CenterThird` — width/3 × full height, centered.
- `CenterHalf` — width/2 × full height, centered.
- `CenterTwoThirds` — width*2/3 × full height, centered.
- `LeftThird` — width/3 × full height, flush left.
- `LeftHalf` — width/2 × full height, flush left.
- `LeftTwoThirds` — width*2/3 × full height, flush left.
- `RightThird` — width/3 × full height, flush right.
- `RightHalf` — width/2 × full height, flush right.
- `RightTwoThirds` — width*2/3 × full height, flush right.
- `StandardSize` — width*2/3 × height*2/3, centered.
- `Maximize` — the whole work area. macOS only, where it replaces `ToggleMaximize`: macOS has no maximized *state*, only windows whose frame happens to equal the work area, so a toggle had to guess the state from geometry and a wrong guess shrank a window the user asked to maximize. A one-way resize cannot guess wrong, and being a plain rectangle it belongs here rather than with the state toggles. See gotcha 19 in `app/macos/README.md`.

**State toggles** — no geometry; `compute_geometry` returns `None` and the platform dispatches directly.

- `Minimize` — GNOME and macOS only. Niri has no minimized state at all: there is nowhere for a window to go.
- `ToggleMaximize` — GNOME and Niri, whose compositors own a real maximized state (macOS uses the `Maximize` geometry kind above instead). On Niri this is `MaximizeWindowToEdges`, the maximize a window itself can request, *not* the full-width column below.
- `ToggleFullscreen` — all three.

**Scrolling-tiler kinds** — Niri only. Under a scrolling tiler a window's position is a consequence of its place in the scroll order and its height is the column's, so width is the only free parameter; these five express what is left. `compute_geometry` returns `None` for all of them (a proportion isn't a rectangle, and any position it invented would be overruled by the layout).

- `WidthThird`, `WidthHalf`, `WidthTwoThirds` — set the target's column to that proportion of the working area. These are what `LeftThird`/`CenterThird`/`RightThird` collapse to once position stops being a free parameter.
- `MaximizeColumn` — the same preset at 100%. Niri's own documentation defines its `maximize-column` action as equivalent to a column width of 100%, which is why LoFi sends the by-id `SetWindowWidth` rather than the focused-window-only `MaximizeColumn` action.
- `ExpandColumn` — widen the column into space no other fully-visible column is using. No fixed proportion, so it can't be one of the presets.
- `ToggleFloating` — move the window between the tiling and floating layouts. GNOME and macOS have no tiling layout to leave.
- `Close` — close the target window.

**Multi-display kinds** — `NextDisplay` / `PreviousDisplay`, macOS only. See the macOS README.

`CommandKind` is `Copy + Hash + Serialize + Deserialize` with `#[serde(rename_all = "snake_case")]`. Four accessor methods:

- `as_id(&self) -> &'static str` — stable snake_case identifier (`"center"`, `"center_half"`, ...). Used as the payload of `EntryRef::Command(String)` and therefore the persistent MRU key, so it must remain backwards-compatible across releases; adding a variant is fine, renaming an existing one would invalidate stored history.
- `display_name(&self) -> &'static str` — human-readable label (`"Center"`, `"Center half"`, ...). Shown in the UI **and** used as the matcher haystack — typing `"center"` matches both `Center` and `CenterHalf`, typing `"toggle"` matches both toggles.
- `icon_name(&self) -> &'static str` — Adwaita symbolic icon name picked to communicate either the geometry shape (`view-dual-symbolic` for the halves) or the action (`window-minimize-symbolic` for Minimize). Icons are not unique per kind, deliberately: the width presets reuse their GNOME geometry counterparts' glyphs so the same fraction reads the same way on either desktop.
- `from_id(id: &str) -> Option<CommandKind>` — inverse of `as_id`. Used at MRU-rehydrate time to re-materialize stored `EntryRef::Command(id)` rows. Returns `None` for unknown ids so stale rows in MRU silently fall off rather than panic.

### `PowerCommand`

A struct representing a launcher entry for a system-level power action (Lock, Log Out, Suspend, Restart, Shutdown). One field:

- `kind` — `PowerCommandKind`, the discriminant. See `PowerCommandKind` below for the variant list and accessor methods.

The wrapping struct (rather than a bare `PowerCommandKind` on `Entry`) is deliberate. It parallels `Application`/`Window`/`Workspace`/`Command` so future per-instance state (a custom display name override, a feature flag, a config-driven enable bit) can be added without renaming the `Entry` variant or breaking the `EntryRef` shape. Today `kind` is the only field, but the wrapper costs nothing and removes a future migration.

Unlike `Command` (window actions), `PowerCommand` does **not** carry a target window id, work area, or captured frame. These are system-level actions that always apply, regardless of focus state or even whether any user window is open. Each backend's gatherer (`backend/gnome/power.rs`, `backend/niri/power.rs`) returns the same five entries unconditionally on every launcher invocation — no focused-window guard, no display dependency, no D-Bus call at gather time.

### `PowerCommandKind`

An enum naming the five power commands surfaced by the launcher, ordered to mirror GNOME's system menu (Lock → Log Out → Suspend → Restart → Shut Down). Every Linux desktop surfaces all five; only the routing differs, because Niri is a compositor rather than a desktop environment and has no session manager or screensaver service to call.

| Kind | Display name | Icon | GNOME routing | Niri routing |
| --- | --- | --- | --- | --- |
| `LockSession` | `"Lock"` | `system-lock-screen-symbolic` | `org.gnome.ScreenSaver.Lock` | spawn a locker — see below |
| `Logout` | `"Log Out"` | `system-log-out-symbolic` | `org.gnome.SessionManager.Logout(0)` | Niri IPC `Quit { skip_confirmation: false }` |
| `Suspend` | `"Suspend"` | `weather-clear-night-symbolic` | `org.freedesktop.login1.Manager.Suspend` | same |
| `Restart` | `"Restart"` | `system-reboot-symbolic` | `org.gnome.SessionManager.Reboot` | `org.freedesktop.login1.Manager.Reboot` |
| `Shutdown` | `"Shutdown"` | `system-shutdown-symbolic` | `org.gnome.SessionManager.Shutdown` | `org.freedesktop.login1.Manager.PowerOff` |

GNOME's Logout/Restart/Shutdown deliberately route through `SessionManager` rather than logind directly, because those methods raise the shell's own confirmation dialog — a power command is far heavier than the average launcher row, and a confirmation step is the right default. `Logout(0)` is the with-confirmation mode (1 = no confirmation, 2 = force). Niri's `Quit` gets its confirmation the same way, from the compositor's own prompt; its Restart and Shutdown have no equivalent interposer and fire immediately.

Lock is the one command with no service call under Niri. Niri implements `ext-session-lock-v1` but ships no locker, so LoFi runs `$LOFI_LOCK_COMMAND` if set, else the first of `swaylock` / `hyprlock` / `waylock` / `gtklock` on `$PATH`, else falls back to logind's `Session.Lock`. That last step is last for a reason: logind's `Lock` only emits a signal, so on a session with no idle daemon listening it succeeds and locks nothing — the worst possible outcome for a Lock command. See `app/linux/README.md`.

`PowerCommandKind` is `Copy + Hash + Serialize + Deserialize` with `#[serde(rename_all = "snake_case")]`. Four accessor methods, in the same shape as `CommandKind`:

- `as_id(&self) -> &'static str` — stable snake_case identifier (`"lock_session"`, `"logout"`, `"suspend"`, `"restart"`, `"shutdown"`). Used as the payload of `EntryRef::PowerCommand(String)` and therefore the persistent MRU key, so it must remain backwards-compatible across releases.
- `display_name(&self) -> &'static str` — short verb-like label matching GNOME's system menu (`"Lock"`, `"Log Out"`, `"Suspend"`, `"Restart"`, `"Shutdown"`). Shown in the UI **and** used as the matcher haystack — typing `"lock"` matches `LockSession`, typing `"log"` matches `Logout`, typing `"suspend"` matches `Suspend`.
- `icon_name(&self) -> &'static str` — Adwaita/freedesktop-symbolic icon name per the table above.
- `from_id(id: &str) -> Option<PowerCommandKind>` — inverse of `as_id`. Returns `None` for unknown ids so stale `EntryRef::PowerCommand` rows in MRU silently fall off rather than panic. Mirrors `CommandKind::from_id`.

### `WorkspaceCommandKind`

An enum naming the three flavours of workspace-move command. Unlike `CommandKind` it is **not** a closed catalogue of static commands: the absolute `MoveToWorkspace` flavour is parametrized by a destination workspace index (the launcher emits one row per open workspace), so its id and display label depend on runtime data and live on `WorkspaceCommand`, not here.

- `MoveToWorkspace` — move the target window to a specific workspace. One row per open workspace; the destination is `WorkspaceCommand::target_index`.
- `MoveToPreviousWorkspace` — move the target window one workspace toward the start. Emitted only when the window isn't already on the first workspace.
- `MoveToNextWorkspace` — move the target window one workspace toward the end. Emitted only when the window isn't already on the last workspace.

`WorkspaceCommandKind` is `Copy + Hash` with one accessor — `icon_name(&self) -> &'static str` (the workspace grid glyph `view-grid-symbolic` for the absolute move; the directional `go-previous-symbolic` / `go-next-symbolic` for the relative moves). There is **no** `serde` derive and **no** `from_id`, deliberately unlike `CommandKind`/`PowerCommandKind`: the persistent key is `WorkspaceCommand::as_id` (a runtime `String`), and these commands are built Linux-side and never pushed across the FFI, so nothing ever parses a kind back from an id.

### `WorkspaceCommand`

A struct representing a launcher entry that moves the target window (the previously-focused user window captured at gather time — the same target as `Command`) to another workspace. Four fields:

- `kind` — `WorkspaceCommandKind`, the discriminant (drives icon and id shape).
- `target_window_id` — `u64`, the Mutter id of the window to move. Captured at gather time, same rationale as `Command::target_window_id`.
- `target_index` — `i32`, the **already-resolved** destination workspace index (0-based). For the absolute move this is the chosen workspace; for the relative prev/next moves it is `current ∓ 1`, computed at gather time so activation needs no further reads — the platform layer moves the window there and then switches to it (so the user follows the window they just moved).
- `name` — `String`, the human-readable label (`"Move to workspace 3"`, `"Move to next workspace"`) shown in the launcher **and** used as the matcher haystack. Stored rather than computed because `Entry::name` returns `&str` and the absolute label depends on `target_index`.

One accessor: `as_id(&self) -> String` — the stable snake_case id used as the `EntryRef::WorkspaceCommand` payload (and therefore the MRU key). The absolute move returns `move_to_workspace_<index>` so each workspace target is a distinct MRU row; the relative moves return the fixed `move_to_previous_workspace` / `move_to_next_workspace` so MRU remembers the *action* independent of where the window happened to be.

`WorkspaceCommand` is the only entry kind besides `Command` whose set is computed fresh per launcher invocation, and the only one whose *count* varies (one absolute row per open workspace). It is **Linux-only** — the macOS frontend never constructs it (see `app/macos/README.md`); it is gathered directly in Rust on the Linux path, not via the FFI push surface. The dynamic set is produced by `commands::build_workspace_commands` (below).

Why a distinct entry kind rather than extending `CommandKind`: the window-action `CommandKind` is `Copy` with `as_id`/`display_name` returning `&'static str`, which a per-workspace "Move to workspace N" can't satisfy (its id and label carry a runtime index). Folding a parametrized variant into `CommandKind` would break those `&'static str` contracts and the exhaustive FFI id maps that depend on them. A separate struct keeps the static catalogue static and the dynamic set dynamic.

### `SummonWindow`

A launcher entry that brings another window into the column directly right of the target window, and focuses it. Fields:

- `window` — the whole `Window` being summoned, not just its id, so the row can show that window's app icon and match on its app name exactly like the window's own row.
- `target_window_id` — the window it lands beside (the same gather-time target as `Command`).
- `name` — `"Summon window: <title>"`, built by `SummonWindow::new` from `SUMMON_WINDOW_PREFIX`. Stored rather than computed because `Entry::name` returns `&str`.

It is **Niri-only**: "right of the current window" only names a position under a scrolling tiler, so GNOME's backend never emits it and the macOS frontend never constructs it. What core carries is deliberately desktop-neutral — the Niri layout facts (workspace id, column index) that decide whether a row is offered and what the activation does stay in the Niri backend rather than on the shared `Window` type. See `app/linux/README.md`'s *Summon window under Niri*.

Why a distinct entry kind rather than reusing `Window` or `Command`: the action is the opposite of a `Window` row's (the window comes to you, rather than you going to it), so the two need distinct MRU keys and dispatch; and like `WorkspaceCommand` the set is dynamic — one row per other open window, with a runtime label — so it can't be a `CommandKind`.

### `Entry`, `EntryKind`, `EntryRef`, and `resolve`

`Entry` is the runtime sum type the UI consumes. Its variants are `Entry::Application(Application)`, `Entry::Window(Window)`, `Entry::Workspace(Workspace)`, `Entry::Command(Command)`, `Entry::PowerCommand(PowerCommand)`, `Entry::WorkspaceCommand(WorkspaceCommand)`, and `Entry::SummonWindow(SummonWindow)`. A `SummonWindow`'s `icon()` is the summoned window's icon.

`EntryKind` is the matching unit discriminant (`Copy`/`Hash`), useful for grouping or filtering without holding the payload.

`EntryRef` is the **persistence handle**: an enum-shaped `{type, id}` tagged with `#[serde(tag = "type", content = "id", rename_all = "snake_case")]`. Its seven variants are `EntryRef::Application(String)` carrying a canonical `desktop_id`, `EntryRef::Window(u64)` carrying the platform's window id (see `Window::id`), `EntryRef::Workspace(i32)` carrying a workspace index, `EntryRef::Command(String)` carrying a snake_case `CommandKind` id (`"center"`, `"center_half"`, etc. — exactly what `CommandKind::as_id()` returns), `EntryRef::PowerCommand(String)` carrying a snake_case `PowerCommandKind` id (`"lock_session"`, `"logout"`, `"suspend"`, `"restart"`, `"shutdown"` — exactly what `PowerCommandKind::as_id()` returns; serialized JSON is `{"type":"power_command","id":"suspend"}`), and `EntryRef::WorkspaceCommand(String)` carrying a `WorkspaceCommand::as_id()` value (`"move_to_workspace_2"` for an absolute move; the fixed `"move_to_previous_workspace"` / `"move_to_next_workspace"` for the relative ones; serialized JSON is `{"type":"workspace_command","id":"move_to_next_workspace"}`), and `EntryRef::SummonWindow(u64)` carrying the *summoned* window's id (serialized JSON is `{"type":"summon_window","id":7}`) — keyed on the summoned window rather than the target so MRU remembers "bring that window here" regardless of which window it displaced, and distinct from `EntryRef::Window` so summoning a window and focusing it are separate MRU rows. The window id is session-scoped (see `Window::id` above), so a persisted `EntryRef::Window` or `EntryRef::SummonWindow` only resolves within the same shell session that produced it; cross-session window history is out of scope here. The workspace index has the weaker session-stable-but-can-shift property described in the `Workspace` section above — same dead-weight tolerance applies, and the same weak property carries into `EntryRef::WorkspaceCommand`'s `move_to_workspace_<i>` ids since they embed a workspace index. The Command and PowerCommand ids are durable across sessions because both `CommandKind` and `PowerCommandKind` are closed enums with stable snake_case mappings; the set of valid ids only grows. The Command, PowerCommand, and WorkspaceCommand id spaces are **distinct EntryRef variants** — `EntryRef::Command("suspend")` and `EntryRef::PowerCommand("suspend")` are different rows that resolve to different entries (and the former is not even a valid `CommandKind` id today), and likewise `EntryRef::WorkspaceCommand("move_to_workspace_2")` and `EntryRef::Workspace(2)` are independent rows (the "move a window to workspace 3" action vs. switching to "Workspace 3").

`resolve(&[Entry], &EntryRef) -> Option<&Entry>` is a linear scan that pairs `EntryRef`s back to the live `Entry`s from a gather.

`Entry` provides four match-dispatched accessors: `name()`, `icon()`, `kind()`, and `reference()`. They use exhaustive `match` (not `if let`) so that adding an `Entry` variant is a compile error until every accessor is updated.

### `matcher::search`

Signature:

```rust
pub fn search<'a>(entries: &'a [Entry], query: &str) -> Vec<&'a Entry>
```

Behavior:

- An empty or whitespace-only `query` is a passthrough: every entry is returned in input slice order. This makes the matcher safe to call unconditionally from the UI on every keystroke including the initial empty one.
- A non-empty query is split on whitespace into tokens. Each token must fuzzy-match the entry's haystack (intersection semantics).
- `search` **ranks by fuzzy score**: matching entries are returned sorted by descending score (best match first), so a query like `"Code"` puts `"Visual Studio Code"` above an app that only matches via scattered letters. Pure subsequence matching is too permissive on its own to surface in a useful order; the score is what does that.

`search` is the pure score-only primitive — it has no notion of recency. The launcher does not call `search` directly for the displayed list; both platforms call `ranking::rank` (below), which reuses `matcher`'s filtering core but layers the two-tier MRU + prefix order on top. `search` remains as a focused, MRU-free entry point (and is what the matcher's own tests exercise).

The "haystack" — the text we match against — is built per-variant by an exhaustive `match` on `Entry` inside a private `haystack` function. For `Entry::Application` it is `"{name} {desktop_id}"`, so typing either the display name or the desktop id works — with one carve-out: the reverse-DNS prefix is stripped from `desktop_id` before it enters the haystack, leaving only the final app-specific segment. Both macOS bundle ids and GNOME desktop ids encode the vendor as a reverse-DNS prefix (`com.apple.Safari`, `org.mozilla.FirefoxDeveloperEdition`, `org.gnome.Nautilus.desktop`), and leaving any of it in turns short or scattered queries into noise — `"m"` would fuzzy-match every `com.apple.*` id via the `m` in `com.`, and `"maxi"` would fuzzy-match `org.mozilla.FirefoxDeveloperEdition` via the `m`/`a` of `mozilla` plus the `x`/`i` of `Firefox`. Stripping back to the last segment kills both noise floors while keeping the app-specific portion (`Safari`, `FirefoxDeveloperEdition`, `Nautilus`) searchable. A `.desktop` suffix is removed first so GNOME ids collapse to their app segment too instead of all becoming the trailing `desktop`. The trade-off is that vendor-only searches (`"google"` against `com.google.Chrome`) no longer match via the id — those have to come from the entry's `name` field. For `Entry::Window` it is `"{title} {app_name}"` when `app_name` is `Some`, and just `title` when it is `None`. The practical consequence is that typing an app name (e.g. `"firefox"`) matches both the Firefox application entry and every open Firefox window in the same gather. For `Entry::Workspace` the haystack is `name` alone — no second field worth concatenating, and the default `"Workspace N"` label already makes `"work"`, `"2"`, and `"workspace 2"` all match the right row; a custom workspace-naming extension flows its label through unchanged. For `Entry::Command` the haystack is `kind.display_name()` alone — the kind id (e.g. `"center_half"`) is a persistence detail, not a user-visible string, and matching on it would let typos in old MRU rows surface as ghost matches. For `Entry::PowerCommand` the haystack is also `kind.display_name()` alone, for the same reason — the snake_case ids (`"lock_session"`, etc.) are persistence-only, and matching on the display name (`"Lock"`, `"Suspend"`, ...) is the user-facing surface. For `Entry::WorkspaceCommand` the haystack is the entry's `name` field (e.g. `"Move to workspace 3"`, `"Move to next workspace"`), not the `as_id` persistence string — so typing `"move"`, `"workspace"`, `"3"`, `"next"`, or `"previous"` all match the right rows, while the snake_case id (`"move_to_workspace_2"`) stays out of the haystack. For `Entry::SummonWindow` it is `"{name} {app_name}"` (or just `name` without an app name) — the same shape as the summoned window's own `Window` row, so typing an app name surfaces both the window and the row that summons it, and typing `"summon"` lists every summon row. Future `Entry` variants force this function to be updated (no `_` arm).

The fuzzy implementation is [`fuzzy-matcher`](https://docs.rs/fuzzy-matcher)'s `SkimMatcherV2` configured with `ignore_case()`. It's the same algorithm `skim` uses, which is in turn a port of fzf's scoring. `fuzzy-matcher` is one direct dependency of this crate, alongside `serde`, `serde_json`, and `rusqlite`.

Alongside `search`, the `matcher` module carries two `pub(crate)` primitives that `ranking::rank` builds on:

- `score(entry, tokens, matcher) -> Option<i64>` — the single-entry filter/score function. Returns `None` if any token fails to fuzzy-match the haystack (intersection semantics), else the summed per-token score. `search` and `rank` share it so they always agree on what matches.
- `is_prefix_match(entry, tokens) -> bool` — the prefix signal. A token is a *word prefix* when it is a case-insensitive prefix of at least one whitespace-separated word of the **same** `haystack()` that `score` uses (so the two never disagree about what text an entry is matched against). `"c"` and `"goo"` are word prefixes of `"Google Chrome"`; `"hrome"` (mid-word) and `"gc"` (scattered) are not. Multi-token follows the same AND rule as `score`: the entry is a prefix match only when *every* token word-prefixes *some* word. Empty `tokens` is vacuously true. Case folding uses `to_lowercase()` (not `eq_ignore_ascii_case`) so non-ASCII names fold correctly.

### `ranking::rank` and `ranking::mru_rank_map`

This is the **single source of truth for ranking**, shared by both platforms and re-exported at the crate root (`lofi_core::rank`, `lofi_core::mru_rank_map`). Ranking is core's responsibility, not the platform layers': the macOS FFI (`EntryList::recompute_filter`) and the Linux UI (`populate_list`) both delegate here so the two frontends produce byte-for-byte identical order from the same inputs. A platform's job is reduced to *gather entries + supply an MRU recency map*, then *display the ordered result and handle the selected entry* — it never re-implements the matching/sort policy.

```rust
pub fn rank(
    entries: &[Entry],
    query: &str,
    mru: &HashMap<EntryRef, usize>,
) -> Vec<usize>

pub fn mru_rank_map(index: &[EntryRef]) -> HashMap<EntryRef, usize>
```

`mru_rank_map` builds the recency-rank map both callers pass to `rank`: it takes an `MruStore::read_all()`-ordered slice (most-recent-first) and assigns rank 0 to the first element, 1 to the next, and so on. Sharing this helper is what makes "rank" mean the same thing on both the Linux `populate_list` path and the FFI `apply_mru` path.

`rank` returns the surviving entries' indices into `entries`, in display order:

1. **Filter.** The query is split on whitespace into tokens, and each entry is kept iff `matcher::score` returns `Some` (every token must fuzzy-match the haystack — the same intersection semantics as `search`). An empty / whitespace-only query yields no tokens, so `score` returns `Some(0)` for every entry: empty query is a passthrough that includes everything.
2. **Two tiers.** Survivors split by MRU membership. **Tier 1** is entries the user has launched (their `EntryRef` is a key in `mru`); **Tier 2** is never-used entries.
3. **Tier 1 order** is a stable sort by `(prefix_bucket, recency_rank)`, where `prefix_bucket` is `0` when the entry is a word-prefix match (`matcher::is_prefix_match`) and `1` otherwise, and `recency_rank` is the `mru` map value (0 = most recent). So among the user's known apps, prefix matches float above non-prefix matches, and within a bucket more-recent beats less-recent.
4. **Tier 2 order** is a stable sort by descending fuzzy score — the best textual match in the never-used set comes first (this is `search`'s order).
5. **Concatenate** Tier 1 then Tier 2.

The key design decision: **the prefix signal reorders ONLY within the MRU tier.** A never-used prefix match can never outrank any MRU-known entry, even a non-prefix one. Recency is the dominant signal — "the apps you actually use bubble to the top" — and prefix is a tiebreak *within* that set, sharpening the order of your known apps as you type without letting a never-launched app jump the queue just because its name happens to start with your query. Both sorts are stable, so genuine ties (same bucket + rank, or equal score) preserve input order.

The empty-query passthrough falls out of the same code path rather than being special-cased: empty tokens make `score` return `Some(0)` (everything included) and `is_prefix_match` vacuously true (every Tier 1 entry lands in `prefix_bucket` 0, leaving them in pure recency order), while Tier 2 entries all score 0 and keep input order. Net result: MRU-known entries by recency, then never-used entries in input order.

The practical consequence while typing: MRU-known rows are query-independent in *recency* terms but can still shuffle between the two prefix sub-buckets as the query changes (a row drops below the others the moment your query stops being a word-prefix of it); never-used rows can reorder as the scores shift. The selected row stays predictable for the apps you use most.

### `commands::compute_geometry` and `compute_geometry_with_gaps`

Signatures:

```rust
pub fn compute_geometry(
    kind: CommandKind,
    work_area: &WorkArea,
    current_frame: (i32, i32, i32, i32),
) -> Option<(i32, i32, i32, i32)>

pub fn compute_geometry_with_gaps(
    kind: CommandKind,
    work_area: &WorkArea,
    current_frame: (i32, i32, i32, i32),
    gaps: u32,
) -> Option<(i32, i32, i32, i32)>
```

Pure geometry math for the window-action commands — no D-Bus, no GTK, no I/O. Both re-exported at the crate root. `compute_geometry` is `compute_geometry_with_gaps` with `gaps = 0`, kept as the Linux crate's entry point so adding gaps for macOS did not have to touch a crate that cannot be built on a Mac; GNOME could adopt gaps by calling the gapped form.

`gaps` is the user's gap preference in logical pixels (the macOS `config.toml` key; see `config::Config`). The rules exist to make every gap on screen the *same* width, whether between a window and the work-area edge or between two windows:

- A window gets the full gap on every work-area edge it would otherwise touch. Full-height commands get it top and bottom; left-anchored ones on the left; right-anchored ones on the right.
- The seam between a left-anchored and a right-anchored window gets half the gap from each side — `gaps / 2` from the left window, the remainder from the right one, so an odd gap still sums exactly. That is what makes `Left third` + `Right two-thirds`, or any complementary pair, sit exactly one gap apart.
- `Center third` is inset by that same half gap on each side, because its neighbours are `Left third` and `Right third` and the three should tile evenly. `Center half` and `Center two-thirds` have no neighbouring command that fits beside them, so they keep their full fraction of the width and get the gap top and bottom only.
- `Center` (recentre, keep size) and `Standard size` touch no edge and ignore the gap.
- `Maximize` touches all four edges and gets the full gap on each.

Every arm is written so `gaps = 0` reproduces the pre-gap formula byte for byte (a test sweeps every kind over two work areas to pin it): the gap terms are added on top of the existing anchoring, so turning the feature on cannot move an ungapped window by a pixel. A gap so large it would leave a window with no width or height falls back to the ungapped rectangle — a window that still appears beats one that vanishes, and a preference that absurd is a typo. The gap is clamped to a quarter of `i32::MAX` first so the arithmetic cannot overflow on the way to that check.

- Returns `Some((x, y, w, h))` for the twelve geometry kinds (`Center`, `CenterThird`, `CenterHalf`, `CenterTwoThirds`, `LeftThird`, `LeftHalf`, `LeftTwoThirds`, `RightThird`, `RightHalf`, `RightTwoThirds`, `StandardSize`, `Maximize`) — the rectangle the platform layer then feeds to the extension's `MoveResizeWindow`.
- Returns `None` for the three state-toggle kinds (`Minimize`, `ToggleMaximize`, `ToggleFullscreen`). The platform layer dispatches those to dedicated D-Bus methods (`MinimizeWindow`, `ToggleMaximizeWindow`, `ToggleFullscreenWindow`) instead of `MoveResizeWindow`, so there's no rectangle to compute.

`current_frame` is `(x, y, width, height)` of the target window at gather time. Only `Center` reads it (Center keeps the current size and recenters within the work area); the other kinds ignore the frame and compute from `work_area` alone. Pushing the frame into the signature — rather than having `Center` special-case a live D-Bus read — keeps this function pure and trivially unit-testable, which is the whole point of doing the math here instead of in the extension.

### `commands::build_workspace_commands`

Signature:

```rust
pub fn build_workspace_commands(
    target_window_id: u64,
    target_workspace: i32,
    workspaces: &[Workspace],
) -> Vec<WorkspaceCommand>
```

The dynamic counterpart of `compute_geometry`: builds the per-launcher set of `WorkspaceCommand`s for the target window. Pure and platform-free (no D-Bus, no GTK) for the same testability reason — the platform layer supplies the gathered inputs (each backend's `gather_workspace_commands`) and this function does the labelling and boundary logic. Re-exported at the crate root (`lofi_core::build_workspace_commands`).

The result, in order, is:

1. One `MoveToWorkspace` per entry in `workspaces`, in index order, labelled `"Move to workspace {index + 1}"` (1-based to match GNOME's own numbering). The window's **current** workspace is included — moving to it is a harmless no-op, and a complete, stable list keeps each destination's MRU rank and the user's muscle memory consistent across launches. (Contrast the relative moves below, which *are* boundary-guarded because a "previous"/"next" at the edge would be a directional dead-end rather than a no-op.)
2. `MoveToPreviousWorkspace` (`"Move to previous workspace"`, destination `target_workspace - 1`), unless the window is already on the first workspace (index 0) or is sticky.
3. `MoveToNextWorkspace` (`"Move to next workspace"`, destination `target_workspace + 1`), unless the window is already on the last workspace (index `len - 1`) or is sticky.

`target_workspace` is the target window's current 0-based Mutter workspace index, or a **negative value** for a sticky / on-all-workspaces window. A negative index suppresses both relative moves (there's no single "current" workspace to step from) but leaves the absolute moves intact — an absolute move un-sticks and places the window, which is still meaningful. An empty `workspaces` slice yields an empty result, and the `len - 1` boundary arithmetic is written so the empty and single-workspace cases don't panic or emit a spurious relative move.

`WorkspaceCommand` is **Linux-only**, so this function has no FFI counterpart — the macOS frontend doesn't surface workspace-move commands (see `app/macos/README.md`).

The absolute rows' labels are built here from `index + 1`, which is right on GNOME (Mutter's own numbering) and on a single-output Niri session. On a multi-output Niri session the positional index and Niri's per-output numbering diverge, so the Niri backend rewrites those labels after the fact to match the workspace names its switch rows use. It rewrites only the labels: the boundary logic, the id scheme, and the relative rows all stay shared, because none of them depends on how a workspace is named.

### `config::Config`

The macOS launcher's configuration file, `~/Library/Preferences/LoFi/config.toml`. One key today:

```toml
gaps = 0   # default 0
```

`Config` is a serde struct with `deny_unknown_fields` and kebab-case keys; `config::parse(text)` is the pure half and `config::load_from(path)` the filesystem half, split the same way as the Linux crate's `config` so the parser is unit-testable without touching disk. On top of those, `config::load_or_create(path)` — what the launcher actually calls — writes `config::DEFAULT_FILE` when nothing is at `path` yet, parent directory included. Every key is optional; an unreadable or malformed file logs to stderr and is the defaults, and so is a missing file that could not be created. A launcher that refused to come up over a typo in a layout preference would be a far worse outcome than one that comes up without the preference.

Why a missing file is *written* rather than tolerated, unlike on Linux: discoverability. The Linux file is documented beside the home-manager module that usually generates it, and its keys are numbers a Niri user already has. On macOS nothing generates the file and nothing else teaches the schema, so a user who opens `~/Library/Preferences/LoFi/` should find a file with every key, its default, and a comment — the file is its own documentation. Two consequences are pinned by tests: `DEFAULT_FILE` must parse to `Config::default()` (a template that changed behaviour just by being written would be a bug), and the write is `create_new`, never a truncating `create` — the decision to write was made from a `NotFound` a moment earlier, and a file that has appeared since (another summon, the user's editor) is the user's. On `AlreadyExists` the loader just reads it.

Why it lives here rather than in `app/macos`: the file is read by the Swift process, but Swift has no TOML parser, and threading a Swift Package dependency through Bazel for one integer is not worth it when this crate already has `serde`, already does the launcher's other file I/O (`mru`), and already has the C-ABI plumbing to hand values back. Swift chooses the *path* (`Config.defaultPath()` in `app/macos/Sources/LoFi/Config.swift`); Rust owns the *parse* — the same split as the MRU store.

Why it is **not** the Linux file's struct: the Linux file (`app/linux/src/config.rs`) carries a lock command and GTK-typed border/corner/shadow values for the `wlr-layer-shell` surface, none of which means anything on macOS, and `gaps` means nothing on Linux yet. A union struct would have every key documented as "ignored on the other platform" and would stop `deny_unknown_fields` from catching a Linux key pasted into the macOS file. If a key ever becomes genuinely shared, the shared part moves here and both files embed it.

`gaps` is `u32` so a negative value is a parse error rather than a window pushed off its screen, and an integer so a fractional value is reported rather than truncated — the geometry it feeds (`compute_geometry_with_gaps`) is integer arithmetic. The macOS frontend captures it on its command target at gather time and passes it to `lofi_entries_get_command_geometry` at activation; the placement rules live on `compute_geometry_with_gaps` below.

### `mru::MruStore`

SQLite-backed activation history. The store is the launcher's persistent record of which `EntryRef`s the user has activated, with a recency timestamp per ref. The launcher reads it once at startup, feeds the recency ordering into `ranking::rank` (via `mru_rank_map`) where it is the dominant ranking signal for the displayed list, and writes back synchronously on every activation. See the `ranking::rank` section above for exactly how recency, prefix, and fuzzy score combine.

Public surface:

- `MruStore::open(path: &Path) -> Result<Self, MruError>` — open or create the SQLite file at `path`, create any missing parent directories, apply pragmas (WAL + 5s `busy_timeout`), and run the idempotent migration. Safe to call against a file written by a prior process.
- `MruStore::read_all(&self) -> Result<Vec<EntryRef>, MruError>` — return every row, most-recent-first.
- `MruStore::bump(&self, r: &EntryRef) -> Result<(), MruError>` — UPSERT the row with `last_used = now()` in Unix epoch milliseconds. Repeat bumps on the same ref update the timestamp in place rather than inserting a duplicate.

Schema (one table, applied on `open`):

```sql
CREATE TABLE IF NOT EXISTS mru (
    entry_ref TEXT NOT NULL PRIMARY KEY,
    last_used INTEGER NOT NULL
) STRICT;

CREATE INDEX IF NOT EXISTS idx_mru_last_used ON mru(last_used DESC);
```

`entry_ref` is the JSON serialization of an `EntryRef` (e.g. `{"type":"application","id":"firefox.desktop"}` or `{"type":"window","id":12345}`). The PRIMARY KEY is what enforces dedup; the write is `INSERT ... ON CONFLICT(entry_ref) DO UPDATE SET last_used = excluded.last_used`. The descending index on `last_used` keeps `read_all`'s `ORDER BY last_used DESC` cheap as the table grows.

#### Why SQLite

- Cross-process safe via OS file locks — two LoFi launchers on the same machine writing to the same `mru.sqlite` serialize cleanly without a PID lockfile or any custom locking layer.
- WAL journal mode + a 5s `busy_timeout` applied on every `open` is enough for that serialization: concurrent writers wait out the brief contention rather than surfacing `SQLITE_BUSY` to the caller.
- `rusqlite`'s `bundled` feature builds SQLite from source inside the crate, so there is no system `libsqlite` dependency to declare. `nix build` stays simple: the Nix sandbox doesn't need a `pkgs.sqlite` add.

#### Why one table for all `EntryRef` variants

The schema is generic over the tagged-enum serialization of `EntryRef`. `EntryRef::Application(String)` and `EntryRef::Window(u64)` share the same row shape today; `EntryRef::Workspace`, `EntryRef::Command`, etc. plug in with no migration because the discriminant lives inside the JSON `type` field, not in the SQL column structure. Future entry kinds inherit the dedup, recency ordering, and write path automatically.

#### Bad-row tolerance

`read_all` skips rows whose `entry_ref` text does not parse as `EntryRef`, logs via `eprintln!`, and continues. A corrupt row — written by a future version, hand-edited, or otherwise out of shape — must not prevent the rest of the history from loading. The launcher's invariant is that stale or malformed history is never fatal: degraded mode is "we forget what you used recently", not "we crash".

#### Errors

`MruError` is an enum wrapping `io::Error`, `rusqlite::Error`, and `serde_json::Error` with `From` impls and a `Display` for logging. Nothing in this module panics; callers (the Linux launcher, in particular) log and continue on `Err`. The store deliberately surfaces typed errors rather than silently swallowing them so the platform layer can decide the logging shape — `eprintln!` with file path context belongs at the call site, not inside `MruStore`.

### Why two types for one concept

Display fields drift between sessions: locale changes the display name, the user switches icon themes, an app gets renamed or its `.desktop` file moves. A history or MRU store that pickled the whole `Application` would either accumulate stale strings or have to re-key itself on every change.

`EntryRef` is the minimum information needed to point at "the same thing" across runs. Persistence layers serialize `EntryRef`. The UI receives `&[Entry]` from a fresh gather, and `resolve` rebuilds the link.

`Application` and `Entry` are **deliberately not** `Serialize`/`Deserialize`. Only `EntryRef` is. Do not "helpfully" add serde derives to the other types — that would invite callers to persist values that are guaranteed to go stale.

### Dependencies

- `serde` (with `derive`) — `EntryRef`'s tagged-enum representation.
- `serde_json` — runtime dependency now (not dev-only): the `mru` module serializes and deserializes `EntryRef` to/from the SQLite `entry_ref TEXT` column.
- `fuzzy-matcher` — `matcher::search` (Skim-style fuzzy scoring).
- `rusqlite` with the `bundled` feature — the `mru` module's SQLite connection. `bundled` ships SQLite as C sources inside the crate so we don't need a system `libsqlite` and `nix build` stays self-contained.
- `toml` — the `config` module's parser for the macOS `config.toml`. Deserialize only; LoFi never writes the file back. Same major the Linux crate already uses, so it adds no new crate version to the lock file.
- `cbindgen` (build-dependency only, gated on `feature = "ffi"`) — generates the C header consumed by Swift.

## FFI surface (`feature = "ffi"`)

The macOS frontend (`app/macos/`) consumes `lofi-core` as a static library through a C ABI. The Rust-side surface lives under `src/ffi/`; the generated C header is `include/lofi_core.h` (gitignored — Rust is the source of truth, cbindgen the regenerator). Bazel's `//app/core:lofi_core_cc` target exposes the header to Swift as the `LoFiCore` Clang module; Swift `import LoFiCore` rather than going through an Xcode-style bridging header.

Why a hand-written C ABI rather than uniffi:

- The surface is tiny (twenty functions today, growing slowly with each slice). A uniffi binding would generate hundreds of lines of glue we'd then have to read every time something broke.
- We control both sides — Swift calls the C functions directly, no Kotlin / Python / etc. The marginal benefit of uniffi's multi-language support is zero here.
- The opaque-handle pattern (`EntryList`) is easier to reason about as plain Rust than as a uniffi `Object`.

### Crate types

`[lib] crate-type = ["staticlib", "rlib"]`. The `rlib` is what the Linux crate (and the workspace's other consumers) link against. The `staticlib` is `liblofi_core.a`, which Bazel's `cc_library` wraps and `swift_library` links into the macOS app. Both are emitted unconditionally — adding a feature flag to gate the staticlib would only complicate the build pipeline; the unused output is cheap.

### Ownership model — Swift produces, Rust holds

Mirrors the Linux pattern. Swift's `AppDiscovery` enumerates `.app` bundles and pushes each into a Rust-owned `EntryList` via `lofi_entries_push_application(...)`. After the push loop the list belongs to Rust; Swift's read path uses the nine accessors `lofi_entries_len`, `lofi_entries_get_name`, `lofi_entries_get_bundle_id`, `lofi_entries_get_category`, `lofi_entries_get_icon`, `lofi_entries_get_window_id`, `lofi_entries_get_is_running`, `lofi_entries_get_command_id`, and `lofi_entries_get_command_geometry` (wrapped Swift-side as `count`, `name(at:)`, `bundleId(at:)`, `category(at:)`, `icon(at:)`, `windowId(at:)`, `isRunning(at:)`, `commandId(at:)`, `commandGeometry(at:)`). The Swift mutation path is five more calls: `lofi_entries_push_window` (wrapped as `pushWindow`) for the macOS window-enumeration slice, `lofi_entries_push_command` (wrapped as `pushCommand`) for the window-action commands slice, `lofi_entries_set_query` (wrapped as `setQuery`) on each keystroke, `lofi_entries_apply_mru` (wrapped as `applyMru`) once at startup after the push loop, and `lofi_mru_bump_entry` (wrapped as `bumpMru`) on every Enter/click. The MRU store itself is held opaque on the Swift side via `lofi_mru_open` / `lofi_mru_free`. The one call outside the entry-list world is `lofi_config_load` (wrapped as `Config.load()`), which reads the macOS `config.toml` and returns its values **by value** — no handle, nothing to free — once per summon.

Window entries follow the same Swift-produces / Rust-holds shape as Application — pushed into the Rust list as `Entry::Window` via `lofi_entries_push_window`. The `Window::id` (a `CGWindowID` on macOS) is the cross-platform stable identifier — analogous to `Application::desktop_id` — and is the field Swift reads back via `lofi_entries_get_window_id` to drive activation. Because the Rust `Window` struct deliberately doesn't carry platform-specific fields like the owning process's PID (see `Window` above for the rationale), Swift maintains a side-table `[CGWindowID: (pid, appLabel)]` populated at push time (`AppDelegate.windowAux`). The Rust core stays platform-clean; Swift looks up the PID it already knew at gather time when it's ready to focus the window (`WindowActivation.focus`). **The macOS frontend pushes one Window entry per open window on every summon** (`AppDelegate.pushWindows`; see *Window switcher* in `app/macos/README.md`). It passes `workspace = 0` for every window, because Spaces are not modelled as workspaces there, and the owning app's bundle id as `app_desktop_id`; a window on another Space is marked in the row's label, Swift-side, and nowhere in the entry. Separately, the macOS `WindowDiscovery` uses AX (`NSWorkspace.frontmostApplication` + `kAXFocusedWindowAttribute`) to find the foreground window for window-action commands; that path uses `WindowCommands.CommandTarget` rather than `Entry::Window` and never crosses the FFI as a Window entry.

The twenty functions in the current surface: `lofi_entries_new`, `lofi_entries_free`, `lofi_entries_push_application`, `lofi_entries_push_window`, `lofi_entries_push_command`, `lofi_entries_len`, `lofi_entries_get_name`, `lofi_entries_set_query`, `lofi_entries_get_bundle_id`, `lofi_entries_get_category`, `lofi_entries_get_icon`, `lofi_entries_get_window_id`, `lofi_entries_get_is_running`, `lofi_entries_get_command_id`, `lofi_entries_get_command_geometry`, `lofi_entries_apply_mru`, `lofi_mru_open`, `lofi_mru_free`, `lofi_mru_bump_entry`, `lofi_config_load`.

The four accessors added in the search-field slice:

- `lofi_entries_get_bundle_id(list, idx)` — returns the underlying `Application::desktop_id` (on macOS, the bundle identifier, e.g. `com.apple.Terminal`). Null for non-Application variants once those exist on macOS.
- `lofi_entries_get_category(list, idx)` — returns one of seven stable English strings (`"Application"`, `"Window"`, `"Workspace"`, `"Command"`, `"Power"`, `"WorkspaceCommand"`, `"SummonWindow"`). Chosen over exposing the `EntryKind` discriminant because a stable string is cheaper across the FFI boundary than threading an enum value plus a Swift-side translation table; localization, if needed, can come later as a UI override. `"Power"` (rather than `"PowerCommand"`) matches the label the Linux UI's `kind_to_str` renders for the same `EntryKind`, so both platforms display the same category text. `"WorkspaceCommand"` is present for match-exhaustiveness only — `Entry::WorkspaceCommand` is a Linux-only kind the macOS frontend never pushes into an `EntryList`, so this string is never actually returned across the FFI in practice. `"SummonWindow"` is the same: present for exhaustiveness, never pushed by macOS.
- `lofi_entries_get_icon(list, idx)` — returns the icon payload (`Option<String>`) for the entry at `idx` as a `const char *` or null. Both `Entry::Application` and `Entry::Window` carry an icon identifier; the function reads `app.icon` or `w.icon` accordingly. On macOS the identifier is the `.app` bundle path (for Windows, the *owning* app's bundle path resolved at discovery time from the window's PID) that Swift then resolves via `NSWorkspace.shared.icon(forFile:)` — same icon-identifier-not-bytes rule as GNOME's themed-icon names. Workspace, Command, and PowerCommand variants have no icon today and return null. (Regression note: an earlier pass only matched `Entry::Application` and silently dropped Window icons; the round-trip is now covered by `push_window_round_trips` in `tests/ffi.rs`.)

The four symbols added in the MRU persistence slice:

- `lofi_entries_apply_mru(list, store)` — reads every row from the MRU store (`MruStore::read_all`), builds a recency-rank map keyed by `EntryRef` (rank 0 = most recent) via `ranking::mru_rank_map`, stores it on the list, clears every `CString` cache, and recomputes the active filter. Returns true on success, false on null arguments or a `read_all` failure (degraded mode: leave the rank map untouched). Called once after the push loop and before showing the panel. **It does NOT reorder the underlying `Vec<Entry>`.** The rank map is the only state it changes; `recompute_filter` then delegates to `ranking::rank`, which reads that map to produce the two-tier display order (MRU-known matches first, in recency-then-prefix order; never-launched matches after, by descending fuzzy score — see the `ranking::rank` section above) on demand. Keeping the vec fixed is what makes the per-accessor caches — keyed on the *underlying* index — stable across an `apply_mru`: no entry ever moves between positions, so a cached `CString` can never point at a different entry's text. (The cache still clears on every mutation as a belt-and-braces measure, but the keying is now robust by construction.)
- `lofi_mru_open(path)` — opens or creates the SQLite-backed `MruStore` at `path` (parents auto-created on the Rust side, WAL + 5s busy_timeout applied on open, migration idempotent). Returns an opaque `*mut MruStore` on success or null on any I/O / SQLite failure. Same null-pointer degraded-mode contract as the other openers — a Swift caller whose `init?` returns nil simply runs without MRU.
- `lofi_mru_free(store)` — null-safe deallocator for the handle from `lofi_mru_open`.
- `lofi_config_load(path)` — reads and parses the macOS `config.toml` at `path` (`config::load_or_create`: a missing file is first written with the commented defaults) and returns a `#[repr(C)] LofiConfig { gaps: u32 }` **by value**. It never fails from the caller's side: a missing file is created and is the defaults, one that cannot be created, read, or parsed logs via `eprintln!` and is the defaults, and a null or non-UTF-8 path is the defaults too. By value rather than an opaque handle because the configuration is a handful of scalars with no state to keep alive — Swift reads it, keeps the struct, and there is nothing to free; it also keeps the call outside the `EntryList` borrow contract. `LofiConfig` is a separate type from `config::Config` so the serde-facing struct can grow non-FFI-safe fields (strings, nested tables) without forcing the ABI to follow.
- `lofi_mru_bump_entry(store, list, idx)` — records the activation of the filtered-row entry under the active filter. Resolves the filtered index to the underlying `Entry`, computes its `Entry::reference()`, and writes through `MruStore::bump`. Returns true on success, false on any null pointer, out-of-bounds index, or SQLite error. Called *before* `NSWorkspace.openApplication` on Enter / click so a fast local SQLite write completes ahead of the non-blocking LaunchServices call — double-bumping on a failed launch is preferable to missing a successful one.

The two symbols added in the macOS windows slice:

- `lofi_entries_push_window(list, id, title, app_name, icon, workspace, app_desktop_id) -> bool` — push an open window into the entry list. `title` is required; `app_name`, `icon`, and `app_desktop_id` are nullable (genuinely optional on the wire and mapped to `None` Rust-side when null). Returns `false` on null list, null `title`, or invalid UTF-8 in any provided string. Null-validation and UTF-8 validation mirror `lofi_entries_push_application` byte-for-byte; the only structural difference is the variant the call constructs (`Entry::Window` vs `Entry::Application`). Cache-clear-and-refilter semantics are identical — the underlying `EntryList::push` is shared between both push paths.
- `lofi_entries_get_window_id(list, idx) -> u64` — return the `CGWindowID` for a Window entry at the filtered index. Returns `0` for non-Window variants, null list, or out-of-bounds index. The 0-sentinel works because real `CGWindowID`s on macOS are always strictly greater than 0 for application windows, so we don't lose any representable id by reserving 0 as "not a window / not addressable". Swift callers are expected to gate on `category(at:) == "Window"` before reading the id, which makes the sentinel a robustness fallback rather than the primary discrimination path. This is the only `get_*` accessor that doesn't return a `const char *` — `u64` round-trips through the FFI by value, so there's no `CString` cache and no borrow contract to honor.

The two symbols added in the running-indicator slice:

- `lofi_entries_push_application(list, name, bundle_id, icon, is_running) -> bool` gained an `is_running` boolean parameter. Pass `true` when the app's process is up at gather time; the value is stored as `Application::is_running` and read back through `lofi_entries_get_is_running`. The macOS `AppDelegate.summonPanel` derives the boolean from a one-pass scan of `NSWorkspace.shared.runningApplications` (collecting `bundleIdentifier`s) — no TCC grant required, so the indicator works in degraded apps-only mode. On the Linux side this FFI is not used — the Rust core constructs `Application` directly, so the `is_running` field is set in lockstep with `recent_window_id` in `lofi-linux::main`.
- `lofi_entries_get_is_running(list, idx) -> bool` — `true` when the entry at the filtered index is an `Application` whose `is_running` is set, `false` for every other case (non-Application variants, not-running apps, null list, out-of-bounds index). Drives the running-indicator dot in the UI (the macOS `EntryRowView`'s `RunningDotView`, mirroring the Linux UI's `.running-indicator` in `app/linux/src/ui.rs`). Returns a `bool` by value — like `get_window_id` it is exempt from the borrow contract, no `CString` cache.

The three symbols added in the macOS commands slice (the fourteen window-action commands on the Mac side: GNOME's eleven geometry kinds plus `Maximize`, and the `Minimize` and `ToggleFullscreen` state toggles):

- `lofi_entries_push_command(list, kind_id, target_window_id, wa_x, wa_y, wa_w, wa_h, frame_x, frame_y, frame_w, frame_h) -> bool` — push an `Entry::Command`, mirroring the `Command` struct field-for-field: `kind_id` selects the `CommandKind` (validated via `CommandKind::from_id`), `target_window_id` is the window the command acts on at activation, the `wa_*` quadruple is the target window's monitor work area, and the `frame_*` quadruple is the target window's current frame at gather time. Returns `false` on a null list, a null `kind_id`, invalid UTF-8, or an **unknown id** (`from_id` returns `None`) — in the unknown-id case nothing is pushed, so the list length is unchanged, surfacing a Swift typo or a stale id as a `false` rather than a silently-broken row. The eight geometry integers are stored verbatim in whatever coordinate space the caller hands them in (on macOS: top-left global; see `app/macos/README.md`) — the FFI does no flipping. Same cache-clear-and-refilter (`EntryList::push`) as `push_application` / `push_window`.
- `lofi_entries_get_command_id(list, idx) -> *const c_char` — return the `CommandKind::as_id()` snake_case string (`"center"`, `"center_half"`, …) for a Command at the filtered index, null for every other variant (or null list / out-of-bounds index). Unlike every other string accessor the returned pointer is a **process-lifetime `&'static CStr`** — one per kind, built from `c"..."` literals selected by an internal `command_id_cstr` helper — so it is **never invalidated by a mutation**. There is no cache slot or `RefCell` behind it. The bytes are byte-for-byte equal to `CommandKind::as_id` (`app/core/src/lib.rs`), guarded against drift by the `command_id_matches_as_id_for_all_kinds` FFI test; the match is exhaustive (no `_` arm) so adding a `CommandKind` is a compile error until both maps are extended. Swift still copies the pointer into a `String` for uniformity with the other accessors.
- `lofi_entries_get_command_geometry(list, idx, gaps, out_x, out_y, out_w, out_h) -> bool` — for a Command at the filtered index, call `compute_geometry_with_gaps(kind, &work_area, current_frame, gaps)` (the single source of geometry truth shared with GNOME, so Swift never duplicates the half / two-thirds math or the gap rules), write the four out-params, and return `true`. `gaps` is the user's preference from the macOS `config.toml`, a query-time parameter rather than a field on the pushed `Command`: it is the platform's preference, not a property of the target window, and leaving `Command` alone kept the change out of the Linux crate. This returns `true` only for the **twelve geometry kinds** (`Center`, `CenterThird`, `CenterHalf`, `CenterTwoThirds`, `LeftThird`, `LeftHalf`, `LeftTwoThirds`, `RightThird`, `RightHalf`, `RightTwoThirds`, `StandardSize`, `Maximize`). It returns `false` and leaves **all four out-params untouched** (a documented contract — the null out-pointers are guarded first, so if we cannot write all four we write none) for the **three state-toggle kinds** (`Minimize`, `ToggleMaximize`, `ToggleFullscreen`, where `compute_geometry` returns `None`), for non-Command entries, for an out-of-bounds index, for a null list, or when any out-pointer is null. Swift dispatches the state-toggle kinds by `lofi_entries_get_command_id` instead. Like `get_window_id`, the result crosses the FFI by value (through caller-owned out-params), so this accessor is exempt from the borrow contract.

`lofi_entries_set_query(list, query)` recomputes the filter. A null or empty `query` is a passthrough (every entry in rank order); a non-null UTF-8 `query` is whitespace-tokenized and intersected against each entry's per-variant haystack. `recompute_filter` delegates entirely to `ranking::rank` — the same single ranking implementation the Linux frontend calls — so filtering, the two-tier MRU/score order, the in-MRU prefix sub-ordering, and the empty-query passthrough all live in core, not in the FFI layer. It differs from bare `matcher::search` (pure descending-score order) by overlaying that MRU + prefix policy; see the `ranking::rank` section above for the exact algorithm. After `set_query` returns, `lofi_entries_len` and every `get_*` accessor read through the filter — Swift's table view sees a contiguous, post-filter list and doesn't need to know which underlying indices survived.

Note that `filter` is now `Some(...)` after every recompute (the empty-query passthrough yields `Some(all-indices-in-rank-order)` rather than `None`); it is `None` only on a fresh or just-cleared list, before any recompute has run.

`EntryList` is an opaque heap-allocated wrapper around `Vec<Entry>`. The Rust-side layout (the vector, the per-accessor `CString` caches for the borrow contract, the current query string, the optional filter index vector — see below) is intentionally not exposed in the header; cbindgen emits `typedef struct EntryList EntryList;` and nothing more.

### Borrow contract on the `get_*` accessors

Every string-returning `lofi_entries_get_*` function (`_name`, `_bundle_id`, `_category`, `_icon`) returns a `const char *` borrowed out of a per-accessor `CString` cache held inside `EntryList`. The pointer is valid until the next mutating call on the list — any `push_*`, `lofi_entries_set_query`, `lofi_entries_apply_mru`, or `lofi_entries_free`. Callers must copy the bytes into their own storage before doing anything that could invalidate the borrow. The Swift wrapper (`RustBridge.swift::EntryList.name(at:)` and the parallel `bundleId` / `category` / `icon` accessors) copies into a Swift `String` immediately, so application code never sees the raw pointer.

Three accessors stand outside that cache-backed contract:

- `lofi_entries_get_window_id` returns a `u64` by value, with no cache and no borrow.
- `lofi_entries_get_command_geometry` writes its result into caller-owned out-params by value, so likewise there is no pointer into the list to invalidate.
- `lofi_entries_get_command_id` *does* return a `const char *`, but it points at a process-lifetime `&'static CStr` (a `c"..."` literal, not a cache slot), so a mutation never invalidates it — it is effectively exempt. Swift still copies it for uniformity with the genuinely cache-backed accessors.

`set_query` is on the invalidation list — not on the `push_*` list — for a specific reason: the cached `CString`s key off filtered indices, and recomputing the filter can change which underlying entry sits at a given index (or remove an index entirely). A pointer handed out before `set_query` may, after the call, refer to a slot whose `CString` has been dropped because the entry is no longer reachable through the filter. Rather than try to detect which subset of cached pointers survives a query change, every cache clears together on any mutation. The Swift side already copies eagerly, so this conservative invalidation costs nothing in practice and keeps the contract trivially statable: "no mutating call between a `get_*` and the read of its bytes."

`apply_mru` joins the invalidation list too, though its reason is now weaker than `set_query`'s. `apply_mru` no longer reorders the underlying `entries: Vec<Entry>` — it only rebuilds the recency-rank map and recomputes the filter — so the caches, which key off the *underlying* index, would in fact survive the rank-map change intact (no entry moves between positions). But `apply_mru` also recomputes `filter`, which is the same kind of membership/order change `set_query` makes, and the borrow contract is stated against *filtered* indices the caller passed to `get_*`. Clearing all four caches on `apply_mru` keeps the contract uniform with `set_query` — "no mutating call between a `get_*` and the read of its bytes" — rather than carving out a special "this mutation happens to be cache-safe" exception. It is cheaper and more obviously correct than a per-index validity-tracking scheme.

### `desktop_id` policy on macOS (temporary)

On macOS we store the bundle identifier (e.g. `com.apple.Terminal`) verbatim in `Application::desktop_id`. The `.desktop`-suffix invariant from the GNOME platform layer does not apply — on macOS the field is just an opaque stable identifier used as the MRU key and the persistence handle. This is temporary in the sense that once cross-platform MRU lands we may want a more carefully namespaced key (e.g. `macos:com.apple.Terminal`), but for the first macOS slice the bundle id alone is sufficient because there's nothing else writing to the store.

### `rusqlite` bundled SQLite on macOS

`rusqlite`'s `bundled` feature is still on — the macOS Swift code must not also link `libsqlite3.tbd` from the macOS SDK or the link step fails with duplicate-symbol errors on `sqlite3_*`. If you ever need SQLite from Swift on macOS, do it through the Rust core, not directly.

### Header generation paths

Two ways the header gets produced, depending on the driving build system:

- **Bazel** (the macOS path): a `genrule` in `app/core/BUILD.bazel` runs the cbindgen binary (built from the same `Cargo.lock` via `crate_universe`) and writes the header into Bazel's output tree. `build.rs` is *not* invoked.
- **Cargo** (the `cargo build -p lofi-core --features ffi` path, useful for non-Bazel environments): `build.rs` runs cbindgen at compile time and writes `include/lofi_core.h` into the source tree.

The two paths invoke cbindgen differently to handle the `feature = "ffi"` gate on `pub mod ffi`:

- The Bazel `genrule` passes a single source file (`src/lib.rs`) to the cbindgen CLI, which selects cbindgen's file-mode parser. File-mode walks `mod` declarations on disk without ever calling `cargo metadata`, so the action is hermetic (no `~/.cargo/registry`, no network). Cbindgen still records the `#[cfg(feature = "ffi")]` on items it discovers — but with no `[defines]` mapping in `cbindgen.toml`, `to_condition` returns `None` and the items are emitted unconditionally. That matches reality: Bazel's `rust_static_library` for `lofi_core` already pins `crate_features = ["ffi"]`, so the actual `.a` always exports these symbols, and an unconditional C declaration matches the linker surface.
- The Cargo path calls `cbindgen::Builder::with_crate(&crate_dir)` from `build.rs`, which internally shells out to `cargo metadata --all-features`. That gives cbindgen full feature info and the items emit unconditionally for the same reason. The `ffi` feature toggle only gates whether `build.rs` runs cbindgen at all (so the Linux `cargo build` path is a pure no-op).

The cbindgen file-mode path emits a `Missing [defines] entry for "feature = ffi"` warning per discovered item. This is expected; see the comment block above the `lofi_core_header` genrule in `BUILD.bazel`.

### How the FFI integration tests link the symbols

The integration test in `tests/ffi.rs` reaches each FFI function through an `extern "C"` declaration. With no Rust-side reference into `lofi_core::*`, rustc would drop the rlib from the linker's input list and the `lofi_entries_*` symbols would come out undefined. The test file pulls the rlib in explicitly with `extern crate lofi_core as _;` at the top — works under both `bazel test //app/core:ffi_test` and `cargo test -p lofi-core --features ffi`. No nested staticlib build, no `rustc-link-arg-tests` directive, no out-of-tree target directory.

The MRU integration tests in `tests/mru.rs` use the public crate API directly (`use lofi_core::{MruStore, EntryRef}`), so they need none of that link-forcing — `//app/core:mru_test` is an ordinary `rust_test`. They open the SQLite file directly to write a malformed row, so the Bazel target lists `@crates//:rusqlite` explicitly even though it's already a dependency of the library under test: Cargo exposes a crate's normal deps to its integration tests automatically, Bazel does not.

## Tests, clippy, and rustfmt

How to run the checks on each platform (Linux Cargo vs macOS Bazel) lives in [app/README.md](../README.md#checks). This section covers only how the Bazel (macOS) targets are wired and why.

Bazel only sees what it builds, which is `core` (the `linux` crate is Linux-only — gtk4/libadwaita/gtk4-layer-shell — and has no Bazel target). And unlike Cargo, Bazel needs every test file spelled out as a target, with only files belonging to a declared target reachable by the clippy/rustfmt gates. The two integration test files each get a `rust_test` target — `:ffi_test` and `:mru_test` — and the inline `#[cfg(test)]` modules under `src/**/*.rs` (in `matcher.rs`, `lib.rs`, `commands.rs`, `mru.rs`) get one more — `:lofi_core_lib_test`, a `rust_test` with `crate = ":lofi_core_rlib"` that rebuilds the library with `--test --cfg test` so every inline `#[test]` is visible to Bazel. Without that target the inline cases would run under `cargo test` but be invisible to Bazel — and so escape the clippy gate, which only lints what it builds. The gates list the library plus every test target:

- `:clippy` (`rust_clippy`) runs clippy over `:lofi_core_rlib`, `:lofi_core_lib_test`, `:ffi_test`, and `:mru_test` with warnings promoted to errors (rules_rust's default for an explicit `rust_clippy` target). `:lofi_core_lib_test` is listed in addition to `:lofi_core_rlib` because clippy on the rlib alone runs without `--cfg test` and so does not lint `#[cfg(test)]` modules — the inline test code is only linted via the `--test` rebuild that target wraps. `testonly` because three of its deps are tests, and `:lofi_core` (the staticlib) is omitted because it compiles the same sources with the same features as the rlib — identical diagnostics, double the work.
- `:rustfmt` (`rustfmt_test`) is a non-mutating format check over the same four targets. Listing the library covers `src/**`; the two integration test targets cover `tests/ffi.rs` and `tests/mru.rs`. `:lofi_core_lib_test` reuses the library's `srcs` and contributes no new files, but is listed for symmetry with the clippy gate.

`bazelisk test //app/...` builds and runs all of it in one command — compile, clippy, rustfmt, and the unit/integration tests — because `:clippy` is a (non-test) target in the pattern and Bazel builds matched non-test targets by default. clippy and rustfmt are the rules_rust toolchain's own binaries, so this reuses the exact toolchain Bazel builds with — no parallel cargo/rustup install to keep in sync.
