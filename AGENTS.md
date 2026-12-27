# Working on Leaf

Leaf is a macOS folder browser with a portable C++17 session model. It opens independently by default. The optional Finder service opens selected folders in tabs. Leaf also accepts folders that macOS hands to it. It becomes the default for folders only through system settings the user changes. Normal Finder double-clicks stay unchanged.

## Choose the workflow

Run commands from the project root, the directory containing `build.sh`. Read the matching guide before starting each task, including tasks that do not edit files.

| Task | Guide | First action |
| --- | --- | --- |
| Develop tab, history or bookmark behavior | [Core/AGENTS.md](Core/AGENTS.md) | Trace the operation in `Core/Session.hpp` and its caller in `Mac/Leaf.mm`. |
| Develop the UI, folder listing or Finder service | [Mac/AGENTS.md](Mac/AGENTS.md) | Identify the AppKit action, model update and refresh path. |
| Test a change or reproduce a bug | [Tests/AGENTS.md](Tests/AGENTS.md) | Run `bash build.sh --test` for a baseline. |
| Build and run Leaf on macOS | [Mac/AGENTS.md](Mac/AGENTS.md) | Quit any running copy, then run `bash build.sh --standalone && open build/Leaf.app`. |

The current build uses C++17 and Objective-C++ with AppKit. Rust was discussed as a possible future change. There is no Cargo project or Windows executable in this version.

## Develop a change

1. Read the relevant parts of [README.md](README.md). Identify the user action and expected result. Inspect existing changes before editing and keep unrelated work intact.
2. Reproduce the issue. For a model bug, add a small failing case to `Tests/session.cpp` before fixing it. For a UI bug, record a repeatable sequence on macOS when available.
3. Keep session rules in `Core/`. Keep filesystem access, native controls, preferences and Finder integration in `Mac/`. File operations never erase or replace an item. Remove with the Trash and pick a free name instead of overwriting. Keep that rule unless the task explicitly changes it.
4. Run the portable suite. Check affected Mac behavior on macOS. For changes to `build.sh` or service registration, verify both application modes. Update the README and relevant guide when commands or controls change.
5. Summarize the change, exact checks run, observed results and any checks still pending. Distinguish compilation, launch and interaction tests.

## Build boundaries

- Linux can run the portable tests. Use macOS 13 or newer with Apple developer tools for the GUI. A successful core test says nothing about whether AppKit compiled.
- Both application modes replace the same generated `build/Leaf.app`. Verify one mode before building the next. Keep generated files out of source changes.
- Use temporary folders for test data. Preserve the user's saved tabs, bookmarks and installed app. Keep private paths and network share names out of reports.
