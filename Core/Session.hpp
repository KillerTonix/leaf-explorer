#pragma once
#include <algorithm>
#include <cstddef>
#include <string>
#include <utility>
#include <vector>

namespace leaf {
using Path = std::string; // Opaque UTF-8. The host handles filesystem rules.

struct Tab {
    Path path;
    std::vector<Path> previous, next;

    void navigate(Path destination) {
        if (destination.empty() || destination == path) return;
        previous.push_back(path);
        if (previous.size() > 200) previous.erase(previous.begin());
        path = std::move(destination);
        next.clear();
    }
    bool step(bool forward) {
        auto &from = forward ? next : previous;
        auto &to = forward ? previous : next;
        if (from.empty()) return false;
        to.push_back(std::move(path));
        path = std::move(from.back());
        from.pop_back();
        return true;
    }
};

class Session {
    std::vector<Tab> tabs_, closed_;
    std::vector<Path> bookmarks_;
    std::size_t active_ = 0;
public:
    // The platform must supply a nonempty fallback. Only persist open locations.
    void restore(std::vector<Path> paths, std::size_t index,
                 std::vector<Path> bookmarks, const Path &fallback) {
        tabs_.clear();
        closed_.clear();
        bookmarks_.clear();
        for (auto &path : paths) if (!path.empty()) open(path);
        if (tabs_.empty()) open(fallback.empty() ? "." : fallback);
        active_ = std::min(index, tabs_.size() - 1);
        for (auto &path : bookmarks) if (!path.empty() && !marked(path)) bookmarks_.push_back(path);
    }
    const auto &tabs() const { return tabs_; }
    const auto &bookmarks() const { return bookmarks_; }
    std::size_t active() const { return active_; }
    Tab &current() { return tabs_.at(active_); }
    bool select(std::size_t i) {
        if (i >= tabs_.size()) return false;
        active_ = i;
        return true;
    }
    void open(Path path) {
        if (path.empty()) return;
        tabs_.push_back(Tab{std::move(path), {}, {}});
        active_ = tabs_.size() - 1;
    }
    // Brings a folder forward. The active tab wins if it already shows the folder, then any
    // other tab that does. Otherwise a new tab opens.
    bool show(Path path) {
        if (path.empty()) return false;
        if (tabs_[active_].path == path) return true;
        for (std::size_t i = 0; i < tabs_.size(); i++)
            if (tabs_[i].path == path) return select(i);
        open(std::move(path));
        return true;
    }
    bool close(std::size_t i) {
        if (i >= tabs_.size() || tabs_.size() == 1) return false;
        closed_.push_back(std::move(tabs_[i]));
        if (closed_.size() > 30) closed_.erase(closed_.begin());
        tabs_.erase(tabs_.begin() + i);
        if (i < active_ || active_ == tabs_.size()) --active_;
        return true;
    }
    // The copy keeps its own history and opens to the right of the original.
    bool duplicate(std::size_t i) {
        if (i >= tabs_.size()) return false;
        Tab copy = tabs_[i]; // Copy first. Inserting may move the original.
        tabs_.insert(tabs_.begin() + i + 1, std::move(copy));
        active_ = i + 1;
        return true;
    }
    // Reorder a tab. The tab that was active stays active.
    bool move(std::size_t from, std::size_t to) {
        if (from >= tabs_.size() || to >= tabs_.size()) return false;
        if (from == to) return true;
        Tab tab = std::move(tabs_[from]);
        tabs_.erase(tabs_.begin() + from);
        tabs_.insert(tabs_.begin() + to, std::move(tab));
        if (active_ == from) active_ = to;
        else if (from < active_ && active_ <= to) --active_;
        else if (to <= active_ && active_ < from) ++active_;
        return true;
    }
    bool reopen() {
        if (closed_.empty()) return false;
        tabs_.push_back(std::move(closed_.back()));
        closed_.pop_back();
        active_ = tabs_.size() - 1;
        return true;
    }
    bool marked(const Path &path) const {
        return std::find(bookmarks_.begin(), bookmarks_.end(), path) != bookmarks_.end();
    }
    // Reorder a bookmark. The others keep their relative order.
    bool moveBookmark(std::size_t from, std::size_t to) {
        if (from >= bookmarks_.size() || to >= bookmarks_.size()) return false;
        if (from == to) return true;
        Path mark = std::move(bookmarks_[from]);
        bookmarks_.erase(bookmarks_.begin() + from);
        bookmarks_.insert(bookmarks_.begin() + to, std::move(mark));
        return true;
    }
    void toggle(Path path) {
        if (path.empty()) return;
        auto it = std::find(bookmarks_.begin(), bookmarks_.end(), path);
        if (it == bookmarks_.end()) bookmarks_.push_back(std::move(path));
        else bookmarks_.erase(it);
    }
};
}
