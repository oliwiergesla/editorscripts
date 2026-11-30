# AGENTS.md

This file provides guidance to AI coding agents (Claude Code, Codex, Cursor, and others) working with code in this repository. `CLAUDE.md` is a symlink to this file.

## Overview

This is a collection of Lua scripts for DaVinci Resolve 20 and later that automate timeline operations, media management, and rendering workflows. Scripts are accessed within Resolve via `Workspace → Scripts`.

## Documentation Resources

### Official API Documentation (shipped with Resolve — authoritative, always current)
Every Resolve install ships the current API docs locally; prefer these over any website for API questions:
- **macOS:** `/Library/Application Support/Blackmagic Design/DaVinci Resolve/Developer/Scripting/` — `DaVinciResolveScript.pyi` (the full function reference; Python type stubs, but the same API Lua calls), `README.md` (concepts, settings/property keys, deprecated functions and calling conventions) and `CHANGELOG.md` (API changes per Resolve version — useful for `MIN_RESOLVE` pins). Since Resolve 21.1 the README no longer lists functions, and the changelog omits some additions — the `.pyi` is the only complete list. Installs older than 21.1 ship `README.txt` / `CHANGELOG.txt` instead, with the function list inside the README.
- **Windows:** `%PROGRAMDATA%\Blackmagic Design\DaVinci Resolve\Support\Developer\Scripting\` (same files)
- A local gitignored snapshot of these files may exist outside this repo. It is convenient to read, but compare it with the shipped files before trusting it: use `diff`, not the README's `Last Updated:` line, which does not always change when the text does. A stale snapshot silently hides newly added APIs, so prefer the shipped files above whenever they differ.
- Official example scripts live in `Examples/` next to the README — occasionally useful for API usage the docs describe tersely (their code style predates this repo's conventions; don't pattern-match from them).

### UI Manager Documentation
The files above do not cover the Fusion UIManager (`ui`, `dispatcher`, dialogs). No single source is complete, so read them in this order:
- **`README.txt` in `Workflow Integrations/`** (shipped, the folder beside `Scripting/`) — its UIManager sections cover what the stubs leave out: the `UIDispatcher` functions, `HGroup`/`VGroup`/gaps and `Weight`, the event names per element, the keys an event handler receives, and the `Events` attribute. It also lists the main attributes and functions per element, with arguments. It is an introduction, not a full list, and has no Timer or Stack.
- **`ui_api.pyi`** — type stubs served by the MCP server inside the Resolve app (`ResolveMCP`, tool `get_scripting_api`); not on disk. The fullest list of element functions and attributes, Timer and Stack included, but names only: most entries carry no arguments, types or description, so an empty argument list means "not documented", not "takes none". It has no events, no `UIDispatcher` and no layout elements.
- **Unofficial website** (written for Resolve 17; many entries are marked untested) — the same lists as the shipped README, with a one-line Python example per function. Use it only for an argument form the two sources above leave open, and never for the Resolve API itself: https://resolvedevdoc.readthedocs.io/en/latest/UI_elements_func.html
- None of them lists `WindowFlags` values or says which attributes Resolve ignores. For those, the UI Rules below and `ui.lua` are the reference, and they win when a source disagrees with them.

### Project Structure
```
editorscripts/
├── .claude/                     # Claude configuration
├── assets/                      # README and docs images
├── build.sh                     # Build pipeline (bundle + minify + installer)
├── docs/                        # Per-script user documentation pages
├── src/
│   ├── installer/              # Standalone installer template (no ResolveKit dependency)
│   │   └── tools/             # Utility tools embedded into every installer (dependency-free)
│   ├── lib/
│   │   ├── ResolveKit.lua     # Main utility library (facade)
│   │   └── modules/           # core, timeline, ui, filesystem, media
│   │       ├── docgen/        # Report writers, required by the one script that uses them
│   │       └── time_tracker/  # The parts of the Time Tracker script (see Scripts in Several Files)
│   └── scripts/                # Production scripts (snake_case, flat)
├── tools/                       # Build helpers and dev utilities
└── dist/                        # Built scripts (per-script folders with installer)
```

## Naming Conventions

### Files
- **Scripts** (`src/scripts/`): `snake_case.lua` (e.g., `markers_to_stills.lua`)
- **Main libraries** (`src/lib/`): PascalCase (e.g., `ResolveKit.lua`)
- **Modules** (`src/lib/modules/`): lowercase (e.g., `timeline.lua`, `ui.lua`)
- **Special characters**: Use `Plus`/`Minus` instead of `+`/`-` in filenames

### Code Style
- **Functions & variables**: camelCase (`getSelectedTimelines`, `timelineName`)
- **Constants/config**: UPPER_SNAKE_CASE (`CONFIG`, `DELETE_VIDEO_CLIPS`)
- **Module tables**: PascalCase (`local Core = {}`, `local Timeline = {}`)

## Core Architecture

**ResolveKit.lua** is the foundational library that all scripts import. Read its facade and modules for full API details.

### Standard Script Structure

Every script follows this pattern:
```lua
-- 1. SCRIPT_INFO (always the very first line, no comment needed)
local SCRIPT_INFO = {
    NAME = "My Script",
    VERSION = "0.1.0",
    MIN_RESOLVE = "20.0",
}

-- 2. Header comment block with description and usage
--[[ ... --]]

-- 3. Import ResolveKit
local utils = require("ResolveKit")

-- 4. CONFIG table with constants (if needed)
local CONFIG = { ... }

-- 5. Helper functions (script-specific logic)
local function processTimeline() ... end

-- 6. Main execution block
utils.printHeader(SCRIPT_INFO.NAME .. " v" .. SCRIPT_INFO.VERSION)
local ctx, err = utils.initializeWithUI(SCRIPT_INFO)  -- or utils.initialize(false, SCRIPT_INFO) for console-only
if not ctx then
    utils.printError(err)
    return
