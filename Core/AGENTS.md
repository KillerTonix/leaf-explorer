# Develop the shared session model

Read the [project guide](../AGENTS.md) first. Work from the project root. The model is header-only in `Core/Session.hpp`. `Core/Names.hpp` holds the naming rules for file operations. Its clients are the AppKit controller and the standalone test executable.

## Where to make changes

| Behavior | Model entry points | Example to check |
| --- | --- | --- |
| Folder history | `Tab::navigate`, `Tab::step` | Visit A, then B, go back to A and navigate to C. Forward must no longer reach B. |
| Tab selection | `Session::open`, `select`, `close` | Close a tab left of the active one. The same folder should remain active. |
| Bring a folder forward | `Session::show` | Show a folder that two tabs display. The active one wins, then the first other match. An unknown folder opens a new tab. |
| Duplicate | `Session::duplicate` | Navigate a tab, duplicate it and go back in the copy. The original must keep its location. |
| Reorder | `Session::move` | Move a tab left of the active one to its right. The same folder must stay active. |
| Reopen | `Session::reopen` | Close two tabs and recover the most recently closed one with its own history. |
| Bookmark order | `Session::moveBookmark` | Move the first bookmark to the third place. The others keep their relative order. |
| Bookmarks | `Session::marked`, `toggle` | Toggle the same path twice. The original membership and order of other items should survive. |
| Names for file operations | `validName`, `inside`, `variant` in `Core/Names.hpp` | A second copy of `Notes.txt` becomes `Notes copy 2.txt`. A folder keeps its dots, so `v1.2` becomes `v1.2 copy`. |
| Session startup | `Session::restore` | Try an empty list, out-of-range index, repeated bookmarks and empty entries. |

## Keep these behaviors unless the requested feature changes them

- Call `restore` before `current`. Supply a nonempty fallback. After restore, at least one tab exists and the active index is valid.
- Opening a new tab selects it. Closing the active tab selects its right neighbor if available, otherwise its left neighbor. The model refuses the final close. AppKit decides when to close the window.
- Showing a folder never creates a second tab for a location that is already on screen in some tab. A location that only sits in a tab's history does not count.
- Duplicating copies a tab with its history, inserts the copy to the right of the original and selects it.
- Moving a tab keeps its history and keeps the previously active tab active. The Mac layer selects the dragged tab afterwards.
- Each tab owns separate Back and Forward lists. Ignore empty destinations and repeated visits to the current location. Keep up to 200 previous locations per tab and 30 closed tabs per session.
- Restore open locations, selected index and unique nonempty bookmarks in first-seen order. Navigation and closed-tab history last only for the running session.
- Treat paths as opaque UTF-8 strings. Preserve case, Unicode, drive letters and UNC paths. Resolve aliases, separators and filesystem permissions in the platform layer.
- Avoid holding references into a vector across an operation that can move or erase its elements. Pass a copy when an operation needs a value from the collection it mutates.

## Verify the change

Add a deterministic assertion in `Tests/session.cpp`. If the public API changes, update each caller in `Mac/Leaf.mm`. Run the following from the root.

```bash
bash build.sh --test
```

Follow [Tests/AGENTS.md](../Tests/AGENTS.md) for integration checks. The build script currently compiles one test translation unit and one app translation unit. If you move definitions to a new source file, link it into every target using those definitions.
