#pragma once
#include <string>

namespace leaf {
// A name the platform may create inside a folder. Names are opaque UTF-8 like paths.
inline bool validName(const std::string &name) {
    return !name.empty() && name != "." && name != ".." &&
           name.find('/') == std::string::npos && name.find('\0') == std::string::npos;
}
// True when folder is item itself or lies inside it. Paths are compared as text.
inline bool inside(const std::string &folder, const std::string &item) {
    if (item.empty()) return false;
    if (folder == item) return true;
    const std::string prefix = item.back() == '/' ? item : item + '/';
    return folder.compare(0, prefix.size(), prefix) == 0;
}
// Candidate names for an item that must not replace an existing one. Attempt 0 is the name
// itself. Copies become "name copy.ext" then "name copy 2.ext". Other items become
// "name 2.ext". Folders and dot files keep their whole name before the suffix.
inline std::string variant(const std::string &name, bool folder, bool copy, int attempt) {
    if (attempt <= 0) return name;
    auto dot = folder ? std::string::npos : name.rfind('.');
    if (dot == 0 || dot == std::string::npos) dot = name.size();
    const std::string suffix = copy ? (attempt == 1 ? " copy" : " copy " + std::to_string(attempt))
                                    : " " + std::to_string(attempt + 1);
    return name.substr(0, dot) + suffix + name.substr(dot);
}
}
