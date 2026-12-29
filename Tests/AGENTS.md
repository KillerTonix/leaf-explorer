# Test Leaf

Use the [root guide](../AGENTS.md) and run all commands from the directory containing `build.sh`.

## Portable checks on Linux or macOS

Use Bash and a C++17 compiler. Set `CXX` to the compiler executable if you need a specific one.

```bash
bash -n build.sh && bash build.sh --test
```

Expect exit status zero and `Leaf core tests passed (including 30,000 random actions).` The script compiles and runs `Tests/session.cpp` in a temporary directory. It exits before building the Mac application.

- Add focused regression cases before the randomized loop. Reproduce the failure on the old implementation and rerun after the change.
- Keep assertions enabled. Some current assertions also perform model actions. Store new action results in variables before asserting when later steps depend on them.
- The loop uses seed 19 and checks the active index and path after each action. For a random failure, record the compiler, iteration and action sequence. Reduce it to an explicit regression test.
- File operations change real files. Exercise them only inside the temporary fixture and never on the user's folders. Trash and undo checks belong on a test volume, because items trashed on the startup volume land in the user's own Trash.
- Use synthetic paths for Unicode, spaces, drive letters and UNC shares. These tests exercise string handling. They do not establish Windows or network compatibility.

## Mac interaction checks

Use [Mac/AGENTS.md](../Mac/AGENTS.md) to build and launch. For session tests, prefer a disposable macOS test account because opening a folder updates the current user's preferences. Create a small fixture in Terminal.

```bash
fixture="$(mktemp -d "${TMPDIR:-/tmp}/leaf-check.XXXXXXXX")" &&
mkdir -p "$fixture/Folder A/Child" "$fixture/Երևան" &&
touch "$fixture/Example.txt" "$fixture/.hidden" &&
printf '%s\n' "$fixture"
```

Paste the printed path into Leaf with ⌘L and press Return. Choose checks relevant to the change.

