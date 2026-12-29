# Develop and run Leaf on macOS

Read [AGENTS.md](../AGENTS.md) at the project root. Run commands there. Use macOS 13 or newer with Xcode or Xcode Command Line Tools. Check availability with `xcrun --find clang++`. If needed, install with `xcode-select --install` and let installation finish.

## Run standalone

Quit a running Leaf with ⌘Q before rebuilding. A launch can otherwise bring an older process forward. The default build and `--standalone` produce the same mode.

```bash
bash build.sh --standalone && open build/Leaf.app
```

The script runs the portable suite, prepares the bundle, removes the service declaration in standalone mode, validates the plist, draws the icon with `Mac/Icon.mm`, compiles `Mac/Leaf.mm` against Cocoa, Quartz, QuickLookThumbnailing and UniformTypeIdentifiers, signs locally and verifies the signature. Check that a window opens with a centered title, tab strip, editable address, bookmarks, folder listing and status line. Use ⌘L to open a test folder. Follow [Tests/AGENTS.md](../Tests/AGENTS.md) to verify interaction.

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
- `menuNeedsUpdate:` builds the right-click menu of the list and the icon view. It covers the clicked row, the whole selection when that row is part of it, or the current folder on empty space. `targets:` resolves the items for menu entries and shortcuts alike.
- File operations go through `freeURL`, `trashItemAtURL` and `leaf::validName`. Never call an API that deletes or overwrites. Report failures with `warn:details:` and reload through `changed:select:title:problems:`.
- `TabView` tracks a press in its own event loop. A press that stays put selects. One that travels reorders through `moveTab:`. Keep tab positions at multiples of the tab width plus gap, because the drag derives its slot from them.
- A `LeafButton` with a `moveAction` reorders the same way. Bookmarks differ in width, so a neighbor is passed when the dragged button's leading edge crosses that neighbor's resting middle. `moveMark:` applies the result.
- Drops are decided in one place. `dropKind:into:` picks move, copy or nothing and `acceptDrop:into:` hands the work to `transfer:to:moving:`, which paste also uses. The list, the icon view, each `TabView` and both `StripView` strips call them. An image view accepts drags by default and would swallow a drop meant for its row or tile. Call `unregisterDraggedTypes` on every new one.
- A real drag session cannot be scripted. Test drops by calling the table's drop delegate or a view's dragging methods with a stand-in for `NSDraggingInfo`.
- Settings apply at once through `applySettings`, which also moves the list when the bookmarks bar hides. A control in the Settings window carries its preference key as its identifier. Take the highlight color from `accentColor()`.
- The strips have no scroll bars. One that is set to always show would take the strip's height. `layoutTabs` also places the new tab button after the last tab.
- The README pictures live in `docs/images`. Retake them when the window changes. Use a demo folder at a neutral path so no private paths or account names appear. Leave out the Properties sheet, which shows the owner's account name.
- Change the icon by editing the drawing in `Mac/Icon.mm`. It works on a 1024 point canvas and must stay legible at 16 pixels.
- All clipboard access goes through `clipboard()`. Point it at a private pasteboard when testing so the user's clipboard stays untouched. `FileTable` and `FileGrid` forward the Edit menu's cut, copy, paste and delete to the controller through `FILE_COMMANDS`.
- `sortRows` orders the listing. Folders stay first and equal values fall back to the name. A header click and View → Sort By both end in `sortBy:`, which changes the order and keeps the selection. `HeaderCell.arrow` marks the sorted column. Folders have no size of their own, so they stay in name order under Size unless folder sizes are on.
- `listFolder` reads a folder for both `refresh` and `recheck`. `refresh` is a navigation. It clears the filter and selection and starts `watch:`, an FSEvents stream on the folder on screen. `recheck` runs when that stream reports the folder or a direct child. `adopt:` then swaps the rows only if they differ and keeps the filter, selection and scroll position. Both bump `generation`, so `loaded` tells `adopt:` whether it overtook a first load.
- Quick Look uses the shared `QLPreviewPanel`. The panel finds the controller through the responder chain, reads the selection through `targets:` and is reloaded from `showLooks`. `quickLook:` toggles it from Space, ⌘Y and the right-click menu. The panel passes the arrow keys to the view on screen.
- `fileIcon` picks a row's icon. `listFolder` reads each file's type off the main thread and the icon comes from a per-type cache, so drawing a row never touches the disk. Only packages ask for their own icon. Folders keep the tinted symbol.
- Type to select is AppKit's own. `tableView:typeSelectStringForTableColumn:row:` supplies the names. `FileTable` lets Space through to it for one second after a typed letter. A lone Space opens Quick Look. A collection view has no type select, so `FileGrid` gathers the letters itself and `selectTyped:` finds the name.
- `appsFor:` builds the Open With submenu for a single item and leaves Leaf out. Each entry carries the item and the app, and `openWith:` hands them to `NSWorkspace`.
- File work is a `Job` queued by `queue:count:bytes:` and run on the serial `worker` queue. `showJob` reads its counters every tenth of a second and shows the status bar progress once a job has run for 0.4 seconds. Always end a job with `finish:` on the main thread. `applicationShouldTerminate:` stops running jobs and quits when they have cleaned up.
- `copyItem` copies with `copyfile` so it can report bytes and stop. Keep `COPYFILE_EXCL`, which refuses to write over anything. A stopped single file is discarded by `copyfile` itself. `transfer:to:moving:` sends a half-copied folder to the Trash. A move still uses `moveItemAtURL` and cannot stop inside one item.
- `transfer:to:moving:` sizes and copies each source inside `readSettled`, a coordinated read like Finder's. Some apps put a placeholder on the clipboard and fill it only when a reader asks through `NSFileCoordinator`. Windows App does this for files copied in a remote session, and a plain `copyfile` of it yields an empty file. Stopping the job cancels the wait. To test without a remote session, run a small tool that creates an empty file, registers an `NSFilePresenter` for it and writes the contents in `relinquishPresentedItemToReader:`.
- Undo is a history of `Change` objects in `past` and `future`. Each holds the `Step` list that reverses it. `perform` runs steps and returns the opposite ones, so undo and redo are the same code in `replay:`. Every file operation must call `note:steps:` with its reversing steps. A step never writes over an existing item. `FILE_COMMANDS` forwards the Edit menu's Undo and Redo and `fileCommandState` sets their titles.
- To exercise progress and Stop, copy to a second volume. A copy within one APFS volume is a clone and finishes at once. A small disk image attached inside a temporary folder works. In a test harness, send Quit from a timer and not from inside a block on the main queue, or the quit sheet blocks that queue.
- The list and the icon view show the same `visible` rows. `FileTable` sits in `list` and `FileGrid`, a collection view, in `gridBox`. Only one is on screen. Reach the selection through `chosen`, `pick:`, `scrollTo:` and `clicked`, and reload with `reloadList`, so a feature works in both. `fileKey` handles the keys both share. Each view reports a changed selection to `selectionChanged`, which waits for the end of the event and then updates Quick Look and the preview pane.
- `FileGrid` steps Left and Right by index itself. AppKit's own Right arrow jumps unpredictably from the last item. The tile sizes come from `iconSize` in `applySettings`.
- `picture` asks Quick Look for a thumbnail and keeps results in a cache keyed by path, date, size and pixels. The icon view and the preview pane use it. A tile shows the type icon first and swaps in the thumbnail when it arrives. A reused tile cancels its request. The list never asks for thumbnails.
- `placePane` divides the window's width between the listing and the preview pane. `applySettings`, a window resize and a drag of `PaneEdge` all end there. `paneWide` is the width the user gave the pane and `paneWidth` is what fits now. The listing keeps `kListMin` and the pane `kPaneMin`. `PaneEdge` overrides the mouse methods and runs no event loop of its own, so a test can send it events.
- `showCount` writes the status bar. It adds the count and size of the selection through `weightOf:`, which the preview pane also uses. `showLooks` calls it after a selection change, but not while a folder is loading.
- `PaneView` is the preview pane. `showPane` fills it for no selection, one item or several. It reads the disk off the main thread and drops the answer if `paneRun` has moved on. `picture` hands over a cached thumbnail before it returns, so set the stand-in icon first and ask afterwards. A view drawn into a picture gets a dirty rectangle larger than itself, so fill `self.bounds` in `drawRect:`.
- `search:` walks the folder on screen with `findBelow` on a background queue and adds results in batches. `searchRun` and a `StopFlag` discard a walk that was overtaken. While `searching` is set, `visible` holds results from many folders. Each row carries its own path and `Where`, so never build a path from the current folder and a name. `adopt:` leaves the results alone. `changed:select:title:problems:` and `replay:` search again. `endSearch` returns to the folder.
- Folder sizes are kept in `sizes` by path. `measure:onlyNew:` walks each folder with `bytesIn` on the `sizer` queue and `sized:bytes:took:` stores the result. The folder watcher notes changed child folders in `touched` and `remeasure` walks them again. The wait before the next walk grows with the time the last one took. `stopMeasuring` ends the walks on navigation and when the setting goes off. Keep the setting off by default. A walk reads every folder below and can make macOS ask for access to protected folders.
- Archives run `/usr/bin/bsdtar` through `runTar`, which counts entries from the tool's output for the progress bar and ends the tool when the job is stopped. Leaf creates the archive itself with `O_EXCL` under a free name and the tool writes into that open file through `/dev/stdout`. With `-f -` the tool pads the archive to its block size. `extractItems:` always unpacks into a new folder, so no entry can land on an existing item. The tool refuses entries that point outside. A failed or stopped job sends its output to the Trash. `passQuarantine` copies the download mark from the archive to what came out of it. Keep `LC_ALL` at a UTF-8 locale or names outside ASCII fail. A password prompt in the tool's output ends the job, because the tool would wait for an answer forever.
- Test Trash and undo on a volume made for the test, such as a disk image attached inside a temporary folder. Items trashed on the startup volume land in the user's own Trash.
- `showAbout:` adds a short description, the project link and the license to the standard About panel. The panel gives that text a fixed height and scrolls the rest, so keep it to seven lines. The version and the copyright line come from `Mac/Info.plist`.
- Bind Previous Tab to the back-tab character. A tab key equivalent ignores Shift and Next Tab would claim it.
- Keep controls, shortcuts and action wiring in `Mac/Leaf.mm`. Route tab state changes through `leaf::Session`. Keep the horizontal tab and bookmark strips usable in narrow windows.
- Use the main thread for AppKit updates. Enumerate folders off the main thread. In `refresh`, compare the request generation before applying results or errors. Keep missing or denied locations recoverable with Back and Reload.
- `application:openURLs:` receives folders and files from macOS and passes them to `take:`. Requests that arrive before the window exists wait in `waiting`. A folder goes through `Session::show`. A file is never opened. Its folder is shown and the file selected. Another app's Show in Finder arrives the same way once Leaf is the file viewer, so a revealed folder cannot be told apart from an opened one.
- `Mac/Info.plist` declares Leaf as an alternate viewer for `public.folder` in both builds. Keep the rank at Alternate so installing Leaf never changes the default by itself.
- `applicationWillFinishLaunching:` sets `NSFileViewer` to Finder in the launch argument domain, so Leaf's own Show in Finder cannot loop back into Leaf.
- To test the file viewer route without touching system settings, run a small tool that calls `NSWorkspace` with the argument `-NSFileViewer` and a test bundle identifier. The test copy must be registered with `lsregister -f` and must sit outside the temporary folders, which Launch Services ignores. Remove and unregister it afterwards.
- Keep `openInLeaf:userData:error:` consistent with `Mac/Info.plist`. Accept only directory file URLs in this service. Opening a selected file in the main UI is a separate user action.
- Both builds use `local.leaf.browser` with preference keys `tabs`, `active` and `bookmarks`. Settings add `appearance`, `accent`, `newTab`, `bookmarksBar`, `hidden`, `emptyGoesUp` and `confirmTrash`. The list order is stored in `sortKey` and `sortAscending`. The views add `view`, `iconSize`, `previewPane`, `paneWidth` and `folderSizes`. Keep saved sessions compatible when changing the model. Avoid clearing preferences during diagnosis.
- A release is a standalone build for both architectures made from a clean checkout of the tagged commit. Before tagging, raise `CFBundleShortVersionString` and `CFBundleVersion` in `Mac/Info.plist` and the archive name in the README. Run `LEAF_ARCHS="arm64 x86_64" bash build.sh`, check `lipo -archs` on the executable and pack the bundle with `ditto -c -k --keepParent`. Put the archive's SHA-256 in the release notes. The archive is signed locally and not notarized, so the README tells people how to open it.
- Change source files and `build.sh` directly. Any edits inside `build/Leaf.app` will be lost on the next build and may break signature verification.