end
-- Extract ctx.resolve, ctx.project, ctx.mediaPool, ctx.ui, ctx.dispatcher
```

**SCRIPT_INFO** must be the first line of every script with `NAME`, `VERSION`, and `MIN_RESOLVE` only. New scripts always start at `VERSION = "0.1.0"`. `MIN_RESOLVE` is the minimum Resolve version the script's API calls require (`"major.minor"` or `"major.minor.patch"` string — patch is compared, since Resolve ships APIs in patch releases), enforced at launch: pass the whole `SCRIPT_INFO` table as the last argument to `initialize()`/`initializeWithUI()` (a bare pin string also works; omitting it falls back to `Core.DEFAULT_MIN_RESOLVE`). New scripts start at the current support floor (`"20.0"`) and raise the pin when adopting an API introduced in a newer Resolve. Raising the pin is a **hard block** — every user below it loses the script entirely. For an *optional* improvement (a faster path, a nicer affordance) prefer runtime feature detection and keep the pin where it is; see `Timeline.getTimelineLookup` in `timeline.lua` for the pattern, and `stepLoopSupported` in `ui.lua` for the memoized-probe precedent. Reserve a pin raise for APIs the script genuinely cannot work without. On any init failure, `initializeWithUI` also shows an on-screen error dialog titled with `SCRIPT_INFO.NAME` (console-only `initialize()` deliberately stays silent for headless/StreamDeck flows) — scripts still `printError(err)` and return as usual.

**Window titles** must always use `SCRIPT_INFO.NAME`. **Console headers** (`printHeader`) must always use `SCRIPT_INFO.NAME .. " v" .. SCRIPT_INFO.VERSION`.

### Error Handling Convention

Functions return `value, nil` on success and `nil, "error message"` on failure. Always nil-check with early return.

### Script Data Files

All runtime files a script generates (settings, state, undo data, logs, launchers) go in hidden folders **next to the script itself** — never in `$HOME`:
- `.data/` for state/settings/logs — get the path via `utils.getDataDir()` (create with `utils.createDirectory` before writing)
- `.bin/` for generated launchers (the files Stream Deck buttons run)

A scratch folder inside a folder the user chose (thumbnails for a report) is claimed with `utils.createNewDirectory`, which is true only when that call made the folder; `utils.createDirectory` is also true for one that was already there. Try another name when the claim is refused, keep the folder until the run ends, and remove only the files the run wrote. Two runs into the same folder then never share one.

`utils.writeFileAtomic` never removes the file it replaces. On Windows the replacement is one `MoveFileExA` call; without `ffi` the old file is moved to `<name>.editorscripts-old` and back when the new one cannot take its place. If it cannot be moved back either, it stays under that name, the error names it, and the next read or write puts it back (`restoreAside`). That copy is only ever removed while the file exists under its own name. The installer has its own copy of this logic (`replaceFile`): change both together.

Rationale: uninstalling = deleting one folder. Installs are per-user on both platforms (Resolve maps `Scripts:/` to `~/Library` on macOS and `%APPDATA%` on Windows), so StreamDeck commands that embed install paths must be re-copied per machine/account. The dot prefix keeps the folders out of Resolve's Scripts menu (which builds submenus from subfolders) and Finder. Name files with a script-specific prefix (e.g. `renamer_undo.json`, `node_toggle.log`) since all installed scripts share one `.data` folder. User-directed output files (exports, stills) go wherever the user chooses — this convention is only for internal bookkeeping. Time Tracker's daily logs are output, not bookkeeping: they go to a default folder in the user's Documents (`Resolve Time Tracker`) until the user picks another in its Settings window, so removing the scripts never removes the logged hours.

## DaVinci Resolve API Patterns

### Object Hierarchy
```lua
Resolve()
  → resolve
    → GetProjectManager() → projectManager
      → GetCurrentProject() → project
        → GetMediaPool() → mediaPool
        → GetCurrentTimeline() → timeline
        → GetTimelineCount(), GetTimelineByIndex(i)
    → Fusion() → fusion  -- Required for UI dialogs only

