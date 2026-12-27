#include "../Core/Session.hpp"
#include "../Core/Names.hpp"
#include <cassert>
#include <iostream>
#include <random>

int main() {
    leaf::Session s;
    s.restore({}, 0, {}, "/home");
    assert(s.current().path == "/home" && !s.close(0) && !s.reopen());
    s.current().navigate("/Volumes/IT");
    s.current().navigate("/Volumes/IT");
    assert(s.current().previous.size() == 1);
    s.open("/Users/Արթուր/Documents");
    s.current().navigate("/tmp");
    assert(s.current().step(false) && s.current().path == "/Users/Արթուր/Documents");
    assert(s.current().step(true));
    assert(s.current().step(false));
    s.current().navigate("/other");
    assert(!s.current().step(true));
    assert(s.select(0) && s.current().path == "/Volumes/IT");
    assert(s.close(1) && s.reopen() && s.current().path == "/other");
    assert(s.current().step(false));
    assert(s.close(0) && s.active() == 0);
    s.restore({"C:\\Users", R"(\\server\share)", "D:\\"}, 20, {"A","B","B",""}, "/");
    assert(s.active() == 2 && !s.reopen() && !s.select(3));
    assert(s.bookmarks().size() == 2 && s.marked("B"));
    s.toggle("A"); s.toggle("C");
    assert(!s.marked("A") && s.marked("C"));
    assert(s.close(2) && s.active() == 1 && s.current().path == R"(\\server\share)");
    s.open("next"); s.select(1);
    assert(s.close(1) && s.current().path == "next");
    // Duplicate keeps history, lands beside the original and leaves it untouched.
    s.restore({"/a", "/b"}, 0, {}, "/");
    s.current().navigate("/a/child");
    bool copied = s.duplicate(0);
    assert(copied && !s.duplicate(9) && s.tabs().size() == 3 && s.active() == 1);
    assert(s.current().path == "/a/child" && s.tabs()[2].path == "/b");
    bool back = s.current().step(false);
    assert(back && s.current().path == "/a" && s.tabs()[0].path == "/a/child");
    // Limits and bookmark order.
    s.restore({"/start"}, 0, {"A", "B", "C"}, "/");
    for (int n = 0; n < 250; ++n) s.current().navigate("/h" + std::to_string(n));
    assert(s.current().previous.size() == 200 && s.current().previous.front() == "/h49");
    s.toggle("B"); s.toggle("B");
    assert((s.bookmarks() == std::vector<leaf::Path>{"A", "C", "B"}));
    for (int n = 0; n < 40; ++n) { s.open("/t" + std::to_string(n)); s.close(1); }
    int reopened = 0;
    while (s.reopen()) ++reopened;
    assert(reopened == 30 && s.tabs()[1].path == "/t39" && s.tabs().back().path == "/t10");
    // Closing a tab left of the active one keeps the same folder active.
    s.restore({"/l", "/m", "/r"}, 2, {}, "/");
    bool closedLeft = s.close(0);
    assert(closedLeft && s.active() == 1 && s.current().path == "/r");
    // Moving a tab keeps every history and keeps the same tab active.
    s.restore({"/a", "/b", "/c", "/d"}, 1, {}, "/");
    s.current().navigate("/b/child");
    bool moved = s.move(1, 3);
    assert(moved && s.active() == 3 && s.current().path == "/b/child" && s.current().previous.size() == 1);
    assert(s.tabs()[0].path == "/a" && s.tabs()[1].path == "/c" && s.tabs()[2].path == "/d");
    moved = s.move(0, 2);
    assert(moved && s.active() == 3 && s.tabs()[0].path == "/c" && s.tabs()[2].path == "/a");
    moved = s.move(2, 0);
    assert(moved && s.active() == 3 && s.tabs()[0].path == "/a");
    s.select(1);
    moved = s.move(3, 0);
    assert(moved && s.active() == 2 && s.current().path == "/c" && s.tabs()[0].path == "/b/child");
    moved = s.move(0, 3);
    assert(moved && s.active() == 1 && s.current().path == "/c");
    assert(s.move(2, 2) && !s.move(4, 0) && !s.move(0, 4) && s.tabs().size() == 4);
    // Moving a bookmark keeps the set and the order of the others.
    s.restore({"/a"}, 0, {"A", "B", "C", "D"}, "/");
    bool placed = s.moveBookmark(0, 2);
    assert(placed && (s.bookmarks() == std::vector<leaf::Path>{"B", "C", "A", "D"}));
    placed = s.moveBookmark(3, 0);
    assert(placed && (s.bookmarks() == std::vector<leaf::Path>{"D", "B", "C", "A"}));
    assert(s.moveBookmark(1, 1) && !s.moveBookmark(4, 0) && !s.moveBookmark(0, 4));
    assert(s.bookmarks().size() == 4 && s.marked("A") && s.marked("D"));
    // Names for rename, paste and new folders.
    assert(leaf::validName("Notes.txt") && leaf::validName("Երևան") && leaf::validName(".env"));
    assert(!leaf::validName("") && !leaf::validName(".") && !leaf::validName("..") && !leaf::validName("a/b"));
    assert(leaf::inside("/a/b", "/a/b") && leaf::inside("/a/b/c", "/a/b") && leaf::inside("/x", "/"));
    assert(!leaf::inside("/a/bc", "/a/b") && !leaf::inside("/a", "/a/b") && !leaf::inside("/a", ""));
    assert(leaf::variant("Notes.txt", false, true, 0) == "Notes.txt");
    assert(leaf::variant("Notes.txt", false, true, 1) == "Notes copy.txt");
    assert(leaf::variant("Notes.txt", false, true, 2) == "Notes copy 2.txt");
    assert(leaf::variant("Notes.txt", false, false, 1) == "Notes 2.txt");
    assert(leaf::variant("README", false, false, 2) == "README 3");
    assert(leaf::variant("v1.2", true, true, 1) == "v1.2 copy");
    assert(leaf::variant(".env", false, true, 1) == ".env copy");
    assert(leaf::variant("Արխիվ.zip", false, true, 1) == "Արխիվ copy.zip");
    assert(leaf::variant("untitled folder", true, false, 1) == "untitled folder 2");
    {
        // A folder handed over by the system reuses a tab that already shows it.
        leaf::Session shown;
        shown.restore({"/a", "/b", "/a"}, 2, {}, "/home");
        bool reused = shown.show("/a");
        assert(reused && shown.tabs().size() == 3 && shown.active() == 2);
        reused = shown.show("/b");
        assert(reused && shown.tabs().size() == 3 && shown.active() == 1);
        bool added = shown.show("/c");
        assert(added && shown.tabs().size() == 4 && shown.active() == 3 && shown.current().path == "/c");
        bool empty = shown.show("");
        assert(!empty && shown.tabs().size() == 4 && shown.active() == 3);
        // Only the folder on screen counts. One left behind in a tab's history does not.
        shown.current().navigate("/d");
        added = shown.show("/c");
        assert(added && shown.tabs().size() == 5 && shown.active() == 4);
    }
    std::mt19937 rng(19);
    for (int n = 0; n < 30000; ++n) {
        auto i = rng() % (s.tabs().size()+1);
        switch (rng() % 10) {
            case 0: if (s.tabs().size() < 40) s.open("x"); break;
            case 1: s.select(i); break;
            case 2: case 3: s.close(i); break;
            case 4: s.reopen(); break;
            case 5: s.current().navigate(std::to_string(n)); break;
            case 6: s.current().step(true); break;
            case 7: s.current().step(false); break;
            case 8: if (s.tabs().size() < 40) s.duplicate(i); break;
            case 9: {
                auto keep = s.current().path;
                auto count = s.tabs().size();
                s.move(i, rng() % (count + 1));
                assert(s.current().path == keep && s.tabs().size() == count);
                break;
            }
        }
        assert(s.active() < s.tabs().size() && !s.current().path.empty());
    }
    std::cout << "Leaf core tests passed (including 30,000 random actions).\n";
}