| Exercise | Expected result |
| --- | --- |
| Open the fixture, filter for `example`, then clear the filter | Only `Example.txt` matches. Clearing restores both folders and the visible file. |
| Toggle ⇧⌘. twice | The hidden file appears and then disappears. |
| Click the Modified header twice, then the Size header, with a row selected | The newest item comes first, then the oldest. Size puts the largest file first. Folders stay above files, an arrow marks the sorted column and the selected item stays selected. The order survives a restart. |
| Scroll down in a long fixture folder, select a file and type a filter. In Terminal, add, rename and remove fixture files | Each change shows within a moment without ⌘R. The selection, filter and scroll position stay. Removing the open folder shows the error, and putting it back restores the list. |
| Select a fixture file and press Space. Press Down and Up, then Space again. Repeat with ⌘Y and with Quick Look in the right-click menu on an unselected row | The preview opens for the selection, follows the arrows and closes. The menu entry selects the row first. Space still types a space in the location and filter fields. |
| With Leaf running, run `open -a` with the built app and a fixture folder, twice. Then with a fixture file. Repeat both with Leaf stopped | The folder opens in one new tab and the second request reuses it. The file is selected in its folder and is not launched. A cold launch restores the saved tabs first. |
| Drop a fixture folder on Leaf's Dock icon | It opens in a tab. |
| Put a PDF, a text file, an image, a file with an unknown extension and an application in the fixture | Each file shows its type's icon and the application its own. Folders keep the tinted folder symbol in light and dark appearance. |
| Type the first letters of a name, including one with a space. Pause, then type other letters | The matching row is selected. A space typed inside a name does not open Quick Look. After the pause the search starts again. |
| Right-click a text file, a folder and a file with an unknown extension and open Open With | The usual app comes first and is marked. Leaf is not listed. The unknown type offers only Other…. Choosing an app opens the item in it. Use a test app or one you can close again. |
| Rename a fixture file, create a folder, move a file into it and trash another. Press ⌘Z four times, then ⇧⌘Z four times | Each ⌘Z reverses one change, newest first, and the Edit menu names it. The trashed file returns from the Trash. Redo repeats them in order. |
| Move a fixture file into a folder, create a new file with its old name in Terminal, then press ⌘Z | A warning says the item stays where it is. Neither file is changed. |
| Copy a large fixture file and a folder to a second volume | After a moment the status bar shows the item count, bytes and a bar. It disappears when the copy ends. Undo then moves the copies to that volume's Trash. |
| Start the same copy and press the ✕, once during the file and once during the folder | A sheet reports how many items were copied. The half-written file is gone. The half-copied folder is in the Trash. The sources are untouched. |
| Start the copy again and press ⌘Q. Choose Keep Working, then repeat and choose Stop and Quit | The first choice lets the copy continue. The second stops it, cleans up and quits. |
| Open a folder, then press Backspace with the list focused | Leaf goes back. Backspace still deletes text in the location and filter fields. |
| Open Settings with ⌘,. Change appearance and accent color, hide the bookmarks bar and switch new tabs to the current folder | Each change applies at once and survives a restart. The list grows into the bookmarks row. A new tab opens the current folder. |
| Turn on the Trash confirmation and press ⌘⌫ on a fixture file | A sheet asks first. Cancel leaves the file in place. |
| Open many tabs with scroll bars set to always show in System Settings | Tabs stay in their row. The + sits after the last tab, then at the right end once the strip is full. |
| Open Folder A, then Child. Go back and open the Unicode folder via its full path. | Forward is unavailable after branching. Unicode text remains intact. |
| Middle-click a folder in the fixture. Close it with ⌘W and reopen with ⇧⌘T. | The original tab stays open and the reopened tab becomes active. |
| Duplicate a tab that has history with ⌘K, then press ⌘[ in the copy | The copy opens to the right and becomes active. The original keeps its folder. |
| Double-click the empty area below the rows, then double-click a column header | The first goes up one folder. The header does nothing. |
| Open three tabs. Press Control-Tab, then Control-Shift-Tab | Selection moves right, then back left, wrapping at the ends. |
| Right-click Folder A, `Example.txt` and the empty area below the rows | Folder and file menus offer Open, Cut, Copy, Paste, Rename, Move to Trash, Compress to ZIP, Compress to 7z, Show in Finder, Copy Path and Properties. The folder adds Open in New Tab and Add to Bookmarks. Empty space offers New Folder, Paste, Reload, Show in Finder and Properties. |
| Copy `Example.txt` and paste twice in the same folder | `Example copy.txt` and `Example copy 2.txt` appear. The original is unchanged. |
| Copy a file in a remote desktop session such as Windows App and paste it in Leaf. Repeat with a large file and press the ✕ while it says Preparing | The pasted file has the size and contents of the remote one, never zero bytes. Stopping creates nothing. |
| Cut `Example.txt`, open Folder A and paste | The cut row dims. The file moves into Folder A and leaves the fixture root. |
| Copy Folder A, open it and paste | A warning says it cannot be placed inside itself. Nothing is created. |
| Rename `Example.txt` to an existing name, then to `a/b`, then to a free name | The first two are refused with a warning. The third renames and selects the item. |
| Create a folder with ⇧⌘N and cancel the rename | `untitled folder` stays. A second one becomes `untitled folder 2`. |
| Select a fixture file and press ⌘⌫ | It leaves the list and appears in the Trash. Only trash files you created for the test. |
| Drag a tab past its neighbors and release. Then click a tab without moving | The tab lands in the new slot and becomes active. A plain click only selects. |
| Drag a bookmark past its neighbors, to both ends of the bar, and release. Then click one without moving | It lands in the new place and the order survives a restart. A plain click opens the folder. Middle-click and ⌘-click still open a new tab. |
| Drag `Example.txt` onto Folder A. Repeat with another file while holding Option | The first file moves. The second is copied and stays in place. |
| Drag a file onto empty space in its own folder, and Folder A onto itself | Neither drop is accepted. |
| Drag a file onto a background tab and wait | The tab comes forward. Dropping on the tab moves the file into its folder. |
| Drag Folder A to the tab strip beside the tabs, then to the bookmarks bar | It opens in a new tab. It then appears as a bookmark. A file is refused in both places. |
| Drag a fixture file to a Finder window and one from Finder into Leaf | Both arrive. Use only fixture files. |
| Open Properties for a file and for a folder | Kind, location, size, dates, permissions and owner appear. The folder size fills in after a moment. |
| Bookmark Folder A, open a second tab and quit with ⌘Q. Launch the same build again. | Both tabs, their order, the active tab and the bookmark survive. Closed-tab history resets. |
| Enter a nonexistent child path, then use ⌘[ | An error appears. Back restores the previous folder and its listing. |
| Start loading a slow folder if available, then switch to the fixture | The older listing or error cannot replace the fixture when it finishes. |
| Press ⌘2, then ⌘+ and ⌘- several times, then ⌘1 | The folder shows as icons. Pictures, PDFs and text files get thumbnails. Folders keep the folder symbol. The size stops at the smallest and largest of four steps. The selection survives each switch and the choice survives a restart. |
| In the icon view, repeat the checks for opening, Backspace, type to select, Space, the right-click menus, middle-click, rename, Trash, undo and dropping on a folder | Each behaves as in the list. The arrow keys move through the tiles. Right at the last tile stays there. |
| Press ⇧⌘P. Select nothing, one picture, one folder and then several items | The pane shows the open folder with its item count, then a large picture with kind, dimensions, size and dates, then the folder, then the count and total size. A narrow window widens to keep the list usable. |
| Drag the left edge of the pane both ways as far as it goes. Double-click the edge. Drag it wide, narrow the window, widen it again and restart | The pane stops at its smallest width and where the list would get too narrow. The picture sharpens when the drag ends. The double-click restores the usual width. A narrow window shrinks the pane, a wide one gives the width back, and the width survives a restart. |
| Select one file, several files, a folder with files and nothing. Repeat with folder sizes on, in the icon view and in search results | The status bar shows the count and the total size, such as `2 selected, 235 KB`. A folder that is not added up is left out and the text says `without folders`. Nothing selected shows no selection text. |
| With the pane open, select one picture, then another, then the first again | Each shows its own picture every time, never the plain type icon. |
| Choose Leaf → About Leaf in light and dark appearance | The panel shows the icon, name, version, a short description, the project link, the license and the copyright line. All text fits without scrolling and the link opens the project page. |
| Choose View → Show Folder Sizes. Sort by Size. In Terminal, add a large file inside a fixture folder. Turn the setting off | Folder rows show … and then a size. Folders are ordered by size. The changed folder's size and position follow within seconds. Turning it off shows — again and folders return to name order. |
| Type part of a name that occurs in subfolders and press Return. Sort by Modified. Right-click a result and choose Open Enclosing Folder. Repeat the search and press Escape | Results from all levels appear with a Where column, and the status bar counts them. Hidden items follow the hidden files setting. The result's folder opens with the item selected. Escape returns to the folder listing. |
| From search results, rename one item and trash another. Press ⌘Z twice | The results are gathered again after each change and after each undo. |
| On a test volume, select a folder and a file and choose Compress to ZIP, then Compress to 7z. Compress a single file. Press ⌘Z | `Archive.zip` and `Archive.7z` appear beside the items. The single file's archive takes its name. A second run picks a free name. The archive holds no `.DS_Store` or `._` entries. Undo moves the archive to that volume's Trash. |
| Extract a ZIP, a 7z and a tar.gz, one of them twice. Press ⌘Z | Each unpacks into a new folder named after the archive. The second run picks a free name. Undo moves the folder to the Trash. |
| Extract an archive with an entry named `../x`, one with a password and a file that is no archive | Each is reported in a sheet. Nothing appears outside the new folder, and the partial folder is in the Trash. |
| Mark a ZIP with `xattr -w com.apple.quarantine "0081;00000000;Test;" file.zip` and extract it | `xattr -r` shows the same mark on the new folder and every item in it. |
| Compress a folder of several hundred megabytes to 7z and press the ✕ | A sheet reports the stop. The partial archive is in the Trash and Undo does not offer Compress. |
| Resize the window with many tabs in light and dark modes | Tabs shrink, then the strip scrolls. The selected tab stays reachable. The Name column narrows while Modified and Size stay visible. |

For Finder changes, check the service with Leaf stopped and already running. See the [Finder steps](../Mac/AGENTS.md#optional-finder-service). Remove only test bookmarks and tabs you added. Clean up the generated fixture after leaving it. Preserve unrelated files and preferences.

## Report results

Give the host OS, build mode, commands and observed outcomes. For failures, include the smallest reproduction, expected behavior, actual behavior and first useful diagnostic. Mark unavailable hardware, network, Finder or GUI checks as untested.