mediaPoolItem → GetTimeline() → timeline   -- Resolve 21.0.4+; nil if not a timeline
timeline      → GetMediaPoolItem() → mediaPoolItem   -- the reverse direction
```

### Media Pool Selection

Most batch scripts use `utils.getSelectedTimelines(project, mediaPool)` which returns a list of `{timeline, name, clipItem}` tables. See `timeline.lua` for the full API.

**Never resolve a Media Pool item to its Timeline by enumerating `GetTimelineByIndex`.** Use `utils.getSelectedTimelines`, or `utils.getTimelineLookup(project, forceLegacy, sampleItem)` when you need the mapping outside the selection flow. On Resolve 21.0.4+ it returns a direct `MediaPoolItem:GetTimeline()` call with no project scan; below that it falls back to an incremental UniqueId scan. Enumerating by hand costs ~0.29 ms per timeline in the project on *every* lookup (measured August 2026, macOS) and pointlessly re-pays that on installs that no longer need it. A lookup is valid for **one operation only** — never hold one across UI events or for a dialog's lifetime, or the legacy path will hand back timelines that have since been renamed or deleted.

Timeline-item selection (what the user selected *on the timeline*) is `timeline:GetSelectedClips()`, Resolve 21.0.4+ only. It returns video and audio items in arbitrary order — sort by `GetStart()` if order matters — and an empty table when nothing is selected. Not yet adopted anywhere; scripts still use `GetCurrentVideoItem()` (playhead) or walk `GetItemListInTrack`.

### UI Rules (Fusion UIManager)

See `ui.lua` for complete dialog builder functions. Critical non-obvious rules:
- **Never use `Geometry` property** in `disp:AddWindow()` — omitting it enables auto-centering. Set the size after creation instead (footer dialogs: `utils.fitDialogHeight`; others: `win:Resize({w, h})`).
- **Window height must be defined before `win:Show()`** or auto-centering fails. Footer dialogs get it from `utils.fitDialogHeight(win, width)` (see Footer Rules); non-footer dialogs use an explicit `Resize`.
- **Always call `utils.centerDialogOnScreen(dialog, ui, dispatcher)` after the final size (fitDialogHeight/Resize) and immediately before `Show()`.** Implicit auto-centering computes a broken x when Resolve is on a *secondary* display for normal (framed) windows — measured July 2026 on macOS, Resolve 21; only frameless windows (e.g. the installer) auto-center correctly there. The helper uses a tiny frameless probe window as the screen-center oracle (`Show()` positions synchronously — `Pos()` is final before any `RunLoop` — but never paints without event-loop iterations, so the probe is invisible), then explicitly `Move`s the dialog to that center. An explicit pre-Show `Move` sticks; auto-centering does not override it. On any failure it silently falls back to auto-centering. **Never re-center a visible window** (resizing in place is fine, moving one under the user is not) — so `toggleDialogSections`/`fitDialogHeight` re-runs do NOT re-center.
- `win:Move({x,y})` and `win:Pos()` share one global Qt coordinate space (primary display top-left origin, y-down); pair with the frame-inclusive `win:Size()`.
- `FixedX`/`FixedY`/size-policy attributes are silently ignored (verified macOS + Windows, Resolve 21) — there is no policy-based auto-fit; measure and `Resize` instead
- `RecalcLayout()` can only GROW a shown window, never shrink it — to shrink after hiding a section, re-run `utils.fitDialogHeight`
- `win:Size()` includes the window frame (~+20px); element `Size()`/`Pos()` are client coordinates and are the reliable read-backs
- **Never put an `HGap` in a VGroup or a `VGap` in an HGroup** (e.g. as the `or` placeholder of a conditional element). A zero-size gap has maximum size 0 on its axis, and Qt caps a box layout's cross-axis maximum at the smallest child maximum — one axis-mismatched gap squeezes the entire group to its minimum width/height (bit markers_to_stills on Windows, where the `or` branch is taken)
- Use `Weight = 0` for fixed-height elements
- **A `Weight = 0` element in an HGroup that is given a `MinimumSize` is made exactly that wide**, however long its text is: a Label or CheckBox with `MinimumSize = {10, 30}` shows 10 px of its text. Leave `MinimumSize` off text that has to show whole. A row also puts a child lower than itself at its top: to hold one in the middle, wrap it in a `ui:VGroup` between two `ui:VGap(0, 1)`.
- **Restyling a `ui:ComboBox`** (`QComboBox { ... }`, `QComboBox::drop-down { width: N }`, `QComboBox::down-arrow { image: url("<file>") }`): its text gets the width less the padding AND less the drop-down's width, so the padding at the right is only the gap between the text and the arrow. Do not style `QComboBox:hover`: once an entry is picked the menu counts as hovered until the pointer has passed over it again, so that look stays on. `QComboBox:on` (while the list is open) is safe. A stylesheet loads images from files only; `utils.controlImagePath` writes the ones the library carries.
- Always call `win:RecalcLayout()` before `win:Show()` to ensure correct rendering on first display
- Always call `win:Hide()` after `dispatcher:RunLoop()` for cleanup
- Must call `disp:ExitLoop()` to close dialog and resume script execution
- `ComboBox.CurrentIndex` is 0-based (set initial selection with `combo.CurrentIndex = 0`)
- **Token buttons** insert via the native `lineEdit:Insert("{" .. token .. "}")` — it lands at the cursor and replaces any selection. Never append to `.Text` by concatenation; that jumps the token to the end and resets the cursor.
- **Persistent dialogs run processing inside button handlers** (dialog stays open; progress window opens on top) — never ExitLoop-then-process-then-rebuild the dialog. Any handler that calls the Resolve API or opens a progress window/sub-dialog must run via `utils.runWithDialogBusy(dialog, fn, ...)`: it greys out the `DialogContent` group and drops clicks while the event loop is blocked (queued clicks on enabled-looking buttons would otherwise fire after processing), and always re-enables even if `fn` errors. Instant UI-only handlers (token inserts, section toggles, clipboard copy) stay unwrapped.
- **A dialog that stays open follows the open project.** The user switches projects under it, so a handler that works on the project starts with `utils.refreshProject(ctx)` (it sets `ctx.project` and `ctx.mediaPool` to the project open now, or returns `nil, error`) and says on screen when no project is open. Never keep `ctx.project` or `ctx.mediaPool` in a file-level local.
- **Dialogs with several pages use the sidebar layout**: build the body with `utils.createSidebarLayout(ui, {pages = ...})` (the result is the dialog's `MainContent`, followed by the usual `VGap(0, 1)` and footer) and call `utils.wireSidebarPages(win, width, pages, {initial, onShow})` after `applyDialogPlatformAttributes` and BEFORE `fitDialogHeight`. It lays every page out once while the window is hidden and refits the window on each switch. Do not flip page `Hidden` flags yourself.
- **A sidebar dialog with a table uses the fixed-size mode**, the only way a dialog becomes resizable: pass `fixedSize = true` to BOTH `createSidebarLayout` and `wireSidebarPages`. The window then keeps ONE size for every page (the tallest page's), so a page switch never resizes it. `MainContent` takes all the height above the footer: the root is just `createSidebarLayout(...)` and the footer, with NO `ui:VGap(0, 1)`, and `fitDialogHeight` is NOT called (`wireSidebarPages` sizes and locks the window; give it `fallbackHeight`). The page with the table names it as `stretch = { id = <element ID>, height = <px it opens at> }` and builds that element with `Weight = 1` and no maximum height; every other page keeps its content at natural height with empty room below. To let the user drag the window larger, give `wireSidebarPages` the limits (`maxExtraWidth`, `maxExtraHeight`, px over the natural size; `math.huge` for no limit) and call `sidebar.allowResize()` right AFTER `Show()`; the natural size stays the minimum. To reopen at the size the user left, save `sidebar.size()` in the Close handler (client px, read from the root, so it does not drift by the frame) and pass it back as `openSize = {width, height}`; it is clamped to the limits. Never set `DialogContent`'s minimum or maximum by hand. An element shown above the pages (`header`) must start hidden, be laid out once with `utils.prewarmDialogSections` after wiring, and be no taller than the slack between the stretch element's `height` and its own `MinimumSize`, because showing it takes room from that element and not from the window. Every other page must stay shorter than the stretch page by at least the header's height, or showing the header there makes the window grow. Column widths that depend on the window width are set from the window's `Resize` event (`Events = { Resize = true }`), reading the element's `Size()`. `minHeight` gives the window a least height above the tallest page's; the stretch element takes the difference.
- **A fixed-size dialog can do without the sidebar** and put its pages in front itself: from buttons of its own, or because the state the script is in calls for another page. It builds `MainContent` itself in the shape `createSidebarLayout` gives a fixed-size dialog: one hidden group per page (`ID = page.id`, `Weight = 1`), and a page without a stretch element keeps its content in a group named `page.id .. "Body"` (`Weight = 0`) with the spare height outside it. `wireSidebarPages` then sizes the window as above, and the dialog calls `show(index)` itself. A part of a page that starts hidden is laid out with `utils.prewarmDialogSections` while its page is the one in front. See `modules/time_tracker/dialog.lua`.
- **`ui:Tree` as a table**: style it with `STYLES.TREE`, set a row's `Text` before the row joins the tree, and never read or write `item.Font[col]` (it crashes Resolve; color rows with `TextColor[col]`). A script started from the Scripts menu runs in its own process, so every cell written is a round trip to Resolve: add the rows under a parent when it is first opened (`ItemExpanded`) and fold the tail of a long list into one row instead of filling thousands of rows up front. When the set of columns changes between fills, set `tree.ColumnCount` before `SetHeaderLabels` (header labels add columns but never remove one). Several rows can be selected at once with `tree.SelectionMode = "ExtendedSelection"`. For a selection that lets go on a click elsewhere, clear it from the window's `MousePress` event (`Events = { MousePress = true }`): loop over `tree:SelectedItems()` with `pairs`, skip entries that are not items, and set `item.Selected = false`. A click on the table's own blank space does not get there: the table keeps it and the rows stay selected, and with `AlternatingRowColors` that space is striped like rows without being any. For a way to let go inside the table, end the list in real empty rows (`tree:NewItem()` with no text) and clear the selection from `ItemClicked` when the clicked row lies past the list; not in a table that sorts itself, which sorts those rows to the top. Nothing announces a column the user dragged: read the widths back with `tree.ColumnWidth[i]` before a refill and write them again after it, or the refill resets them. To act on the selected rows, trace each selected item back to the row it was built from and check that against the item's own `Text[0]`: by `tree:IndexOfTopLevelItem(item)` (0-based) in a table the script keeps in order, by an ID the row carries (`item:SetData(0, "UserRole", id)`, read back with `item:GetData(0, "UserRole")`) in one that sorts itself. Never go by the text alone where names can repeat, and refuse the action when an item cannot be placed.
- **Sorting a `ui:Tree`**: the table compares the TEXT of its cells, so "10h" lands before "9h". Either keep `SortingEnabled = false` and add the rows already sorted in Lua, or let a click on a heading sort: set `tree.SortingEnabled = false` while the rows go in and `true` after, then `tree:SortByColumn(column, "AscendingOrder" or "DescendingOrder")` for the order it opens with. Switched on, the table first sorts by the heading it was last sorted by, so call `SortByColumn` before `SortingEnabled = true` as well as after. Resolve then sorts on every heading click and draws the arrow, rows and the lines under them alike. Fill such a table with `tree.UpdatesEnabled = false` and set it `true` again afterwards (under `pcall`, so that an error cannot leave the table unpainted), and add the rows in the order it will sort them into: otherwise every refill shows the rows arriving and then jumping into place. The script gets NO event for it and cannot change it: a first click on a heading sorts smallest first, and a second click within the system's double-click time is taken as a double-click and does not sort. So write cells whose text sorts the way their values do: days as `2026-11-03`, and numbers with padding in front, one more for every step a value is shorter than the longest in its column (padding sorts before every digit). The padding shows, as an indent at the left: a cell cannot be set at the right of its column to hide it (`item.TextAlignment[col]` is accepted and changes nothing), and a zero-width character is left out of the comparison, so it cannot stand in. Use as little padding as sorts, and the thinnest that counts: a hair space (U+200A) on macOS, where it compares like a space; a plain space on Windows, where the hair space is not checked. A row with no text sorts first when the smallest comes first and last otherwise. `tree:SortColumn()` gives the sorted column (0-based); the direction is only told by where a known row sits, for which one row with no text and `Hidden = true`, added first, will do. `tree:HeaderItem()` returns nil, so a heading takes no alignment or color of its own. See `modules/time_tracker/dialog.lua`.
- **Keyboard shortcuts in a dialog** come through the window: `Events = { KeyPress = true }`, then compare `ev.Key` with `utils.KEY_CODES` (the Delete key of a Mac keyboard is `BACKSPACE`). Declare it on the window, not on a Tree: the window's handler fires while a Tree has the focus. `ev.Key` is the same with and without Command, so do not test for the modifier. A key that Resolve has a command of its own on (Delete, for one) arrives only until the user clicks a Resolve panel that uses it, such as the timeline: from then on Resolve keeps the key and acts on it there, whichever window is in front, while the Command combination always arrives (macOS, Resolve 21.2). So make the Command combination the shortcut and name it on screen. Guard the handler against a held key repeating. See `modules/time_tracker/dialog.lua`.

### Progress Window Rules

Use `utils.createProgressWindow()` for batch operations. See `ui.lua` for the full API. Key behavioral notes:
- Progress windows show **accumulated status**, not real-time visual updates (single-threaded Lua)
- Always include console output alongside progress window updates
- Use `progress.update()` before AND after each operation for clear status
- Set `isComplete = true` on final update; keep window visible ~2 seconds after completion
- **Cancellable batches**: pass `cancellable = true` and poll `progress.isCancelled()` at the top of the loop — `break`, then fall through to the script's normal finalization (partial results, temp cleanup, summary must still run). The Cancel click is delivered by an event pump inside `progress.update()` (`dispatcher:StepLoop(false)` — undocumented; feature-detected, silently degrades to no button). Pumping delivers ANY queued event, so dialog Close handlers must stay teardown-only (save prefs / ExitLoop), and Cancel/Close handlers must never call ExitLoop for the progress window or call `update()` reentrantly. Only opt in where stopping between items leaves consistent state; one-shot scripts (no RunLoop active) may also opt in — Mode B (pumping with no RunLoop active) was verified live on macOS, July 2026; Windows pending.

### Footer Rules

Use `utils.createFooter(ui, {scriptName, version})`. Key constraints:
- Footer must be **outside** the padded content area (last element in the root VGroup, not inside HGroup padding) to span full width
- Footer must be preceded by `ui:VGap(0, 1)` as the second child of the dialog's root VGroup — the stretch absorbs any surplus window height so the footer stays pinned to the bottom (not in a fixed-size sidebar dialog, where `MainContent` itself fills that height)
- The version text is a flat `ui:Button` (`ID = "FooterVersion"`) dressed as a Label, because a Label never receives clicks. A double-click on it opens Resolve's Console (`utils.showConsole`) — a hidden switch for power users, so it has no hover state and stays out of the user docs. A Button has no double-click event: the handler counts two `Clicked` events within 0.5 s. It is wired inside `utils.applyDialogPlatformAttributes`, so a dialog needs no code for it; never reuse the ID.
- Bottom-edge padding lives inside `createFooter` (`bottomGap`, structurally larger than the divider-to-text `textGap` so the two read as visually identical — label font boxes have more dead space above glyphs than below) — never add per-script gaps below the footer
- **Footer dialogs auto-size**: pin the root VGroup (ID must be `DialogContent`) to width only (`MinimumSize = {w, 0}`, `MaximumSize = {w, 16777215}` — never a fixed height) and call `utils.fitDialogHeight(dialog, CONFIG.DIALOG_WIDTH)` after `applyDialogPlatformAttributes` and BEFORE `Show()`; on `nil` fall back to `Resize` with `CONFIG.DIALOG_FALLBACK_HEIGHT`. Re-run it after any section's `Hidden` flip (it both grows and shrinks). Do not hand-tune window heights or write `calculateWindowHeight`-style pixel math.
- After fitting, `fitDialogHeight` locks `DialogContent` to `Min == Max` — this is what enforces the exact client width (width-only pinning alone lets windows open ~20px narrow) and makes dialogs non-user-resizable (required behavior; the one exception is a fixed-size sidebar dialog, see the fixed-size sidebar rule under UI Rules). The lock is lifted and re-applied on every call.
- **Collapsible sections**: call `utils.prewarmDialogSections(win, {sections...})` BEFORE `Show()` — a never-laid-out widget paints its first visible frame at unpositioned coordinates. Toggle visibility via `utils.toggleDialogSections(win, width, {{element = ..., hidden = ...}})` instead of flipping `Hidden` + `fitDialogHeight` yourself: it predicts the target height and applies the flips + resize in one repaint (flip-then-measure paints one wrong-sized intermediate frame).

## Performance

### Batch API Calls
Always collect items then process in a single API call. Never call `timeline:DeleteClips({clip})` inside a loop — collect all clips first, then call `timeline:DeleteClips(allClips)` once.

### Mutating-Call UI Tick
In a loop, single mutating calls (`AddMarker`, `DeleteMarkerAtFrame`, per-item `DeleteClips`, changed-value `SetSetting`, `SetName`) cost about one display refresh each: ~16.6 ms median on a 60 Hz display, while the same calls' minimums are sub-ms. Per-item loops therefore cap at ~60 ops/sec; batch APIs pay that once (batch `DeleteClips` ~0.1 ms/item; `DeleteMarkersByColor("All")` clears any count in ~1 ms). This is the *why* behind the Batch API Calls rule. Measured July 2026 (macOS, Resolve 21, local project).

A mutating call also returns before Resolve has finished, and the next API call, read or write, waits for the rest. So time a whole sequence, never one call: a lone write after a pause can cost far less (a settled resolution write measured 5 ms), and removing a call can make the one after it slower.

### Caching for Lookups
Build hash tables for O(1) access instead of repeated iteration — see `renamer.lua`'s `clipsByUniqueId` undo map. Scope the cache to one operation unless the keys are provably stable; caches held across UI events go stale when the user edits the project underneath them.

### Full-Dict Property Reads
`clip:GetClipProperty()` with no argument returns the full property dict (~260 keys) in one call; `GetMetadata()` and `GetSetting()` have the same no-arg form. Measured July 2026 (macOS, local project): a single-key read is ~0.08–0.15 ms, the full dict ~0.45 ms — **break-even at ~3 keys**. Reading **3+ properties from the same clip: take one no-arg snapshot and index it** (keys match the per-key names); at 1–2 properties keep per-key reads — they're faster. Exception: `GetMetadata()`'s no-arg dict costs the same as one single-key read (~0.1 ms) — snapshot at 2+ metadata keys, always. Keep the same `or ""` / nil fallbacks on dict lookups that a per-key read would need, and guard the snapshot itself (`GetClipProperty() or {}`).

### Deprecated Call Forms
Since Resolve 21.1 the official README lists `GetSetting`/`SetSetting`, `GetProperty`/`SetProperty` and the single-key `GetClipProperty(name)`/`GetMetadata(name)` as deprecated, in favor of `GetSettings`/`SetSettings`, `GetProperties`/`SetProperties` and the no-argument dict reads. They still work, and scripts keep them: never convert a call only to clear a deprecation. A script pinned to `"20.0"` must feature-detect a replacement before calling it, and for 1–2 keys the single-key read is the faster one (above).

### Batch AppendToTimeline
Batch `mediaPool:AppendToTimeline()` calls in groups of 100-200 clips (200 on macOS/Linux, 100 on Windows). Measured July 2026 (macOS): chunk size 25–400 makes little difference — per-clip cost is dominated by how full the timeline already is (~0.9 ms near-empty, ~4.3 ms at ~1150 items), so very large builds slow down as they grow regardless of chunking.

### `setCurrentTimeline()` Classification

**NEVER use `setCurrentTimeline()` unless absolutely necessary.** A switch costs ~130 ms (empty timeline) to ~190 ms (~1150 items) — as much as ~8 mutating calls or ~1300 batch-deleted clips (measured July 2026, macOS).

**DON'T require** `setCurrentTimeline`:
- `SetSetting()` / `GetSetting()`, `ClearMarkInOut()` / `SetMarkInOut()`
- `GetItemListInTrack()`, `GetTrackCount()`, `GetMarkers()`, `AddMarker()` / `DeleteMarkerAtFrame()` / `DeleteMarkersByColor()`
- `DuplicateTimeline()` — works on a non-current source, but see Timeline Lifecycle: the duplicate BECOMES the current timeline
- `AddTrack()` — works on non-current timelines and is ~30x faster there (0.3 ms vs 11.5 ms while current)
- Most read-only operations

**DO require**:
- `DeleteClips()` — silently no-ops and returns false on a non-current timeline. Optimize by checking for clips first, only switch UI if clips exist.
- `DeleteTrack()` — silently returns false on a non-current timeline
- Rendering operations, loading presets/templates, some color grading, viewer interactions

### General
- Never iterate all project timelines inside another loop
- Cache `string.rep()` results if generating same separators repeatedly
- Use `utils.sleep(n)` for cross-platform delays (not `os.execute('sleep n')`)
- `SetSetting()` has a built-in no-change fast path (a same-value write is ~0.17 ms; a real change costs 5–19 ms depending on what ran just before) — never build manual diff-before-write for settings

## Timeline Naming Conventions

Scripts use pattern-based naming: a resolution suffix (`_1080x1920`) and a version suffix (`_V1`), in either order at the end of the name. Example: `MyVideo_1080x1920_V2`. See `timeline.lua` for name manipulation utilities.

## Common Pitfalls

### Timeline Clips
- Always check `GetClipEnabled()` — disabled clips should often be filtered
- `GetEnd()` returns the frame **AFTER** the last frame — subtract 1 for actual last visible frame

### Markers
- `AddMarker` rejects by **returning false**, never by erroring — a bare `pcall` wrapper reports success anyway; always check the return value
- Rejected: empty name, duration < 1, negative frames, occupied frames. Silently ACCEPTED: frames beyond the timeline end — clamp frames yourself or markers land invisibly past the end
- There is no batch add (~17 ms per marker, flat to 1000+); `DeleteMarkersByColor("All")` is the only bulk marker operation (~1 ms for any count)

### File Paths
- Always sanitize: `utils.sanitizeFilename(name)` replaces illegal characters
- Check uniqueness: `utils.getUniqueFilePath(dir, filename)` appends `_1`, `_2`, etc.
- Remove trailing slashes from directory paths before use

### Resolution Detection
- **DO NOT** parse resolution from timeline name — names can be outdated
- **DO** read from `timeline:GetSetting("timelineResolutionWidth")` / `"timelineResolutionHeight"`

### Media Pool Bins
- **DO NOT** resolve a bin by recursing the tree and taking the first name match — a same-named bin nested in an unrelated branch wins silently
- **DO** scope name lookups to direct children of a known parent (`GetSubFolderList()` scan, e.g. `utils.getBin`) and compare folders by `GetUniqueId()` — Resolve allows duplicate bin names and `AddSubFolder` does not enforce uniqueness. `GetParentFolder` (on `Folder` and `MediaPoolItem`) recovers parentage only on Resolve 21.1.2+: feature-detect it and leave the pin where it is

### UI Dialogs
- Modal dialogs block execution — design multi-step flows carefully

### `dofile()` Global Isolation
- Resolve's `dofile()` isolates global variables — globals set before `dofile()` are **not visible** inside the loaded file
- `rawget(_G, ...)` also fails
- **Use `package.<flag>`** instead to pass flags between scripts (e.g., `package._MY_MODULE_FLAG = true`)

## Testing New Scripts

1. Test with timelines of different resolutions (1080x1920, 3840x2160, 4096x2160)
2. Test with empty Media Pool selections (should show helpful error)
3. Test with offline media (if script touches media files)
4. Test file operations on different devices (cross-device move scenario)
5. Test with special characters in timeline/file names
6. Test with long file paths

## Adding New Scripts

1. Place it in `src/scripts/` (production scripts, built to `dist/`); build helpers and dev utilities go in `tools/`.
2. Follow the Standard Script Structure above.

Experiments, private scripts and retired scripts are kept outside this repo. `personal/` and `sandbox/` are gitignored for local copies, and `build.sh` also builds a local `personal/` when one is present.

### Script Lifecycle
- **New script:** Develop it outside `src/scripts/`, move it in when ready
- **Release:** Build from `src/scripts/` to `dist/` using `./build.sh`
- **Retired:** Remove it from `src/scripts/`; installed copies stay (see All-in-one installer)

### Version Bumps
Never bump `SCRIPT_INFO.VERSION` automatically. Versions are bumped manually when publishing for release.

## Build Pipeline

```bash
./build.sh                          # Build all scripts + the suite installer
./build.sh markers_to_stills      # Build only this script (by source filename, no .lua)
```

Pipeline: `luabundler` (bundle) → break the entry tail call → `luasrcdiet --basic` (minify) → prepend copyright → generate installer → `dist/`.

`build.sh` exits non-zero when a script fails, when the all-in-one installer fails, or when nothing was built (a filter that matches no script). A full build removes the all-in-one installer of the current `SUITE_VERSION` before anything else (ahead of the dependency check and the tools), moves the new one into `dist/` only after `verify` passes, and fails when that file is not in `dist/` at the end, so a build that stops anywhere never leaves an installer under the release's name. Keep the removal ahead of every step that can fail. A step added to `build_script`, `build_suite` or a function they call must check its own exit status (`|| return 1`): they run inside an `if`, where `set -e` does not apply.

**The bundle's entry invocation must never be a tail call.** LuaJIT tail calls replace the caller's stack frame, so luabundler's closing `return __bundle_require("__root")` erases the main chunk from the call stack — which blinds ResolveKit's `getScriptPath()` stack walk in every bundled build while dev copies keep working. build.sh rewrites the footer to a local-then-return; keep that step intact when touching the pipeline.

Scripts are auto-discovered from `src/scripts/` and `personal/` (non-recursive); NAME and VERSION are extracted from the `SCRIPT_INFO` block in each file's first 10 lines. No registration needed.

Source files use `snake_case`. Dist artifacts are lowercase kebab-case (`kebab_name()` in build.sh: lowercased, spaces become hyphens, dots dropped, `+` becomes `plus`): the folder is the tool name only with NO version (`markers-to-stills/`); files are name-version-type — `markers-to-stills-v1.0.2.lua` and `markers-to-stills-v1.0.2-installer.lua` — each script keeping its own `SCRIPT_INFO.VERSION` (never unify versions across scripts). Display names with spaces are only written at install time (the embedded install `filename` keeps them — never kebab those), where they read cleanly in the Workspace menu. Resolve menu path: `Workspace > Scripts > EditorScripts > <Display Name>`.

**All-in-one installer:** A full `./build.sh` run also generates `dist/editorscripts/editorscripts-v<SUITE_VERSION>-installer.lua` (`SUITE_NAME`/`SUITE_VERSION` in build.sh) — one installer embedding every production script from `src/scripts/` (not `personal/`). This is the ONLY publicly distributed artifact (suite-only distribution; per-script installers are built for dev but not published). It opens with the classic Install/Cancel window plus a Custom Installation button that reveals per-script checkboxes with live status (Not installed / Update available / Needs repair / Up to date). Suite installs never downgrade: a script whose installed `VERSION` literal is higher than the embedded one is skipped, and so is one with the same version and the same contents. The same version with different contents (cut short, edited, another build under that number) is written again and reported as repaired (single-script installers keep always-overwriting). Every script and tool is written to a temporary file beside its destination, read back and compared, and only then put in its place, so a write that fails leaves the installed file as it was; keep that order when touching `writeFileChecked`. `SUITE_VERSION` in build.sh is bumped manually when publishing. Filtered builds (`./build.sh <script>`) do NOT regenerate the suite — run a full build before publishing. Removing a script from `src/scripts/` drops it from future suites but never uninstalls installed copies. The template and both installer flavors share one file: `SCRIPTS` has one entry for single-script installers, many for the suite (`IS_SUITE` dispatch).

**Shared ending:** every built script ends in the same bytes (the bundled library), so the all-in-one installer stores that ending once (`COMMON_TAIL` in the template) and each script as its own beginning (`prefix`). A loop at the top of the installer joins the two back into `content` before anything is installed. `tools/suite_payload.lua split` makes the cut, and `verify` runs on every installer build.sh writes: the script an installer would write must equal the standalone dist script plus the one newline the template's long string adds. If the scripts stop sharing an ending that holds the library, build.sh warns and embeds them whole, as a single-script installer does. `verify` runs everything above the template's `ENVIRONMENT CHECK` banner outside Resolve, so keep Fusion globals out of that part.

**Installer constraint:** Do NOT use ResolveKit in the installer template — it runs before the script is installed. The installer runs in the Fusion Console environment (`app`, `fusion`, `bmd` globals). See `src/installer/installer_template.lua` for details. The `{{SCRIPTS_TABLE}}` placeholder is filled by build.sh's `generate_scripts_fragment()` and embedded via `tools/embed_content.lua` with the `raw:` prefix (the fragment legitimately contains the `]=====]` long-string delimiter; script/tool payloads keep the delimiter safety check).

**Utility tools:** Scripts in `src/installer/tools/` are embedded into every installer and installed to `EditorScripts/Tools/` (shown as a `Tools` submenu in Resolve). They must be dependency-free (no ResolveKit, no `require` — they're minified but not bundled) and use display-name filenames on install. The installer compares against the installed file's `VERSION = "..."` literal and writes a tool when it is missing, older, or the same version with different contents (never downgrades). A tool that cannot be written never fails the scripts, but the result view names it. Register new tools in build.sh's `TOOL_SOURCES` and add a matching `{{TOOLn_*}}` entry to the template's `TOOLS` table.

## Extending ResolveKit

When adding new utility functions:
1. Add to the appropriate module in `lib/modules/` (read module headers for scope)
2. Export via the `ResolveKit.lua` facade
3. Follow conventions: `value, error` return pairs, section comments, inline docs

A module that only one script needs stays off the facade, because everything the facade requires is bundled into every script. The script requires it itself, **below** its `require("ResolveKit")` line (`local XlsxWriter = require("modules.docgen.xlsxwriter")`, see `marker_reports.lua`). luabundler bundles a file's requires last to first, so that order keeps the library at the end of the built script, which is the part the all-in-one installer stores once.

### Scripts in Several Files

A script too large for one file keeps its parts in `src/lib/modules/<script_name>/`, never in `src/scripts/` (a folder there becomes a submenu in Resolve and is not on the build's search path). The entry script in `src/scripts/` keeps `SCRIPT_INFO`, the header comment and the main block, and requires its parts below its `require("ResolveKit")` line. The built script is still one file. See `time_tracker.lua` and `modules/time_tracker/`.

- **Only the entry script writes `require("ResolveKit")`.** luabundler places a module where it first meets a literal `require`, depth first. A part that named the library would pull it ahead of the script's other parts, the built scripts would stop sharing their ending, and the all-in-one installer would embed every script whole again (build.sh only warns: check its `Shared ending` line after touching a script's requires). One part fetches the library through another name for `require` (`local fromBundle = require`) and exports it; the other parts take it from that part.
- **A part always returns a table.** A `nil` return reads back as `true` under Lua's own `require` and runs the file again under the bundle's, so a value that can be `nil` is a field of the table.
- A name from another part is written `Part.name`, with file-level aliases only for the few names used everywhere (`utils`, `CONFIG`). Each part ends in one export table. A script-level local that is assigned again later is exported after its last assignment, and never assigned from inside a function: the other parts hold the value the table had when they read it.
- **Code that must not ship is loaded with `pcall(require, "modules.<script_name>.<file>")`**, never a literal `require("...")`, so the bundler leaves it out (the same reason `ffi` is loaded that way). Time Tracker's self-test is the example: it requires nothing itself and is handed the parts the entry script loaded, so it checks the code that started it. Run it with the library on the path, on the source (`LUA_PATH="<repo>/src/lib/?.lua;;" fuscript src/scripts/time_tracker.lua selftest`) and on a built script (`LUA_PATH="<repo>/src/lib/?.lua;;" fuscript <built script> selftest`); without that path the source does not find `ResolveKit` outside Resolve, and a built script says the self-test is not part of the build.
- LuaJIT's limits count per file: 200 script-level locals, 196 once bundled (the bundler wraps each file in a function with four parameters), and 60 upvalues per function. A source file that loads proves nothing about the first: run the built script.

## Undocumented / Lesser-Known API Notes

### Marker/Flag vs Clip Color Palettes (different sets!)
Markers/flags and clip colors use two **different** 16-color palettes; the stubs list them in Resolve's menu order as `MarkerColor`/`FlagColor` and `ClipColor`. Never share one color list between them: only Yellow, Green, Blue, Purple and Pink exist in both, there is **no Orange marker/flag** and **no Red or Cyan clip color**, and a name from the wrong palette silently fails or never matches when filtering.

### Framerate Setting Gotcha
`timeline:SetSetting("timelineFrameRate", value)` takes the truncated integer as a string, and nothing else:
- 23.976 → `"23"`, 29.97 → `"29"`, 59.94 → `"59"`, 119.88 → `"119"`; whole rates as they are (`"24"`, `"25"`, `"30"`, `"50"`, `"60"`). The setting reads back as the full number (23.976).
- Refused (returns false, nothing changes): the decimal strings and the `" DF"` suffix that the official README and stubs give (`"23.976"`, `"29.97"`, `"29.97 DF"`, `"29 DF"`). `SetSettings` refuses the same values.
- Drop frame is a separate key, `timelineDropFrameTimecode` (`"1"` or `"0"`). Switching it on is accepted at 29.97, 59.94 and 119.88 and refused at 23.976, 24, 25, 30 and 60. The flag stays stored through a frame rate change and applies again at the next of those three rates, so write it explicitly after setting one of them.
- On a drop-frame timeline the frame rate still reads back as the plain number: only `timelineDropFrameTimecode` and the `;` in `GetStartTimecode()` show it.

Measured November 2026 (macOS, Resolve 21.2, an empty timeline with `useCustomSettings` on; the project-level setting was not checked).

### Timeline Lifecycle (Create / Duplicate / Delete)
- `mediaPool:CreateEmptyTimeline(name)` (~80 ms) creates the timeline in the CURRENT media pool folder and switches the current timeline to it — save/restore both around scripted creation
- `DuplicateTimeline` works on a non-current source, **but the duplicate becomes the current timeline** — every call in a duplication loop embeds an implicit ~130–190 ms switch and leaves the user parked on the last duplicate; restore the saved current timeline after duplication batches
- `mediaPool:DeleteTimelines([timelines])` deletes in one batched call

### Cloud/Server Project Detection
`projectManager:GetCurrentDatabase()` carries an `IpAddress` only for a server or cloud database. Those projects need longer delays between API calls (~+2s).

### SRT Subtitle Import Workflow
1. Generate SRT file
2. `mediaPool:ImportMedia({srtPath})` to import
3. `timeline:AddTrack("subtitle")` to add subtitle track
4. Disable other subtitle tracks, enable new one
5. `mediaPool:AppendToTimeline({{mediaPoolItem=srtItem, startFrame=..., recordFrame=...}})` to place
6. `mediaPool:DeleteClips({srtItem})` to cleanup media pool

### Render Preset XML Round-Trip
`resolve:ImportRenderPreset(xmlFilePath)` imports a preset from XML (can write XML to a temp file and import programmatically); `resolve:ExportRenderPreset(presetName, folder)` exports one, writing `<PresetName>.xml` into the given FOLDER. There is no `GetRenderSettings()` — exporting and parsing the XML's `ExtraInfoMap` (`h264_datarate`, `h264_passes`, `aud_rate`) is the only way to read a preset's encode values.

### Render Settings Are Sticky Across Jobs
`SetRenderSettings` MERGES onto the project's current render settings: any key you don't pass keeps its last-set value for the next `AddRenderJob`, and `LoadRenderPreset` does NOT clear previously overridden keys — a batch mixing per-job overrides (`VideoQuality`, `MultiPassEncode`) must restate them on every job or they leak into later jobs. `EncodeBitrate` is not a supported key (use `VideoQuality`). Resolve 21.0.4 added three more sticky keys worth restating in any script that renders a mark in/out range: `UseFullExtents` (Bool), `AddFrameHandles` (int), and `DataBurnIn` (string, e.g. `"Same as project"` / `"None"`). `UseFullExtents` is the dangerous one — if it is left on from a previous job or from the Deliver page UI, it silently overrides `MarkIn`/`MarkOut` and renders the whole timeline.

### Resolve Heartbeat Check
`resolve:GetProductName()` returns nil if the Resolve connection is lost. Good heartbeat check for long-running scripts.

### GetCurrentPage Returns Nothing During a Render
`resolve:GetCurrentPage()` returns nil for as long as a render is in progress, and for the odd single call in between (measured on a 5 s poll over eight weeks of logs, macOS, Resolve 21). A script that samples the page keeps the last page it was given instead of recording none. See `namedOr` in `modules/time_tracker/logger.lua`.

### Dialog Window Flags (platform-dependent)
On macOS, `Tool = true` + `SetAttribute('WA_MacAlwaysShowToolWindow', true)` keeps the window floating above Resolve (`Window = true` does NOT float there). On Windows/Linux, Tool windows get no taskbar entry and a non-standard frame (thin title bar, no minimize/maximize) — use a regular `Window = true` instead (no `WindowStaysOnTopHint`). Never hand-roll this: use `utils.getDialogFlags()` for `WindowFlags` and call `utils.applyDialogPlatformAttributes(dialog)` after `AddWindow`. The installer template has dependency-free copies (`dialogWindowFlags()` / `applyDialogPlatformAttributes()`) — keep them in sync with `ui.lua`.
