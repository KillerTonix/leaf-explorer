<p align="center">
  <img src="docs/images/icon.png" width="112" alt="Leaf icon">
</p>

# Leaf explorer for macOS

Leaf is a single-window folder browser with a horizontal tab strip and bookmarks bar. Start it independently or build it with an optional **Open in Leaf** command for Finder. Either way, Finder stays in charge of ordinary folder opens unless you choose otherwise.

![Leaf showing a Documents folder with three tabs and a bookmarks bar](docs/images/leaf-light.png)

The interface follows the Chrome-style tabs and bookmarks bar that [Clover](http://en.ejie.me/) adds to Windows Explorer.

## Features

- Tabs that keep their own history. Duplicate, reorder, close and reopen them.
- A bookmarks bar for folders you use often. Drag a folder onto it or press ⌘D.
- A list sorted by name, date or size, or an icon view with thumbnails in four sizes. Both follow changes made in other apps.
- A preview pane with a large picture of the selected item and its details. Drag its edge to resize it.
- A status bar that counts the selection and adds up its size.
- A filter for the current folder, and a search through all its subfolders.
- Folder sizes in the Size column, if you turn them on.
- Compress to ZIP or 7z, and extract ZIP, 7z and tar archives.
- Quick Look previews with Space, and Open With to pick another app.
- File icons by type. Type a few letters to jump to a name.
- Copy, cut, paste, rename, new folder and Move to Trash, with undo and redo. Nothing is ever overwritten.
- Progress for long copies and archives, with a Stop button.
- Drag and drop between folders, tabs, Finder and other apps.
- Light and dark appearance, accent colors and other settings under ⌘,.

## Install

Leaf needs macOS 13 or newer. Download the app, or build it from source.

### Download

1. Get `Leaf-0.2.0.zip` from the [latest release](https://github.com/KillerTonix/leaf-explorer/releases/latest). It runs on Apple silicon and Intel Macs.
2. Unzip it and drag Leaf.app into your Applications folder.
3. Open Leaf. The first time, macOS stops it because the app is not notarized by Apple. Open **System Settings → Privacy & Security**, scroll to the message about Leaf and choose **Open Anyway**. Alternatively run

   ```bash
   xattr -dr com.apple.quarantine /Applications/Leaf.app
   ```

The release is built from this source by `build.sh` and signed without an Apple developer identity. Only override the warning for a copy you downloaded from this page. The release notes list the file's SHA-256 checksum. Compare it with `shasum -a 256 Leaf-0.2.0.zip`.

### Build from source

**You need** Apple's command line tools. If `xcode-select -p` prints a path, the tools are present. Otherwise run `xcode-select --install` and finish that installation first. No other dependencies are required.

1. Get the source and build it.

   ```bash
   git clone https://github.com/KillerTonix/leaf-explorer.git
   cd leaf-explorer
   bash build.sh
   ```

   The script tests the C++ core, compiles a native build for your Mac's architecture and signs it locally. It ends with `Built …/build/Leaf.app (--standalone)`.

2. Try it from the build folder.

   ```bash
   open build/Leaf.app
   ```

3. To keep it, run `open build` and drag Leaf.app into your Applications folder. Open it from there or from Spotlight.

A build made this way opens without a warning on the Mac that built it.

**Update.** Quit Leaf. Download the newer release, or run `git pull && bash build.sh` in the project folder. Drag the new Leaf.app into Applications and choose Replace. Tabs, bookmarks and settings are kept.

**Remove.** Quit Leaf and move Leaf.app to the Trash. To also forget saved tabs, bookmarks and settings, run `defaults delete local.leaf.browser`.

## Try the optional Finder command

Quit Leaf, then run the following from the same project directory.

```bash
bash build.sh --finder && open build
```

Move the resulting Leaf.app to your Applications folder and open it there. Select a folder in Finder and choose **Finder → Services → Open in Leaf**. Several selected folders should open in separate tabs.

If the service is missing, check **System Settings → Keyboard → Keyboard Shortcuts → Services** under Files and Folders and enable Open in Leaf. If needed, sign out and back in after installing. Avoid keeping multiple copies with the same bundle identifier.

Uncheck the service there to hide it, or quit Leaf, rebuild with `bash build.sh --standalone` and replace the installed copy with the resulting bundle. The standalone build omits the service declaration. Neither mode replaces Finder or intercepts double-clicks.

## Send folders to Leaf

Leaf accepts folders that macOS hands to it. This works in both builds without any setup.

- Drop a folder on Leaf's Dock icon, or choose **Open With → Leaf** for a folder in Finder.
- In Terminal run `open -a Leaf ~/Downloads`.

A folder opens in a tab. If a tab already shows it, that tab comes forward instead. A file is never launched this way. Leaf opens its folder and selects the file.

### Make Leaf the default for folders

macOS has no official setting for this. Two hidden settings, also used by other file managers, send folder requests to Leaf. They are undocumented and may change with a macOS update. Install Leaf in Applications first, then run

```bash
defaults write -g NSFileViewer -string local.leaf.browser
defaults write com.apple.LaunchServices/com.apple.launchservices.secure LSHandlers -array-add '{LSHandlerContentType="public.folder";LSHandlerRoleAll="local.leaf.browser";}'
```

Log out and back in. Afterwards **Show in Finder** in other apps, and folders opened from other apps or with `open` in Terminal, should arrive in Leaf. A revealed file is selected in its folder. A revealed folder is opened.

Finder keeps the Desktop, its Dock icon, the Trash, folders you double-click inside Finder windows and the Open and Save dialogs. **Show in Finder** inside Leaf still goes to Finder.

The first setting was checked on macOS 27 for a single test tool. The second has not been tried here.

To undo both, run the following and log out and back in.

```bash
defaults delete -g NSFileViewer
python3 - <<'PY'
import plistlib, subprocess
domain = "com.apple.LaunchServices/com.apple.launchservices.secure"
prefs = plistlib.loads(subprocess.run(["defaults", "export", domain, "-"], capture_output=True, check=True).stdout)
prefs["LSHandlers"] = [h for h in prefs.get("LSHandlers", []) if h.get("LSHandlerContentType") != "public.folder"]
subprocess.run(["defaults", "import", domain, "-"], input=plistlib.dumps(prefs), check=True)
PY
```

## Pictures

Icon view with thumbnails and the preview pane:

![Leaf showing a Pictures folder as icons with thumbnails, and a preview pane with details of the selected photo](docs/images/leaf-icons.png)

A search through subfolders:

![Leaf listing four search results with the folder each one lies in](docs/images/leaf-search.png)

Dark appearance, sorted by date:

![Leaf in dark appearance with the list sorted by date](docs/images/leaf-dark.png)

Settings:

<img src="docs/images/leaf-settings.png" width="413" alt="The Leaf Settings window">

The pictures show a demo folder.

## Status

This is an early version. The portable C++ tests run on Linux and macOS. Both application modes compile, sign and render on macOS 27 with Apple silicon. Mouse and keyboard behavior has only been checked with scripted events so far. Hands-on interaction and the Finder service still need verification on a Mac.

## Controls

| Task | Action |
| --- | --- |
| New tab / close tab / reopen closed tab | ⌘T or the + after the last tab / ⌘W / ⇧⌘T |
| Duplicate the current tab with its history | ⌘K or right-click a tab |
| Switch tabs | Control-Tab / Control-Shift-Tab |
| Open folder or file | Double-click, or select and press Return or ⌘↓ |
| Open folder in another tab | Middle-click or ⌘-double-click |
| Preview with Quick Look | Select items and press Space or ⌘Y. The arrow keys move through the items while the preview is open. Space closes it |
| Show the folder as a list or as icons | ⌘1 / ⌘2, or the View menu. ⌘+ and ⌘- change the icon size |
| Show or hide the preview pane | ⇧⌘P. It shows a large picture, the kind, size and dates of the selected item, and the total size of several |
| Resize the preview pane | Drag its left edge. Double-click the edge to return to the usual width. A narrow window shrinks the pane first |
| See the size of the selection | Select items. The status bar shows how many are selected and their total size. Folders count once folder sizes are on |
| Item menu | Right-click a file or folder for Open, Open With, Quick Look, Cut, Copy, Paste, Rename, Move to Trash, Compress, Show in Finder, Copy Path and Properties. Folders add Open in New Tab and Add to Bookmarks. Archives add Extract |
| Compress items | Select them, right-click and choose Compress to ZIP or Compress to 7z. The archive appears beside them. The File menu has the same commands |
| Extract an archive | Right-click a ZIP, 7z or tar archive and choose Extract. It unpacks into a new folder beside the archive |
| Folder menu | Right-click empty space below the list for New Folder, Paste, Reload, Show in Finder and Properties |
| Select several items | ⌘-click or Shift-click. ⌘A selects all |
| Jump to a name | Type its first letters while the list or the icon view has focus |
| Open with another app | Right-click one item and choose Open With. The usual app comes first. Other… picks any application |
| Cut / copy / paste files | ⌘X / ⌘C / ⌘V while the list has focus. Paste goes into the current folder |
| Move to Trash | ⌘⌫ |
| Undo / redo a file change | ⌘Z / ⇧⌘Z while the list has focus. Covers copy, move, rename, new folder, Move to Trash, compress and extract |
| Stop a long copy or archive job | The ✕ beside the progress bar at the right of the status bar |
| Rename / new folder / properties | F2 / ⇧⌘N / ⌘I |
| Close a tab | Middle-click its title or use its close button |
| Reorder tabs or bookmarks | Drag a tab or a bookmark along its strip |
| Move items by dragging | Drop them on a folder row, on the empty list area or on a tab. Hold Option to copy. Hold Command to move across volumes |
| Reach a folder in another tab while dragging | Rest on that tab until it comes forward |
| Open or bookmark a folder by dragging | Drop it on the tab strip beside the tabs, or on the bookmarks bar |
| Drag items out | Drag rows to Finder or another app. Files dragged in from Finder work the same way |
| Open one or more folders in tabs | ⌘O |
| Open a folder from outside Leaf | Drop it on Leaf's Dock icon or run `open -a Leaf` with the folder. See [Send folders to Leaf](#send-folders-to-leaf) |
| Go back / forward / up | ⌘[ or Backspace / ⌘] / ⌘↑. Double-clicking empty space below the list also goes up |
| Enter a folder path | ⌘L then Return. Try ~/Downloads or /Volumes |
| Add or remove current folder | ⌘D or the star |
| Open a bookmark in a new tab | Middle-click or ⌘-click |
| Remove a bookmark | Right-click the bookmark and choose Remove Bookmark |
| Scroll long strips | Swipe horizontally or use Shift and the mouse wheel |
| Filter names in the current folder | ⌘F. Escape clears the filter |
| Search the subfolders too | Type in the filter and press Return, or press ⇧⌘F. The Where column says which folder each result lies in. Escape returns to the folder |
| Go to the folder of a search result | Right-click the result and choose Open Enclosing Folder |
| Sort the items | Click the Name, Modified or Size header, or choose View → Sort By. Choose the same order again to reverse it. Folders stay above files |
| Show folder sizes | View → Show Folder Sizes. Folders are added up in the background and the Size column fills in |
| Show hidden files / reload | ⇧⌘. / ⌘R. The list also updates by itself when the folder changes |
| Show or hide the bookmarks bar | ⇧⌘B |
| Settings | ⌘, for appearance, accent color, where new tabs open, list or icons, the preview pane, folder sizes, the bookmarks bar, hidden files, double-click to go up and a Trash confirmation |
| Reveal selected item or current folder in Finder | ⇧⌘R |
| Quit and keep current tabs | ⌘Q |

## Scope and privacy

- Leaf can copy, move, rename and trash items and create folders. It never erases or replaces anything. Removed items go to the Trash. A paste or new folder whose name is taken gets a numbered name such as `Notes copy.txt`. Renaming onto an existing name is refused.
- Undo reverses the last change and redo repeats it. Undoing a copy or a new folder moves it to the Trash. Undoing Move to Trash puts the item back. Undo never writes over an item that has since taken the old name. It reports that item and leaves it alone. The history holds the last 50 changes and ends when Leaf quits.
- A drop follows Finder. It moves items that stay on the same volume and copies items that change volume. The same no-replace rule applies.
- Copies and cuts use the system clipboard, so they paste in Finder and Finder copies paste in Leaf. A cut moves the items when you paste. Copying anything else first cancels it. A file copied in a remote desktop session, such as Windows App, is fetched from the remote computer when you paste. Leaf waits for it and then copies it.
- File work runs in the background, one job at a time. A job that takes more than a moment shows its progress in the status bar. A copy counts bytes and can be stopped part way. Finished items stay. A half-written file is discarded and a half-copied folder goes to the Trash. A move to another volume counts items and stops between them. Quitting during a job asks first.
- Opening a file or an application hands it to macOS. Only open items you trust.
- Files show the icon of their type and applications show their own. Folders keep Leaf's folder symbol in the accent color. Custom icons on single files are not shown. The icon view and the preview pane also ask Quick Look for a thumbnail of each file, which reads the file. The list never does.
- Folder sizes are off until you choose View → Show Folder Sizes. Adding up a folder reads every folder below it. That can take a while on a large folder or a network share, and macOS may ask for access to folders such as Documents or Downloads when you view your home folder. A size that is already known stays on screen while it is checked again. A folder that changes is added up again, though not more often than every few seconds. Under Size, folders are then ordered by what they hold.
- A search looks at names only, below the folder on screen. Hidden items follow the hidden files setting and the insides of applications and other packages are skipped. It shows the first 5,000 matches. The results are a picture of the moment the search ran. They are gathered again after you change a file from the results.
- Archives are read and written by `bsdtar`, which is part of macOS. Leaf can create ZIP and 7z and extract ZIP, 7z, tar, tar.gz, tar.bz2 and tar.xz. An archive is created under a free name and never replaces a file. It leaves out `.DS_Store` files and Mac-only metadata, so it opens cleanly on other systems. Extracting always makes a new folder named after the archive. Entries that point outside that folder are refused and the archive counts as failed. A failed or stopped job leaves nothing half done behind. Its output goes to the Trash. Files from an archive that macOS marked as downloaded carry the same mark, so an app inside still gets the usual first-open check. Password-protected archives are not supported.
- Open folder paths, active tab and bookmarks are kept as plain paths in local preferences under `local.leaf.browser`. These may include network share names. The window position and your settings are saved there too. The first launch adds bookmarks for Home, Desktop, Documents, Downloads and /Volumes. History and the last 30 closed tabs last only for this run. Closing the last tab quits and retains that location for the next launch.
- Leaf lists folders you choose and may trigger macOS folder access prompts. It does not require Accessibility or Full Disk Access. A denied or missing folder stays in its tab. Navigate back or reconnect the drive and reload.
- Connect SMB shares in Finder first. Browse them through /Volumes.
- The list follows the folder on screen. Items added, removed or renamed elsewhere appear within a moment, and the selection, filter and scroll position stay put. Changes made on a network share by another computer may not be reported. Reload with ⌘R to see them.
- Tabs shrink as more open and the strip scrolls once they reach their minimum width. Dates and sizes follow your macOS language and region settings.
- Tab pinning, dragging a tab out into its own window, nested bookmarks and a Windows interface are outside this first prototype. Leaf takes over folder opens only if you change the system settings described above.

## Verification on a Mac

1. Build and open the standalone version. Open Home and Downloads in separate tabs. Navigate in the first tab, then test Back and Forward in each.
2. Add a bookmark, open it in a new tab and reopen a closed tab. Duplicate a tab and step Back in the copy. Quit and restart. Check that the active folder and bookmarks survived.
3. Enter a missing folder path. Check the error and use Back. Switch tabs during a slow folder load and confirm that the current listing stays correct.
4. Test both light and dark appearance. Narrow the window, open several tabs and scroll the strip.
5. Build the Finder version. Select two folders and invoke the service with Leaf both stopped and running. Confirm that an ordinary Finder double-click still opens in Finder.

## Project layout

- `Core/Names.hpp` holds the portable naming rules for rename, paste and new folders.
- `Core/Session.hpp` contains the portable C++17 model for tab history, selection, duplication, reordering, closed tabs and ordered bookmarks. Paths are opaque UTF-8 strings.
- `Mac/Leaf.mm` uses Objective-C++ to connect the model directly to native AppKit controls and Foundation file APIs. Background listing results are discarded if a newer navigation has started. Archives go through the system's `bsdtar` and thumbnails come from Quick Look.
- `Mac/Icon.mm` draws the app icon. The build script runs it and packs the result into the bundle.
- `Mac/Info.plist` declares the optional folder service. The build script strips this key by default.
- `docs/images` holds the pictures used in this README.
- `Tests/session.cpp` covers naming rules, Unicode, Windows and network-style paths, history branching, selection after closing, duplication, history and closed-tab limits, bookmark order, restoration and randomized actions. Run `bash build.sh --test` with a C++17 compiler on Linux or macOS.

## License

Leaf is released under the [MIT License](LICENSE).

Apple references include [Providing a Service](https://developer.apple.com/library/archive/documentation/Cocoa/Conceptual/SysServices/Articles/providing.html) and [Services Properties](https://developer.apple.com/library/archive/documentation/Cocoa/Conceptual/SysServices/Articles/properties.html).
