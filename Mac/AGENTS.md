# Develop and run Leaf on macOS

Read [AGENTS.md](../AGENTS.md) at the project root. Run commands there. Use macOS 13 or newer with Xcode or Xcode Command Line Tools. Check availability with `xcrun --find clang++`. If needed, install with `xcode-select --install` and let installation finish.

## Run standalone

Quit a running Leaf with ⌘Q before rebuilding. A launch can otherwise bring an older process forward. The default build and `--standalone` produce the same mode.

```bash
bash build.sh --standalone && open build/Leaf.app
```

The script runs the portable suite, prepares the bundle, removes the service declaration in standalone mode, validates the plist, draws the icon with `Mac/Icon.mm`, compiles `Mac/Leaf.mm` against Cocoa, Quartz and UniformTypeIdentifiers, signs locally and verifies the signature. Check that a window opens with a centered title, tab strip, editable address, bookmarks, folder listing and status line. Use ⌘L to open a test folder. Follow [Tests/AGENTS.md](../Tests/AGENTS.md) to verify interaction.

If the window fails to appear, quit any running copy and launch the executable in the foreground to capture diagnostics.

```bash
./build/Leaf.app/Contents/MacOS/Leaf
```

## Optional Finder service

Use this mode when testing integration. It adds an explicit command for selected folders. It leaves Finder as the ordinary folder handler.

```bash
bash build.sh --finder && open build/Leaf.app
```

Inspect the generated bundle after each mode, before switching builds.

```bash
plutil -lint build/Leaf.app/Contents/Info.plist
plutil -p build/Leaf.app/Contents/Info.plist
codesign --verify --strict build/Leaf.app
```

1. Check `NSServices` in the built plist. Standalone should omit it. Finder mode should declare `Open in Leaf`, `public.folder`, `com.apple.finder` and `openInLeaf`. The source plist includes the declaration in both cases.
2. For registration testing, quit Leaf and move the Finder build to the test account's Applications folder. Launch it there. Check for an existing installation first and avoid replacing a user's copy. Moving the bundle changes its launch path.
3. In Finder, select two test folders. Choose **Finder → Services → Open in Leaf**. Verify one new tab per selected folder. Repeat after quitting Leaf. Existing tabs may also be restored. Confirm that ordinary double-clicks still use Finder.
4. If the service is missing, check the installed bundle's plist and **System Settings → Keyboard → Keyboard Shortcuts → Services**. Check for duplicate copies. Registration may need a fresh login.
5. To return to standalone, quit the test copy, remove only the installation created for this test and run the standalone command. Rebuilding in the project leaves an installed copy unchanged.

## Edit the native layer

- The content view runs under a transparent title bar and Leaf draws its own title. `makeWindow` places each row by its distance from the top. Take greys from `shade` so light and dark appearance both work.
- `TabView` draws one tab. `layoutTabs` sizes tabs to the strip. Tab and middle-click actions are deferred with `sendLater` because `drawStrips` rebuilds those views.
- Table columns must add up to the list width. Otherwise the Name column stops following window resizes.
- `menuNeedsUpdate:` builds the list's right-click menu. It covers the clicked row, the whole selection when that row is part of it, or the current folder on empty space. `targets:` resolves the items for menu entries and shortcuts alike.
- File operations go through `freeURL`, `trashItemAtURL` and `leaf::validName`. Never call an API that deletes or overwrites. Report failures with `warn:details:` and reload through `changed:select:title:problems:`.
- `TabView` tracks a press in its own event loop. A press that stays put selects. One that travels reorders through `moveTab:`. Keep tab positions at multiples of the tab width plus gap, because the drag derives its slot from them.
- A `LeafButton` with a `moveAction` reorders the same way. Bookmarks differ in width, so a neighbor is passed when the dragged button's leading edge crosses that neighbor's resting middle. `moveMark:` applies the result.
- Drops are decided in one place. `dropKind:into:` picks move, copy or nothing and `acceptDrop:into:` hands the work to `transfer:to:moving:`, which paste also uses. The list, each `TabView` and both `StripView` strips call them.
- A real drag session cannot be scripted. Test drops by calling the table's drop delegate or a view's dragging methods with a stand-in for `NSDraggingInfo`.
- Settings apply at once through `applySettings`, which also moves the list when the bookmarks bar hides. A control in the Settings window carries its preference key as its identifier. Take the highlight color from `accentColor()`.
- The strips have no scroll bars. One that is set to always show would take the strip's height. `layoutTabs` also places the new tab button after the last tab.
- The README pictures live in `docs/images`. Retake them when the window changes. Use a demo folder at a neutral path so no private paths or account names appear. Leave out the Properties sheet, which shows the owner's account name.
- Change the icon by editing the drawing in `Mac/Icon.mm`. It works on a 1024 point canvas and must stay legible at 16 pixels.
- All clipboard access goes through `clipboard()`. Point it at a private pasteboard when testing so the user's clipboard stays untouched. `FileTable` forwards the Edit menu's cut, copy, paste and delete to the controller.
- `sortRows` orders the listing. Folders stay first and equal values fall back to the name. `tableView:didClickTableColumn:` changes the order, keeps the selection and `HeaderCell.arrow` marks the sorted column. Size applies to files only, so folders stay in name order under it.
- `listFolder` reads a folder for both `refresh` and `recheck`. `refresh` is a navigation. It clears the filter and selection and starts `watch:`, an FSEvents stream on the folder on screen. `recheck` runs when that stream reports the folder or a direct child. `adopt:` then swaps the rows only if they differ and keeps the filter, selection and scroll position. Both bump `generation`, so `loaded` tells `adopt:` whether it overtook a first load.
- Quick Look uses the shared `QLPreviewPanel`. The panel finds the controller through the responder chain, reads the selection through `targets:` and is reloaded from `tableViewSelectionDidChange:`. `quickLook:` toggles it from Space, ⌘Y and the right-click menu. Only Up and Down are passed from the panel to the list.
- `fileIcon` picks a row's icon. `listFolder` reads each file's type off the main thread and the icon comes from a per-type cache, so drawing a row never touches the disk. Only packages ask for their own icon. Folders keep the tinted symbol.
- Type to select is AppKit's own. `tableView:typeSelectStringForTableColumn:row:` supplies the names. `FileTable` lets Space through to it for one second after a typed letter. A lone Space opens Quick Look.
- `appsFor:` builds the Open With submenu for a single item and leaves Leaf out. Each entry carries the item and the app, and `openWith:` hands them to `NSWorkspace`.
- File work is a `Job` queued by `queue:count:bytes:` and run on the serial `worker` queue. `showJob` reads its counters every tenth of a second and shows the status bar progress once a job has run for 0.4 seconds. Always end a job with `finish:` on the main thread. `applicationShouldTerminate:` stops running jobs and quits when they have cleaned up.
- `copyItem` copies with `copyfile` so it can report bytes and stop. Keep `COPYFILE_EXCL`, which refuses to write over anything. A stopped single file is discarded by `copyfile` itself. `transfer:to:moving:` sends a half-copied folder to the Trash. A move still uses `moveItemAtURL` and cannot stop inside one item.
- Undo is a history of `Change` objects in `past` and `future`. Each holds the `Step` list that reverses it. `perform` runs steps and returns the opposite ones, so undo and redo are the same code in `replay:`. Every file operation must call `note:steps:` with its reversing steps. A step never writes over an existing item. `FileTable` forwards the Edit menu's Undo and Redo and sets their titles.
- To exercise progress and Stop, copy to a second volume. A copy within one APFS volume is a clone and finishes at once. A small disk image attached inside a temporary folder works. In a test harness, send Quit from a timer and not from inside a block on the main queue, or the quit sheet blocks that queue.
- Bind Previous Tab to the back-tab character. A tab key equivalent ignores Shift and Next Tab would claim it.
- Keep controls, shortcuts and action wiring in `Mac/Leaf.mm`. Route tab state changes through `leaf::Session`. Keep the horizontal tab and bookmark strips usable in narrow windows.
- Use the main thread for AppKit updates. Enumerate folders off the main thread. In `refresh`, compare the request generation before applying results or errors. Keep missing or denied locations recoverable with Back and Reload.
- `application:openURLs:` receives folders and files from macOS and passes them to `take:`. Requests that arrive before the window exists wait in `waiting`. A folder goes through `Session::show`. A file is never opened. Its folder is shown and the file selected. Another app's Show in Finder arrives the same way once Leaf is the file viewer, so a revealed folder cannot be told apart from an opened one.
- `Mac/Info.plist` declares Leaf as an alternate viewer for `public.folder` in both builds. Keep the rank at Alternate so installing Leaf never changes the default by itself.
- `applicationWillFinishLaunching:` sets `NSFileViewer` to Finder in the launch argument domain, so Leaf's own Show in Finder cannot loop back into Leaf.
- To test the file viewer route without touching system settings, run a small tool that calls `NSWorkspace` with the argument `-NSFileViewer` and a test bundle identifier. The test copy must be registered with `lsregister -f` and must sit outside the temporary folders, which Launch Services ignores. Remove and unregister it afterwards.
- Keep `openInLeaf:userData:error:` consistent with `Mac/Info.plist`. Accept only directory file URLs in this service. Opening a selected file in the main UI is a separate user action.
- Both builds use `local.leaf.browser` with preference keys `tabs`, `active` and `bookmarks`. Settings add `appearance`, `accent`, `newTab`, `bookmarksBar`, `hidden`, `emptyGoesUp` and `confirmTrash`. The list order is stored in `sortKey` and `sortAscending`. Keep saved sessions compatible when changing the model. Avoid clearing preferences during diagnosis.
- A release is a standalone build for both architectures made from a clean checkout of the tagged commit. Run `LEAF_ARCHS="arm64 x86_64" bash build.sh`, check `lipo -archs` on the executable and pack the bundle with `ditto -c -k --keepParent`. Put the archive's SHA-256 in the release notes. The archive is signed locally and not notarized, so the README tells people how to open it.
- Change source files and `build.sh` directly. Any edits inside `build/Leaf.app` will be lost on the next build and may break signature verification.
