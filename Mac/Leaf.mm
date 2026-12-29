// Leaf for macOS. AppKit owns all UI and file access. Session owns navigation.
#import <Cocoa/Cocoa.h>
#import <Quartz/Quartz.h>
#import <QuickLookThumbnailing/QuickLookThumbnailing.h>
#import <UniformTypeIdentifiers/UniformTypeIdentifiers.h>
#include "../Core/Session.hpp"
#include "../Core/Names.hpp"
#include <atomic>
#include <copyfile.h>
#include <fcntl.h>
#include <sys/stat.h>
#include <sys/xattr.h>
#include <memory>

static const CGFloat kTabWidth = 184, kTabMinWidth = 128, kTabGap = 4, kTabHeight = 32;
static const CGFloat kPaneWidth = 264;        // The preview pane, until its edge is dragged.
static const CGFloat kPaneMin = 200, kListMin = 535; // The least the pane and the listing beside it keep.
static const NSUInteger kSearchLimit = 5000;  // A search in subfolders shows this many results.
typedef std::shared_ptr<std::atomic<bool>> StopFlag; // Set to end background work that is no longer wanted.

static NSString *text(const leaf::Path &p) { return [NSString stringWithUTF8String:p.c_str()]; }
static leaf::Path pathOf(NSString *s) { return s.UTF8String ?: ""; }
static NSString *nameOf(NSString *s) { return s.lastPathComponent.length ? s.lastPathComponent : s; }
static NSNumber *numeric(id value) {
    return [value isKindOfClass:NSNumber.class] ? value : nil;
}
static NSImage *symbol(NSString *name, NSString *label, CGFloat size) {
    NSImageSymbolConfiguration *shape =
        [NSImageSymbolConfiguration configurationWithPointSize:size weight:NSFontWeightRegular];
    return [[NSImage imageWithSystemSymbolName:name accessibilityDescription:label]
        imageWithSymbolConfiguration:shape];
}
// The icon for a file row. An ordinary file takes the icon of its type, which needs no disk
// access and so stays quick on network shares. An application or other package shows its own.
static NSImage *fileIcon(NSDictionary *item) {
    static NSCache<NSString *, NSImage *> *byType;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ byType = [NSCache new]; });
    if ([item[@"own"] boolValue]) return [NSWorkspace.sharedWorkspace iconForFile:[item[@"URL"] path]];
    NSString *kind = [item[@"type"] length] ? item[@"type"] : UTTypeData.identifier;
    NSImage *icon = [byType objectForKey:kind];
    if (!icon) {
        icon = [NSWorkspace.sharedWorkspace iconForContentType:[UTType typeWithIdentifier:kind] ?: UTTypeData];
        [byType setObject:icon forKey:kind];
    }
    return icon;
}
static std::vector<leaf::Path> paths(NSArray *array) {
    std::vector<leaf::Path> result;
    for (id item in array)
        if ([item isKindOfClass:NSString.class] && [item isAbsolutePath]) result.push_back(pathOf(item));
    return result;
}
static NSMenuItem *command(NSMenu *menu, NSString *label, id target, SEL action, NSString *key) {
    NSMenuItem *item = [menu addItemWithTitle:label action:action keyEquivalent:key];
    item.target = target;
    return item;
}
// File copies and cuts travel on the system clipboard, so they also paste in Finder.
static NSPasteboard *clipboard() { return NSPasteboard.generalPasteboard; }
static BOOL holdsFiles(NSPasteboard *board) {
    return [board canReadObjectForClasses:@[NSURL.class]
                                  options:@{NSPasteboardURLReadingFileURLsOnlyKey:@YES}];
}
static NSArray<NSURL *> *fileURLs(NSPasteboard *board) {
    return [board readObjectsForClasses:@[NSURL.class]
                                options:@{NSPasteboardURLReadingFileURLsOnlyKey:@YES}] ?: @[];
}
// A folder Leaf can browse. Applications and other packages count as files.
static BOOL isFolder(NSString *path) {
    BOOL folder = NO;
    return [NSFileManager.defaultManager fileExistsAtPath:path isDirectory:&folder] && folder &&
           ![NSWorkspace.sharedWorkspace isFilePackageAtPath:path];
}
// The cursor badge for a drop that opens or bookmarks a folder without touching it.
static NSDragOperation badge(NSDragOperation mask) {
    for (NSDragOperation kind : {NSDragOperationLink, NSDragOperationCopy, NSDragOperationGeneric})
        if (mask & kind) return kind;
    return NSDragOperationNone;
}
// Checks the item itself. A broken link still occupies its name.
static BOOL present(NSString *path) {
    return [NSFileManager.defaultManager attributesOfItemAtPath:path error:nullptr] != nil;
}
// The first free name in a folder. Leaf never replaces an existing item.
static NSURL *freeURL(NSURL *folder, NSString *name, BOOL isFolder, BOOL copy) {
    for (int attempt = 0;; attempt++) {
        NSString *candidate = text(leaf::variant(pathOf(name), isFolder, copy, attempt));
        NSURL *url = [folder URLByAppendingPathComponent:candidate];
        if (!present(url.path)) return url;
    }
}
static BOOL isDark(NSAppearance *look) {
    return [[look bestMatchFromAppearancesWithNames:@[NSAppearanceNameAqua, NSAppearanceNameDarkAqua]]
        isEqualToString:NSAppearanceNameDarkAqua];
}
// Greys that follow light and dark appearance.
static NSColor *shade(CGFloat light, CGFloat dark) {
    return [NSColor colorWithName:nil dynamicProvider:^NSColor *(NSAppearance *look) {
        return [NSColor colorWithWhite:isDark(look) ? dark : light alpha:1];
    }];
}
// The highlight color. Settings can replace the system accent.
static NSColor *chosenAccent = nil;
static NSColor *accentColor() { return chosenAccent ?: NSColor.controlAccentColor; }
static NSColor *chromeColor() { return shade(0.925, 0.17); }
static NSColor *headerColor() { return shade(0.955, 0.20); }
static NSColor *lineColor() { return shade(0.82, 0.30); }
static NSColor *glyphColor() { return shade(0.28, 0.80); }
// Actions that rebuild the strips run after the click that triggered them has finished.
static void sendLater(SEL action, id target, id sender) {
    dispatch_async(dispatch_get_main_queue(), ^{ [NSApp sendAction:action to:target from:sender]; });
}

@interface Backdrop : NSView
@end
@implementation Backdrop
- (void)drawRect:(NSRect)dirty {
    [chromeColor() setFill];
    NSRectFill(dirty);
}
@end

// A row that stands for a whole tree: a folder or a package. A link to a folder is left out,
// because its contents belong to another place.
static BOOL holdsTree(NSDictionary *row) {
    return ([row[@"dir"] boolValue] || [row[@"own"] boolValue]) && ![row[@"link"] boolValue];
}
// Order a listing. Folders stay first. Within each group the chosen column decides and the
// name settles ties. Under Size, folders keep their name order unless `sizes` knows what they
// hold. It maps a folder's path to its bytes, and a folder not yet added up sorts as smallest.
static NSArray<NSDictionary *> *sortRows(NSArray<NSDictionary *> *rows, NSString *key, BOOL up,
                                         NSDictionary<NSString *, NSNumber *> *sizes) {
    auto weight = [sizes](NSDictionary *row) -> NSNumber * {
        if (!sizes || !holdsTree(row)) return row[@"bytes"];
        return sizes[[row[@"URL"] path]] ?: @-1;
    };
    return [rows sortedArrayUsingComparator:^NSComparisonResult(NSDictionary *a, NSDictionary *b) {
        BOOL folder = [a[@"dir"] boolValue];
        if (folder != [b[@"dir"] boolValue]) return folder ? NSOrderedAscending : NSOrderedDescending;
        NSComparisonResult byName = [a[@"Name"] localizedStandardCompare:b[@"Name"]];
        NSComparisonResult order = byName;
        if ([key isEqual:@"Modified"]) order = [a[@"when"] compare:b[@"when"]];
        else if ([key isEqual:@"Size"]) order = folder && !sizes ? NSOrderedSame : [weight(a) compare:weight(b)];
        if (order == NSOrderedSame) return byName;
        return up ? order : (NSComparisonResult)-order;
    }];
}

// One reversible change on disk. Undoing a change runs the opposite steps.
typedef NS_ENUM(NSInteger, StepKind) { StepMove, StepTrash, StepRestore };
@interface Step : NSObject
@property StepKind kind;
@property NSURL *from, *to; // A trash step has no destination. The Trash picks one.
@end
@implementation Step
+ (Step *)kind:(StepKind)kind from:(NSURL *)from to:(NSURL *)to {
    Step *step = [Step new];
    step.kind = kind;
    step.from = from;
    step.to = to;
    return step;
}
@end
// A change the user can undo or redo, with the steps that reverse it.
@interface Change : NSObject
@property (copy) NSString *name;
@property NSArray<Step *> *steps;
@end
@implementation Change
@end

// Work on files that runs off the main thread. The status bar reads these counters.
@interface Job : NSObject {
@public
    std::atomic<long long> total, done; // Bytes when `bytes` is set and `sized` is true. Otherwise
                                        // the entries an archive job has handled and, if known, has to.
    std::atomic<int> index, count;      // The item in hand and how many there are.
    std::atomic<bool> stop, sized;
}
@property (copy) NSString *verb;
@property BOOL bytes;
@property NSTimeInterval began;
@end
@implementation Job
@end

// The bytes in the files of this item: what a copy has to write and what a folder holds.
static long long bytesIn(NSURL *url, const std::atomic<bool> &stop) {
    NSArray *keys = @[NSURLIsRegularFileKey, NSURLFileSizeKey];
    NSDictionary *own = [url resourceValuesForKeys:@[NSURLIsRegularFileKey, NSURLFileSizeKey, NSURLIsDirectoryKey,
                                                     NSURLIsSymbolicLinkKey] error:nullptr];
    if (numeric(own[NSURLIsRegularFileKey]).boolValue) return numeric(own[NSURLFileSizeKey]).longLongValue;
    if (!numeric(own[NSURLIsDirectoryKey]).boolValue || numeric(own[NSURLIsSymbolicLinkKey]).boolValue) return 0;
    long long sum = 0;
    for (NSURL *each in [NSFileManager.defaultManager enumeratorAtURL:url includingPropertiesForKeys:keys
                                                              options:(NSDirectoryEnumerationOptions)0 errorHandler:nil]) {
        if (stop) break;
        @autoreleasepool {
            NSDictionary *props = [each resourceValuesForKeys:keys error:nullptr];
            if (numeric(props[NSURLIsRegularFileKey]).boolValue) sum += numeric(props[NSURLFileSizeKey]).longLongValue;
        }
    }
    return sum;
}
struct CopyRun {
    Job *job;
    long long base;  // Bytes finished before the file in hand.
    NSString *why;
};
static int copyStatus(int what, int stage, copyfile_state_t state, const char *source, const char *, void *context) {
    CopyRun *run = (CopyRun *)context;
    if (run->job->stop) return COPYFILE_QUIT;
    if (stage == COPYFILE_ERR) {
        NSString *name = [NSFileManager.defaultManager stringWithFileSystemRepresentation:source length:strlen(source)];
        run->why = [NSString stringWithFormat:@"“%@” could not be copied. %s.", name.lastPathComponent, strerror(errno)];
        return COPYFILE_QUIT;
    }
    if (what == COPYFILE_COPY_DATA && stage == COPYFILE_PROGRESS) {
        off_t copied = 0;
        copyfile_state_get(state, COPYFILE_STATE_COPIED, &copied);
        run->job->done = run->base + copied;
    } else if (what == COPYFILE_RECURSE_FILE && stage == COPYFILE_FINISH) {
        struct stat info;
        if (!lstat(source, &info) && S_ISREG(info.st_mode)) run->base += info.st_size;
        run->job->done = run->base;
    }
    return COPYFILE_CONTINUE;
}
// Copies one item and reports progress in bytes. It refuses to write over anything, clones
// where the volume can and copies a symbolic link as a link. Returns nil on success.
static NSString *copyItem(NSURL *source, NSURL *target, Job *job) {
    CopyRun run = {job, job->done.load(), nil};
    copyfile_state_t state = copyfile_state_alloc();
    copyfile_state_set(state, COPYFILE_STATE_STATUS_CB, (const void *)copyStatus);
    copyfile_state_set(state, COPYFILE_STATE_STATUS_CTX, &run);
    int result = copyfile(source.fileSystemRepresentation, target.fileSystemRepresentation, state,
        COPYFILE_ALL | COPYFILE_RECURSIVE | COPYFILE_CLONE | COPYFILE_EXCL | COPYFILE_NOFOLLOW);
    int reason = errno;
    copyfile_state_free(state);
    if (!result) return nil;
    return run.why ?: [NSString stringWithFormat:@"“%@” could not be copied. %s.", source.lastPathComponent, strerror(reason)];
}
// Reads an item the way Finder does: the apps that present it get to finish with it first and
// hold off while the block runs. A file copied in a remote desktop session is an empty
// placeholder until its app is asked this way. Returns nil when the block ran. Stopping the
// job ends the wait.
static NSString *readSettled(NSURL *source, Job *job, void (^block)(NSURL *)) {
    NSFileCoordinator *coordinator = [[NSFileCoordinator alloc] initWithFilePresenter:nil];
    dispatch_source_t watch = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0,
                                                     dispatch_get_global_queue(QOS_CLASS_UTILITY, 0));
    dispatch_source_set_timer(watch, DISPATCH_TIME_NOW, NSEC_PER_SEC / 10, NSEC_PER_SEC / 50);
    dispatch_source_set_event_handler(watch, ^{
        if (job->stop) [coordinator cancel];
    });
    dispatch_resume(watch);
    NSError *error = nil;
    [coordinator coordinateReadingItemAtURL:source options:NSFileCoordinatorReadingWithoutChanges error:&error
                                 byAccessor:^(NSURL *settled) {
        dispatch_source_cancel(watch);
        block(settled);
    }];
    dispatch_source_cancel(watch);
    if (!error) return nil;
    return [NSString stringWithFormat:@"“%@” could not be copied. %@", source.lastPathComponent, error.localizedDescription];
}
// Runs steps and returns the steps that reverse the ones that worked. A step never writes over
// an existing item. Steps not reached because the job was stopped come back in `left`.
static NSArray<Step *> *perform(NSArray<Step *> *steps, Job *job, NSMutableArray<NSString *> *problems,
                                NSArray<Step *> **left) {
    NSFileManager *files = [NSFileManager new];
    NSMutableArray<Step *> *reverse = [NSMutableArray array];
    NSUInteger at = 0;
    for (; at < steps.count && !job->stop; at++) {
        Step *step = steps[at];
        job->index = (int)at + 1;
        NSError *error = nil;
        NSString *name = (step.kind == StepTrash ? step.from : step.to).lastPathComponent;
        if (step.kind == StepTrash) {
            NSURL *resting = nil;
            if ([files trashItemAtURL:step.from resultingItemURL:&resting error:&error] && resting)
                [reverse addObject:[Step kind:StepRestore from:resting to:step.from]];
            else [problems addObject:error.localizedDescription ?: [NSString stringWithFormat:@"“%@” could not be moved to the Trash.", name]];
            continue;
        }
        // A change of letter case names the same item on most Mac volumes.
        BOOL sameItem = [step.from.path caseInsensitiveCompare:step.to.path] == NSOrderedSame;
        if (!sameItem && present(step.to.path)) {
            [problems addObject:[NSString stringWithFormat:@"“%@” stays where it is. An item with that name is already in “%@”.",
                                 name, step.to.URLByDeletingLastPathComponent.lastPathComponent]];
            continue;
        }
        if (![files moveItemAtURL:step.from toURL:step.to error:&error]) {
            [problems addObject:error.localizedDescription];
            continue;
        }
        [reverse addObject:step.kind == StepRestore ? [Step kind:StepTrash from:step.to to:nil]
                                                    : [Step kind:StepMove from:step.to to:step.from]];
    }
    if (left) *left = [steps subarrayWithRange:NSMakeRange(at, steps.count - at)];
    return reverse;
}

// What a row needs to know about an item.
static NSArray<NSURLResourceKey> *rowKeys() {
    return @[NSURLIsDirectoryKey, NSURLIsPackageKey, NSURLFileSizeKey,
             NSURLContentModificationDateKey, NSURLIsSymbolicLinkKey, NSURLContentTypeKey];
}
// One row of a listing. A search result passes the folder that was searched and also says
// where below it the item lies. Runs off the main thread.
static NSDictionary *rowFor(NSURL *url, NSString *searched) {
    NSDictionary *props = [url resourceValuesForKeys:rowKeys() error:nullptr];
    BOOL link = numeric(props[NSURLIsSymbolicLinkKey]).boolValue;
    BOOL directory = numeric(props[NSURLIsDirectoryKey]).boolValue && !numeric(props[NSURLIsPackageKey]).boolValue;
    if (link) {
        BOOL isDir = NO;
        [NSFileManager.defaultManager fileExistsAtPath:url.path isDirectory:&isDir];
        directory = isDir && ![NSWorkspace.sharedWorkspace isFilePackageAtPath:url.path];
    }
    NSDate *date = props[NSURLContentModificationDateKey];
    if (![date isKindOfClass:NSDate.class]) date = nil;
    NSNumber *bytes = numeric(props[NSURLFileSizeKey]);
    UTType *type = props[NSURLContentTypeKey];
    if (![type isKindOfClass:UTType.class]) type = nil;
    NSDictionary *row = @{@"URL":url, @"Name":url.lastPathComponent, @"dir":@(directory), @"link":@(link),
        @"type":type.identifier ?: @"", @"own":@(numeric(props[NSURLIsPackageKey]).boolValue),
        @"when":date ?: NSDate.distantPast, @"bytes":bytes ?: @0,
        @"Modified":date ? [NSDateFormatter localizedStringFromDate:date
                     dateStyle:NSDateFormatterMediumStyle timeStyle:NSDateFormatterShortStyle] : @"—",
        @"Size":directory || !bytes ? @"—" : [NSByteCountFormatter stringFromByteCount:bytes.longLongValue
                                                                       countStyle:NSByteCountFormatterCountStyleFile]};
    if (!searched) return row;
    // The path of the item's folder, starting at the folder that was searched.
    NSString *where = url.path.stringByDeletingLastPathComponent, *above = searched.stringByDeletingLastPathComponent;
    if ([where hasPrefix:above] && where.length > above.length) {
        where = [where substringFromIndex:above.length];
        if ([where hasPrefix:@"/"]) where = [where substringFromIndex:1];
    }
    NSMutableDictionary *result = [row mutableCopy];
    result[@"Where"] = where;
    return result;
}
// Reads one folder into unsorted rows. Runs off the main thread.
static NSArray<NSDictionary *> *listFolder(NSString *p, BOOL hidden, NSError **error) {
    NSDirectoryEnumerationOptions opts = hidden ? (NSDirectoryEnumerationOptions)0 :
                                                  NSDirectoryEnumerationSkipsHiddenFiles;
    NSURL *folder = [NSURL fileURLWithPath:p isDirectory:YES];
    NSArray *items = [NSFileManager.defaultManager contentsOfDirectoryAtURL:folder
              includingPropertiesForKeys:rowKeys() options:opts error:error];
    NSMutableArray *rows = [NSMutableArray arrayWithCapacity:items.count];
    for (NSURL *url in items) {
        @autoreleasepool { [rows addObject:rowFor(url, nil)]; }
    }
    return rows;
}
// Walks the whole tree below a folder for names that contain the text. Matches are handed over
// in batches while the walk goes on, and the last call says the walk is done. Hidden items
// follow the setting and the insides of packages are skipped. Runs off the main thread.
static void findBelow(NSString *folder, NSString *wanted, BOOL hidden, const std::atomic<bool> &stop,
                      void (^hand)(NSArray<NSDictionary *> *batch, BOOL done, BOOL capped)) {
    NSDirectoryEnumerationOptions opts = NSDirectoryEnumerationSkipsPackageDescendants |
        (hidden ? (NSDirectoryEnumerationOptions)0 : NSDirectoryEnumerationSkipsHiddenFiles);
    NSDirectoryEnumerator<NSURL *> *walk = [[NSFileManager new]
        enumeratorAtURL:[NSURL fileURLWithPath:folder isDirectory:YES] includingPropertiesForKeys:nil
        options:opts errorHandler:^BOOL(NSURL *, NSError *) { return YES; }];
    NSMutableArray<NSDictionary *> *batch = [NSMutableArray array];
    NSUInteger total = 0;
    CFAbsoluteTime sent = CFAbsoluteTimeGetCurrent();
    for (;;) {
        if (stop) return;
        @autoreleasepool {
            NSURL *url = walk.nextObject;
            if (!url) break;
            if ([url.lastPathComponent localizedCaseInsensitiveContainsString:wanted]) {
                [batch addObject:rowFor(url, folder)];
                total++;
            }
        }
        if (total >= kSearchLimit) { hand(batch, YES, YES); return; }
        if (batch.count && CFAbsoluteTimeGetCurrent() - sent > 0.25) {
            hand([batch copy], NO, NO);
            [batch removeAllObjects];
            sent = CFAbsoluteTimeGetCurrent();
        }
    }
    hand(batch, YES, NO);
}

// Archives. The system's own bsdtar reads and writes them, so Leaf carries no archive code.
// The name of the folder an archive unpacks into, or nil for a file Leaf does not unpack.
static NSString *archiveStem(NSString *name) {
    NSString *lower = name.lowercaseString;
    for (NSString *ending in @[@".tar.gz", @".tar.bz2", @".tar.xz", @".zip", @".7z", @".tar", @".tgz",
                               @".tbz2", @".tbz", @".txz"])
        if ([lower hasSuffix:ending] && lower.length > ending.length)
            return [name substringToIndex:name.length - ending.length];
    return nil;
}
// Runs the archive tool and counts the entries it reports in the job. Returns nil when the
// tool succeeded and the reason when it did not. Stopping the job ends the tool.
static NSString *runTar(NSArray<NSString *> *arguments, NSFileHandle *output, Job *job) {
    NSTask *tool = [NSTask new];
    tool.executableURL = [NSURL fileURLWithPath:@"/usr/bin/bsdtar"];
    tool.arguments = arguments;
    // Names inside an archive are UTF-8. Without a UTF-8 locale the tool garbles other alphabets.
    NSMutableDictionary *around = [NSProcessInfo.processInfo.environment mutableCopy];
    around[@"LC_ALL"] = @"en_US.UTF-8";
    tool.environment = around;
    tool.standardInput = NSFileHandle.fileHandleWithNullDevice;
    tool.standardOutput = output ?: NSFileHandle.fileHandleWithNullDevice;
    NSPipe *pipe = [NSPipe pipe];
    tool.standardError = pipe;
    NSError *error = nil;
    if (![tool launchAndReturnError:&error]) return error.localizedDescription;
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
        while (tool.isRunning) {
            if (job->stop) { [tool terminate]; break; }
            usleep(50000);
        }
    });
    // With -v the tool writes one line per entry, "a name" or "x name", and its complaints.
    // A complaint may end in an error number that says nothing.
    auto plain = [](NSString *line) {
        NSRange tail = [line rangeOfString:@": (Undefined|Unknown) error: -?[0-9]+$" options:NSRegularExpressionSearch];
        return [(tail.location == NSNotFound ? line : [line substringToIndex:tail.location]) stringByAppendingString:@"."];
    };
    NSMutableData *held = [NSMutableData data];
    NSMutableArray<NSString *> *said = [NSMutableArray array], *doubts = [NSMutableArray array];
    NSData *prompt = [@"Enter passphrase:" dataUsingEncoding:NSUTF8StringEncoding];
    BOOL locked = NO;
    for (;;) {
        @autoreleasepool {
            NSData *chunk = pipe.fileHandleForReading.availableData;
            if (!chunk.length) break;
            [held appendData:chunk];
            const char *bytes = (const char *)held.bytes;
            NSUInteger start = 0;
            for (NSUInteger i = 0; i < held.length; i++) {
                if (bytes[i] != '\n') continue;
                NSString *line = [[NSString alloc] initWithBytes:bytes + start length:i - start encoding:NSUTF8StringEncoding];
                start = i + 1;
                if ([line hasPrefix:@"a "] || [line hasPrefix:@"x "]) {
                    job->done++;
                    // An entry the tool refused carries the reason after its name.
                    if ([line containsString:@": "]) {
                        [doubts addObject:plain([line substringFromIndex:2])];
                        if (doubts.count > 2) [doubts removeObjectAtIndex:0];
                    }
                } else if ([line hasPrefix:@"bsdtar: "] && ![line containsString:@"Error exit delayed"] &&
                           ![line containsString:@"Removing leading"]) {
                    [said addObject:plain([line substringFromIndex:8])];
                    if (said.count > 2) [said removeObjectAtIndex:0];
                }
            }
            [held replaceBytesInRange:NSMakeRange(0, start) withBytes:NULL length:0];
            // A protected archive makes the tool ask for a password, which nobody can answer here.
            if (!locked && [held rangeOfData:prompt options:0 range:NSMakeRange(0, held.length)].location != NSNotFound) {
                locked = YES;
                [tool terminate];
            }
            if (held.length > 65536) held.length = 0;
        }
    }
    [tool waitUntilExit];
    if (job->stop) return @"Stopped.";
    if (locked) return @"It is protected by a password, which Leaf cannot enter.";
    if (tool.terminationReason == NSTaskTerminationReasonExit && !tool.terminationStatus) return nil;
    [said addObjectsFromArray:doubts];
    return said.count ? [said componentsJoinedByString:@" "] : @"The archive tool failed.";
}
// How many entries an archive of this item will have: the item and everything below it.
static long long entriesIn(NSURL *url, const std::atomic<bool> &stop) {
    long long count = 1;
    NSNumber *folder = nil, *link = nil;
    [url getResourceValue:&folder forKey:NSURLIsDirectoryKey error:nullptr];
    [url getResourceValue:&link forKey:NSURLIsSymbolicLinkKey error:nullptr];
    if (!folder.boolValue || link.boolValue) return count;
    NSDirectoryEnumerator *walk = [[NSFileManager new] enumeratorAtURL:url includingPropertiesForKeys:nil
        options:(NSDirectoryEnumerationOptions)0 errorHandler:^BOOL(NSURL *, NSError *) { return YES; }];
    for (;;) {
        @autoreleasepool {
            if (stop || !walk.nextObject) break;
            count++;
        }
    }
    return count;
}
// A downloaded archive is quarantined by macOS. What comes out of it must be too, or an app
// inside would open without the usual check.
static void passQuarantine(NSURL *archive, NSURL *folder) {
    static const char *mark = "com.apple.quarantine";
    char value[1024];
    ssize_t length = getxattr(archive.fileSystemRepresentation, mark, value, sizeof value, 0, XATTR_NOFOLLOW);
    if (length <= 0) return;
    setxattr(folder.fileSystemRepresentation, mark, value, length, 0, XATTR_NOFOLLOW);
    NSDirectoryEnumerator<NSURL *> *walk = [[NSFileManager new] enumeratorAtURL:folder includingPropertiesForKeys:nil
        options:(NSDirectoryEnumerationOptions)0 errorHandler:^BOOL(NSURL *, NSError *) { return YES; }];
    for (;;) {
        @autoreleasepool {
            NSURL *each = walk.nextObject;
            if (!each) break;
            setxattr(each.fileSystemRepresentation, mark, value, length, 0, XATTR_NOFOLLOW);
        }
    }
}

// A picture of the file itself, from Quick Look. One made before is handed over at once.
// Otherwise it arrives later on the main thread, and only if the file has a picture. The
// request that is returned can be cancelled.
static QLThumbnailGenerationRequest *picture(NSDictionary *item, CGFloat side, CGFloat scale, void (^then)(NSImage *)) {
    static NSCache<NSString *, NSImage *> *made;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        made = [NSCache new];
        made.totalCostLimit = 128 << 20;
    });
    NSURL *url = item[@"URL"];
    NSUInteger pixels = (NSUInteger)(side * scale);
    // A file that changes gets a new picture.
    NSString *key = [NSString stringWithFormat:@"%@|%@|%@|%lu", url.path, item[@"when"], item[@"bytes"], (unsigned long)pixels];
    NSImage *ready = [made objectForKey:key];
    if (ready) { then(ready); return nil; }
    QLThumbnailGenerationRequest *request = [[QLThumbnailGenerationRequest alloc] initWithFileAtURL:url
        size:CGSizeMake(side, side) scale:scale representationTypes:QLThumbnailGenerationRequestRepresentationTypeThumbnail];
    request.iconMode = YES;
    [QLThumbnailGenerator.sharedGenerator generateBestRepresentationForRequest:request
        completionHandler:^(QLThumbnailRepresentation *found, NSError *) {
            NSImage *image = found.NSImage;
            if (!image) return;
            dispatch_async(dispatch_get_main_queue(), ^{
                [made setObject:image forKey:key cost:pixels * pixels * 4];
                then(image);
            });
        }];
    return request;
}

// A column header. The sorted column shows an arrow. 1 points up for ascending.
@interface HeaderCell : NSTableHeaderCell
@property NSInteger arrow;
@end
@implementation HeaderCell
- (void)drawWithFrame:(NSRect)frame inView:(NSView *)view {
    [headerColor() setFill];
    NSRectFill(frame);
    [lineColor() setFill];
    NSRectFill(NSMakeRect(NSMinX(frame), NSMaxY(frame) - 1, NSWidth(frame), 1));
    if (NSMaxX(frame) < NSMaxX(view.bounds) - 1)
        NSRectFill(NSMakeRect(NSMaxX(frame) - 1, NSMinY(frame), 1, NSHeight(frame)));
    NSDictionary *style = @{NSFontAttributeName:[NSFont systemFontOfSize:13],
                            NSForegroundColorAttributeName:NSColor.labelColor};
    CGFloat height = [self.stringValue sizeWithAttributes:style].height;
    CGFloat inset = NSMinX(frame) < 1 ? 18 : 13;
    [self.stringValue drawAtPoint:NSMakePoint(NSMinX(frame) + inset, NSMidY(frame) - height / 2)
                   withAttributes:style];
    if (!self.arrow) return;
    CGFloat x = NSMaxX(frame) - 18, y = NSMidY(frame);
    CGFloat tip = 3 * self.arrow * (view.isFlipped ? -1 : 1);
    NSBezierPath *mark = [NSBezierPath bezierPath];
    [mark moveToPoint:NSMakePoint(x - 4.5, y - tip)];
    [mark lineToPoint:NSMakePoint(x, y + tip)];
    [mark lineToPoint:NSMakePoint(x + 4.5, y - tip)];
    mark.lineWidth = 1.6;
    mark.lineCapStyle = NSLineCapStyleRound;
    mark.lineJoinStyle = NSLineJoinStyleRound;
    [NSColor.secondaryLabelColor setStroke];
    [mark stroke];
}
- (void)highlight:(BOOL)flag withFrame:(NSRect)frame inView:(NSView *)view {
    [self drawWithFrame:frame inView:view];
}
@end

// The controller decides what a drop of files into a folder does. No folder means the one on screen.
@protocol DropHost
- (NSDragOperation)dropKind:(id<NSDraggingInfo>)info into:(NSString *)folder;
- (BOOL)acceptDrop:(id<NSDraggingInfo>)info into:(NSString *)folder;
@end

// A horizontal strip. Folders dropped on it, outside any tab, are handed to dropFolders.
@interface StripView : NSScrollView
@property (copy) void (^dropFolders)(NSArray<NSURL *> *folders);
@end
@implementation StripView
- (NSArray<NSURL *> *)folders:(id<NSDraggingInfo>)info {
    NSArray<NSURL *> *urls = fileURLs(info.draggingPasteboard);
    return [urls objectsAtIndexes:[urls indexesOfObjectsPassingTest:^BOOL(NSURL *url, NSUInteger, BOOL *) {
        return isFolder(url.path);
    }]];
}
- (NSDragOperation)draggingEntered:(id<NSDraggingInfo>)info {
    return self.dropFolders && [self folders:info].count ? badge(info.draggingSourceOperationMask)
                                                         : NSDragOperationNone;
}
- (NSDragOperation)draggingUpdated:(id<NSDraggingInfo>)info { return [self draggingEntered:info]; }
- (BOOL)performDragOperation:(id<NSDraggingInfo>)info {
    NSArray<NSURL *> *folders = [self folders:info];
    if (!self.dropFolders || !folders.count) return NO;
    // The handler rebuilds the strip. Let the drop finish first.
    dispatch_async(dispatch_get_main_queue(), ^{ self.dropFolders(folders); });
    return YES;
}
@end

// A borderless button. With a moveAction it can also be dragged along its strip to reorder.
@interface LeafButton : NSButton
@property SEL middleAction, moveAction;
@property (readonly) NSInteger destination;
@end
@implementation LeafButton
// Follow the pointer until the button comes up. A press that stays put is a click. One that
// travels carries the button along the strip while its neighbors make room.
- (void)mouseDown:(NSEvent *)event {
    if (!self.moveAction) {
        [super mouseDown:event];
        return;
    }
    __attribute__((objc_precise_lifetime)) LeafButton *keep = self; // The action may rebuild the strip.
    NSView *bar = self.superview;
    NSArray<NSView *> *order = [bar.subviews copy];
    std::vector<CGFloat> middles;
    for (NSView *other in order) middles.push_back(NSMidX(other.frame));
    const CGFloat gap = order.count > 1 ? NSMinX(order[1].frame) - NSMaxX(order[0].frame) : 0;
    const NSUInteger me = [order indexOfObject:self];
    const CGFloat width = NSWidth(self.frame), home = NSMinX(self.frame);
    const CGFloat limit = NSMaxX(order.lastObject.frame) - width;
    const CGFloat grab = [bar convertPoint:event.locationInWindow fromView:nil].x - home;
    BOOL dragging = NO, inside = YES;
    [self highlight:YES];
    for (;;) {
        NSEvent *next = [self.window nextEventMatchingMask:NSEventMaskLeftMouseDragged | NSEventMaskLeftMouseUp];
        if (!next) break;
        NSPoint point = [bar convertPoint:next.locationInWindow fromView:nil];
        inside = NSPointInRect(point, self.frame);
        if (next.type == NSEventTypeLeftMouseUp) break;
        CGFloat x = point.x - grab;
        if (!dragging && fabs(x - home) < 5) continue;
        if (!dragging) {
            dragging = YES;
            [self highlight:NO];
            self.wantsLayer = YES;
            self.layer.zPosition = 1;
        }
        x = MAX(0, MIN(x, limit));
        [self setFrameOrigin:NSMakePoint(x, NSMinY(self.frame))];
        [self autoscroll:next];
        // A neighbor is passed once the leading edge of this button crosses its resting middle.
        // That is the right edge for neighbors that began on the right.
        NSInteger slot = 0;
        for (NSUInteger i = 0; i < order.count; i++)
            if (order[i] != self && middles[i] < (i < me ? x : x + width)) slot++;
        _destination = slot;
        NSInteger place = 0;
        CGFloat cursor = 0;
        [NSAnimationContext beginGrouping];
        NSAnimationContext.currentContext.duration = 0.12;
        for (NSView *other in order) {
            if (other == self) continue;
            if (place++ == slot) cursor += width + gap;
            [other.animator setFrameOrigin:NSMakePoint(cursor, NSMinY(other.frame))];
            cursor += NSWidth(other.frame) + gap;
        }
        [NSAnimationContext endGrouping];
    }
    [self highlight:NO];
    if (dragging) [NSApp sendAction:self.moveAction to:self.target from:self];
    else if (inside) [NSApp sendAction:self.action to:self.target from:self];
}
- (void)otherMouseDown:(NSEvent *)event {
    if (event.buttonNumber == 2 && self.middleAction) sendLater(self.middleAction, self.target, self);
    else [super otherMouseDown:event];
}
@end

// One tab in the strip. A click selects it and a drag reorders it. A middle-click or its
// close button closes it. Files dropped on it go into its folder.
@interface TabView : NSView
@property (readonly) BOOL active;
@property (readonly) NSInteger destination;
- (instancetype)initWithPath:(NSString *)path index:(NSInteger)i active:(BOOL)active owner:(id)owner;
@end
@implementation TabView {
    NSImageView *icon;
    NSTextField *label;
    LeafButton *close;
    NSInteger index;
    NSString *folder;
    __weak id target;
    BOOL hover, dropping;
}
- (instancetype)initWithPath:(NSString *)path index:(NSInteger)i active:(BOOL)active owner:(id)owner {
    if (!(self = [super initWithFrame:NSMakeRect(0, 0, kTabWidth, kTabHeight)])) return nil;
    index = i;
    target = owner;
    _active = active;
    _destination = i;
    folder = path;
    self.toolTip = path;
    [self registerForDraggedTypes:@[NSPasteboardTypeFileURL]];
    NSColor *tint = active ? accentColor() : NSColor.secondaryLabelColor;
    icon = [[NSImageView alloc] initWithFrame:NSZeroRect];
    icon.image = symbol(@"folder.fill", nil, 15);
    icon.contentTintColor = tint;
    [self addSubview:icon];
    label = [NSTextField labelWithString:nameOf(path)];
    label.font = [NSFont systemFontOfSize:13];
    label.lineBreakMode = NSLineBreakByTruncatingTail;
    [self addSubview:label];
    close = [[LeafButton alloc] initWithFrame:NSZeroRect];
    close.title = @"";
    close.bordered = NO;
    close.imagePosition = NSImageOnly;
    close.image = symbol(@"xmark", @"Close tab", 10);
    close.contentTintColor = tint;
    close.toolTip = @"Close tab";
    [close setAccessibilityLabel:[@"Close tab " stringByAppendingString:nameOf(path)]];
    close.target = owner;
    close.action = @selector(closeTab:);
    close.tag = i;
    [self addSubview:close];
    [self setFrameSize:self.frame.size];
    [self addTrackingArea:[[NSTrackingArea alloc] initWithRect:NSZeroRect
        options:NSTrackingMouseEnteredAndExited | NSTrackingActiveInActiveApp | NSTrackingInVisibleRect
        owner:self userInfo:nil]];
    [self setAccessibilityElement:YES];
    [self setAccessibilityRole:NSAccessibilityRadioButtonRole];
    [self setAccessibilityLabel:nameOf(path)];
    [self setAccessibilityValue:@(active)];
    return self;
}
- (NSInteger)tag { return index; }
// Narrow tabs tighten their padding so the folder name keeps room.
- (void)setFrameSize:(NSSize)size {
    [super setFrameSize:size];
    BOOL snug = size.width < 150;
    CGFloat left = snug ? 36 : 46, right = snug ? 27 : 33;
    icon.frame = NSMakeRect(snug ? 8 : 13, 6, 24, 20);
    label.frame = NSMakeRect(left, 7, size.width - left - right, 18);
    close.frame = NSMakeRect(size.width - (snug ? 25 : 31), 5, 22, 22);
}
- (void)drawRect:(NSRect)dirty {
    BOOL night = isDark(self.effectiveAppearance);
    NSBezierPath *shape = [NSBezierPath bezierPathWithRoundedRect:NSInsetRect(self.bounds, 0.5, 0.5)
                                                          xRadius:6 yRadius:6];
    NSColor *accent = accentColor();
    if (self.active) {
        [NSColor.textBackgroundColor setFill];
        [shape fill];
        [[accent colorWithAlphaComponent:night ? 0.32 : 0.20] setFill];
        [shape fill];
        [[accent colorWithAlphaComponent:night ? 0.60 : 0.40] setStroke];
    } else {
        [[NSColor colorWithWhite:1 alpha:night ? (hover ? 0.11 : 0.05) : (hover ? 0.85 : 0.40)] setFill];
        [shape fill];
        [[NSColor colorWithWhite:night ? 1 : 0 alpha:night ? 0.16 : 0.15] setStroke];
    }
    [shape stroke];
    if (!dropping) return;
    shape = [NSBezierPath bezierPathWithRoundedRect:NSInsetRect(self.bounds, 1.5, 1.5) xRadius:5 yRadius:5];
    shape.lineWidth = 2;
    [accent setStroke];
    [shape stroke];
}
- (NSView *)hitTest:(NSPoint)point {
    NSView *hit = [super hitTest:point];
    return !hit || [hit isKindOfClass:NSButton.class] ? hit : self;
}
// Follow the pointer until the button comes up. A press that stays put selects the tab. One
// that travels carries the tab along the strip while the others make room.
- (void)mouseDown:(NSEvent *)event {
    NSView *bar = self.superview;
    NSArray<NSView *> *order = [bar.subviews copy];
    CGFloat step = NSWidth(self.frame) + kTabGap, home = NSMinX(self.frame);
    CGFloat grab = [bar convertPoint:event.locationInWindow fromView:nil].x - home;
    BOOL dragging = NO;
    for (;;) {
        NSEvent *next = [self.window nextEventMatchingMask:NSEventMaskLeftMouseDragged | NSEventMaskLeftMouseUp];
        if (!next || next.type == NSEventTypeLeftMouseUp) break;
        CGFloat x = [bar convertPoint:next.locationInWindow fromView:nil].x - grab;
        if (!dragging && fabs(x - home) < 5) continue;
        if (!dragging) {
            dragging = YES;
            self.wantsLayer = YES;
            self.layer.zPosition = 1;
        }
        x = MAX(0, MIN(x, step * (order.count - 1)));
        [self setFrameOrigin:NSMakePoint(x, NSMinY(self.frame))];
        [self autoscroll:next];
        _destination = lround(x / step);
        NSInteger place = 0;
        [NSAnimationContext beginGrouping];
        NSAnimationContext.currentContext.duration = 0.12;
        for (NSView *other in order) {
            if (other == self) continue;
            if (place == _destination) place++;
            [other.animator setFrameOrigin:NSMakePoint(place * step, NSMinY(other.frame))];
            place++;
        }
        [NSAnimationContext endGrouping];
    }
    sendLater(dragging ? @selector(moveTab:) : @selector(selectTab:), target, self);
}
- (NSDragOperation)draggingEntered:(id<NSDraggingInfo>)info {
    NSDragOperation kind = [(id<DropHost>)target dropKind:info into:folder];
    dropping = kind != NSDragOperationNone;
    self.needsDisplay = YES;
    // Resting on a background tab brings it forward, so the drop can aim at a folder inside.
    if (!self.active && fileURLs(info.draggingPasteboard).count)
        [self performSelector:@selector(spring) withObject:nil afterDelay:0.8
                      inModes:@[NSRunLoopCommonModes]];
    return kind;
}
- (NSDragOperation)draggingUpdated:(id<NSDraggingInfo>)info {
    return [(id<DropHost>)target dropKind:info into:folder];
}
- (void)spring { sendLater(@selector(selectTab:), target, self); }
- (void)settle {
    [NSObject cancelPreviousPerformRequestsWithTarget:self selector:@selector(spring) object:nil];
    dropping = NO;
    self.needsDisplay = YES;
}
- (void)draggingExited:(id<NSDraggingInfo>)info { [self settle]; }
- (void)draggingEnded:(id<NSDraggingInfo>)info { [self settle]; }
- (void)viewDidMoveToWindow { if (!self.window) [self settle]; }
- (BOOL)performDragOperation:(id<NSDraggingInfo>)info {
    [self settle];
    return [(id<DropHost>)target acceptDrop:info into:folder];
}
- (void)otherMouseDown:(NSEvent *)event {
    if (event.buttonNumber == 2) sendLater(@selector(closeTab:), target, self);
    else [super otherMouseDown:event];
}
- (void)mouseEntered:(NSEvent *)event { hover = YES; self.needsDisplay = YES; }
- (void)mouseExited:(NSEvent *)event { hover = NO; self.needsDisplay = YES; }
- (BOOL)accessibilityPerformPress {
    sendLater(@selector(selectTab:), target, self);
    return YES;
}
@end

// The list and the icon view forward Undo and Redo here while they have focus.
@protocol ChangeHistory
- (NSString *)changeTitle:(BOOL)redo; // Nil when there is nothing to undo or redo.
- (void)undoChange:(id)sender;
- (void)redoChange:(id)sender;
@end

// Keys the list and the icon view share. Returns NO for a key the view handles itself.
// `typed` is when the last letter of a typed name arrived.
static BOOL fileKey(NSEvent *event, NSView *view, id target, BOOL chosen, NSTimeInterval *typed) {
    NSEventModifierFlags held = event.modifierFlags & NSEventModifierFlagDeviceIndependentFlagsMask &
        (NSEventModifierFlagCommand | NSEventModifierFlagOption | NSEventModifierFlagControl);
    SEL action = NULL;
    if ((event.keyCode == 36 || event.keyCode == 76) && chosen) action = @selector(openSelection:);
    // Backspace alone goes back, as in a browser. With Command it is Move to Trash.
    else if (event.keyCode == 51 && !held) action = @selector(back:);
    // Space opens Quick Look, unless it is part of a name being typed.
    else if (event.keyCode == 49 && !held && event.timestamp - *typed > 1) action = @selector(quickLook:);
    // Escape leaves a search and clears the filter.
    else if (event.keyCode == 53 && !held) action = @selector(clearFilter:);
    if (action) return [NSApp sendAction:action to:target from:view];
    unichar key = event.characters.length ? [event.characters characterAtIndex:0] : 0;
    if (!held && key >= ' ' && key != 0x7f && (key < 0xF700 || key > 0xF8FF)) *typed = event.timestamp;
    return NO;
}
// Whether an Edit menu command is available: 1 or 0, or -1 for a command that is not Leaf's.
// Undo and Redo also take the name of the change as their title.
static int fileCommandState(id<NSValidatedUserInterfaceItem> item, id target, BOOL chosen) {
    SEL action = item.action;
    if (action == @selector(undo:) || action == @selector(redo:)) {
        BOOL redo = action == @selector(redo:);
        NSString *title = [(id<ChangeHistory>)target changeTitle:redo];
        if ([(id)item isKindOfClass:NSMenuItem.class]) [(NSMenuItem *)item setTitle:title ?: (redo ? @"Redo" : @"Undo")];
        return title != nil;
    }
    if (action == @selector(cut:) || action == @selector(copy:) || action == @selector(delete:)) return chosen;
    if (action == @selector(paste:)) return holdsFiles(clipboard());
    return -1;
}
// Edit menu commands reach the list or the icon view when it has focus. Text fields keep their own.
#define FILE_COMMANDS \
- (void)cut:(id)sender { [NSApp sendAction:@selector(cutItems:) to:self.target from:sender]; } \
- (void)copy:(id)sender { [NSApp sendAction:@selector(copyItems:) to:self.target from:sender]; } \
- (void)paste:(id)sender { [NSApp sendAction:@selector(pasteItems:) to:self.target from:sender]; } \
- (void)delete:(id)sender { [NSApp sendAction:@selector(trashItems:) to:self.target from:sender]; } \
- (void)undo:(id)sender { [(id<ChangeHistory>)self.target undoChange:sender]; } \
- (void)redo:(id)sender { [(id<ChangeHistory>)self.target redoChange:sender]; }

@interface FileTable : NSTableView
@property (copy) void (^middleClick)(NSInteger);
@end
@implementation FileTable {
    NSTimeInterval typed;
}
FILE_COMMANDS
- (void)otherMouseDown:(NSEvent *)event {
    NSInteger row = [self rowAtPoint:[self convertPoint:event.locationInWindow fromView:nil]];
    if (event.buttonNumber == 2 && row >= 0 && self.middleClick) self.middleClick(row);
    else [super otherMouseDown:event];
}
- (BOOL)validateUserInterfaceItem:(id<NSValidatedUserInterfaceItem>)item {
    int state = fileCommandState(item, self.target, self.selectedRow >= 0);
    return state < 0 ? [super validateUserInterfaceItem:item] : state;
}
- (void)keyDown:(NSEvent *)event {
    if (!fileKey(event, self, self.target, self.selectedRow >= 0, &typed)) [super keyDown:event];
}
@end

// One file in the icon view: a picture above a name of up to two lines.
@interface IconCell : NSView
@property (readonly) NSImageView *picture;
@property (readonly) NSTextField *label;
@property (nonatomic) CGFloat side;         // The edge of the picture.
@property (nonatomic) BOOL chosen, aimed;   // Selected. A drop is aimed at this folder.
- (void)restyle;
@end
@implementation IconCell {
    NSRect pill;  // The highlight behind the name.
    BOOL lively;  // The selection is drawn in full color.
}
- (instancetype)initWithFrame:(NSRect)frame {
    if (!(self = [super initWithFrame:frame])) return nil;
    _picture = [[NSImageView alloc] initWithFrame:NSZeroRect];
    _picture.imageScaling = NSImageScaleProportionallyUpOrDown;
    [_picture unregisterDraggedTypes]; // A drop on the picture belongs to the icon view.
    [self addSubview:_picture];
    _label = [NSTextField labelWithString:@""];
    _label.font = [NSFont systemFontOfSize:12];
    _label.alignment = NSTextAlignmentCenter;
    _label.lineBreakMode = NSLineBreakByWordWrapping;
    _label.maximumNumberOfLines = 2;
    _label.cell.truncatesLastVisibleLine = YES;
    [self addSubview:_label];
    return self;
}
- (BOOL)isFlipped { return YES; }
- (void)layout {
    [super layout];
    CGFloat width = NSWidth(self.bounds), room = width - 12;
    _picture.frame = NSMakeRect(round((width - _side) / 2), 6, _side, _side);
    NSSize need = [_label.cell cellSizeForBounds:NSMakeRect(0, 0, room, 32)];
    CGFloat wide = MIN(ceil(need.width), room), tall = MIN(ceil(need.height), 32);
    _label.frame = NSMakeRect(round((width - wide) / 2), _side + 14, wide, tall);
    pill = NSInsetRect(_label.frame, -4, -1);
    self.needsDisplay = YES;
}
// A selection is drawn in full color only while the icon view has the keyboard.
- (void)restyle {
    NSView *grid = self.superview;
    while (grid && ![grid isKindOfClass:NSCollectionView.class]) grid = grid.superview;
    lively = _chosen && self.window.isKeyWindow && self.window.firstResponder == grid;
    _label.textColor = lively ? NSColor.alternateSelectedControlTextColor : NSColor.labelColor;
    self.needsDisplay = YES;
}
- (void)drawRect:(NSRect)dirty {
    if (_aimed) {
        NSBezierPath *ring = [NSBezierPath bezierPathWithRoundedRect:NSInsetRect(self.bounds, 1.5, 1.5) xRadius:7 yRadius:7];
        ring.lineWidth = 2;
        [accentColor() setStroke];
        [ring stroke];
    }
    if (!_chosen) return;
    [[NSColor.labelColor colorWithAlphaComponent:0.10] setFill];
    [[NSBezierPath bezierPathWithRoundedRect:NSInsetRect(_picture.frame, -4, -4) xRadius:7 yRadius:7] fill];
    [(lively ? accentColor() : NSColor.unemphasizedSelectedContentBackgroundColor) setFill];
    [[NSBezierPath bezierPathWithRoundedRect:pill xRadius:4 yRadius:4] fill];
}
- (void)setChosen:(BOOL)chosen {
    _chosen = chosen;
    [self restyle];
}
- (void)setAimed:(BOOL)aimed {
    _aimed = aimed;
    self.needsDisplay = YES;
}
@end

@interface IconItem : NSCollectionViewItem
@property QLThumbnailGenerationRequest *asking; // A picture that is still on its way.
- (void)stopAsking;
@end
@implementation IconItem
- (void)loadView { self.view = [[IconCell alloc] initWithFrame:NSMakeRect(0, 0, 104, 118)]; }
- (void)setSelected:(BOOL)selected {
    [super setSelected:selected];
    [(IconCell *)self.view setChosen:selected];
}
- (void)stopAsking {
    if (self.asking) [QLThumbnailGenerator.sharedGenerator cancelRequest:self.asking];
    self.asking = nil;
}
- (void)prepareForReuse {
    [super prepareForReuse];
    [self stopAsking];
    [(IconCell *)self.view setAimed:NO];
}
@end

// The icon view. It shares the list's keys, Edit commands, right-click menu and drops.
@interface FileGrid : NSCollectionView
@property (weak) id target;                                 // The controller, as for the list.
@property (copy) void (^middleClick)(NSInteger);
@property (copy) void (^doubleClick)(NSInteger, NSEvent *); // The item, or -1 on empty space.
@property (copy) NSString *(^folderAt)(NSInteger);          // The folder an item stands for, or nil.
@property (copy) void (^typeSelect)(NSString *);            // The letters of a name being typed.
@property (readonly) NSInteger clickedIndex;                // The item under the last right-click, or -1.
- (void)restyle;
@end
@implementation FileGrid {
    NSTimeInterval typed;
    NSMutableString *letters;
    NSInteger aim; // The folder item a drop is aimed at, or -1.
}
FILE_COMMANDS
- (instancetype)initWithFrame:(NSRect)frame {
    if ((self = [super initWithFrame:frame])) aim = _clickedIndex = -1;
    return self;
}
- (NSInteger)indexAt:(NSPoint)inWindow {
    NSIndexPath *path = [self indexPathForItemAtPoint:[self convertPoint:inWindow fromView:nil]];
    return path ? path.item : -1;
}
- (void)mouseDown:(NSEvent *)event {
    NSInteger index = [self indexAt:event.locationInWindow];
    [super mouseDown:event];
    if (event.clickCount == 2 && self.doubleClick) self.doubleClick(index, event);
}
- (void)otherMouseDown:(NSEvent *)event {
    NSInteger index = [self indexAt:event.locationInWindow];
    if (event.buttonNumber == 2 && index >= 0 && self.middleClick) self.middleClick(index);
    else [super otherMouseDown:event];
}
// A right-click on an item outside the selection selects it, as a click would.
- (NSMenu *)menuForEvent:(NSEvent *)event {
    _clickedIndex = [self indexAt:event.locationInWindow];
    NSIndexPath *path = _clickedIndex < 0 ? nil : [NSIndexPath indexPathForItem:_clickedIndex inSection:0];
    if (path && ![self.selectionIndexPaths containsObject:path]) {
        NSSet<NSIndexPath *> *one = [NSSet setWithObject:path];
        self.selectionIndexPaths = one;
        [self.delegate collectionView:self didSelectItemsAtIndexPaths:one];
    }
    return self.menu;
}
- (BOOL)validateUserInterfaceItem:(id<NSValidatedUserInterfaceItem>)item {
    int state = fileCommandState(item, self.target, self.selectionIndexPaths.count > 0);
    return state < 0 ? YES : state;
}
- (void)keyDown:(NSEvent *)event {
    NSTimeInterval before = typed;
    if (fileKey(event, self, self.target, self.selectionIndexPaths.count > 0, &typed)) return;
    // Left and Right step through the items in order and carry on into the next row.
    NSEventModifierFlags held = event.modifierFlags & NSEventModifierFlagDeviceIndependentFlagsMask &
        (NSEventModifierFlagShift | NSEventModifierFlagCommand | NSEventModifierFlagOption | NSEventModifierFlagControl);
    if ((event.keyCode == 123 || event.keyCode == 124) && !held && self.selectionIndexPaths.count == 1) {
        NSInteger next = self.selectionIndexPaths.anyObject.item + (event.keyCode == 124 ? 1 : -1);
        if (next < 0 || next >= [self numberOfItemsInSection:0]) return;
        NSSet<NSIndexPath *> *one = [NSSet setWithObject:[NSIndexPath indexPathForItem:next inSection:0]];
        self.selectionIndexPaths = one;
        [self scrollToItemsAtIndexPaths:one scrollPosition:NSCollectionViewScrollPositionNearestHorizontalEdge];
        [self.delegate collectionView:self didSelectItemsAtIndexPaths:one];
        return;
    }
    if (typed != event.timestamp || !self.typeSelect) {
        [super keyDown:event];
        return;
    }
    // Typing selects the first item whose name starts with the typed letters.
    if (!letters || event.timestamp - before > 1) letters = [NSMutableString string];
    [letters appendString:event.characters];
    self.typeSelect(letters);
}
- (void)restyle {
    for (NSCollectionViewItem *item in self.visibleItems) [(IconCell *)item.view restyle];
}
// The window names its first responder only after these return.
- (BOOL)becomeFirstResponder {
    dispatch_async(dispatch_get_main_queue(), ^{ [self restyle]; });
    return [super becomeFirstResponder];
}
- (BOOL)resignFirstResponder {
    dispatch_async(dispatch_get_main_queue(), ^{ [self restyle]; });
    return [super resignFirstResponder];
}
// Drops go to the folder item under the pointer, or else to the folder on screen.
- (void)aimAt:(NSInteger)index {
    if (index == aim) return;
    for (NSInteger each : {aim, index})
        if (each >= 0)
            [(IconCell *)[self itemAtIndexPath:[NSIndexPath indexPathForItem:each inSection:0]].view setAimed:each == index];
    aim = index;
}
- (NSString *)folderUnder:(id<NSDraggingInfo>)info aim:(BOOL)show {
    NSInteger index = [self indexAt:info.draggingLocation];
    NSString *folder = index >= 0 && self.folderAt ? self.folderAt(index) : nil;
    [self aimAt:show && folder ? index : -1];
    return folder;
}
- (NSDragOperation)draggingEntered:(id<NSDraggingInfo>)info {
    return [(id<DropHost>)self.target dropKind:info into:[self folderUnder:info aim:YES]];
}
- (NSDragOperation)draggingUpdated:(id<NSDraggingInfo>)info { return [self draggingEntered:info]; }
- (void)draggingExited:(id<NSDraggingInfo>)info { [self aimAt:-1]; }
- (void)draggingEnded:(id<NSDraggingInfo>)info { [self aimAt:-1]; }
- (BOOL)prepareForDragOperation:(id<NSDraggingInfo>)info { return YES; }
- (BOOL)performDragOperation:(id<NSDraggingInfo>)info {
    return [(id<DropHost>)self.target acceptDrop:info into:[self folderUnder:info aim:NO]];
}
- (void)concludeDragOperation:(id<NSDraggingInfo>)info {}
@end

// The preview pane: a large picture of the selection, its name and what is known about it.
@interface PaneView : NSView
@property (readonly) NSImageView *picture;
@property (readonly) CGFloat side; // The edge of the picture, for the size the pane is now.
- (void)show:(NSString *)name facts:(NSArray<NSArray<NSString *> *> *)facts;
@end
@implementation PaneView {
    NSTextField *name, *facts;
}
- (instancetype)initWithFrame:(NSRect)frame {
    if (!(self = [super initWithFrame:frame])) return nil;
    _picture = [[NSImageView alloc] initWithFrame:NSZeroRect];
    _picture.imageScaling = NSImageScaleProportionallyUpOrDown;
    [_picture unregisterDraggedTypes];
    [self addSubview:_picture];
    name = [NSTextField wrappingLabelWithString:@""];
    name.font = [NSFont systemFontOfSize:14 weight:NSFontWeightSemibold];
    name.alignment = NSTextAlignmentCenter;
    name.maximumNumberOfLines = 3;
    name.cell.truncatesLastVisibleLine = YES;
    [self addSubview:name];
    facts = [NSTextField wrappingLabelWithString:@""];
    [self addSubview:facts];
    return self;
}
- (BOOL)isFlipped { return YES; }
- (void)drawRect:(NSRect)dirty {
    [headerColor() setFill];
    NSRectFill(self.bounds);
}
- (void)resizeSubviewsWithOldSize:(NSSize)old { [self arrange]; }
- (CGFloat)side {
    [self arrange];
    return NSWidth(_picture.frame);
}
- (void)arrange {
    CGFloat width = NSWidth(self.bounds), room = width - 32, height = NSHeight(self.bounds);
    CGFloat side = MAX(48, MIN(room, height - 200));
    _picture.frame = NSMakeRect(round((width - side) / 2), 16, side, side);
    CGFloat y = 16 + side + 12;
    CGFloat tall = MIN(ceil([name.cell cellSizeForBounds:NSMakeRect(0, 0, room, 60)].height), 60);
    name.frame = NSMakeRect(16, y, room, tall);
    y += tall + 12;
    tall = ceil([facts.cell cellSizeForBounds:NSMakeRect(0, 0, room, 600)].height);
    facts.frame = NSMakeRect(16, y, room, MAX(0, MIN(tall, height - y - 8)));
}
// Each fact is a label and a value. Values line up in a second column and wrap inside it.
- (void)show:(NSString *)title facts:(NSArray<NSArray<NSString *> *> *)rows {
    name.stringValue = title;
    name.toolTip = title;
    NSMutableParagraphStyle *shape = [NSMutableParagraphStyle new];
    shape.tabStops = @[[[NSTextTab alloc] initWithTextAlignment:NSTextAlignmentLeft location:76 options:@{}]];
    shape.headIndent = 76;
    shape.paragraphSpacing = 5;
    NSDictionary *plain = @{NSFontAttributeName:[NSFont systemFontOfSize:12], NSParagraphStyleAttributeName:shape,
                            NSForegroundColorAttributeName:NSColor.labelColor};
    NSMutableDictionary *quiet = [plain mutableCopy];
    quiet[NSForegroundColorAttributeName] = NSColor.secondaryLabelColor;
    NSMutableAttributedString *all = [NSMutableAttributedString new];
    for (NSArray<NSString *> *row in rows) {
        if (all.length) [all appendAttributedString:[[NSAttributedString alloc] initWithString:@"\n" attributes:plain]];
        [all appendAttributedString:[[NSAttributedString alloc] initWithString:[row[0] stringByAppendingString:@"\t"] attributes:quiet]];
        [all appendAttributedString:[[NSAttributedString alloc] initWithString:row[1] attributes:plain]];
    }
    facts.attributedStringValue = all;
    [self arrange];
}
@end

// The edge between the listing and the preview pane. Dragging it gives the pane another width
// and a double-click returns the usual one. It draws the dividing line and is wider than that
// line, so it is easy to catch.
@interface PaneEdge : NSView
@property (copy) CGFloat (^width)(void);                // The pane's width now.
@property (copy) void (^drag)(CGFloat width, BOOL done);
@end
@implementation PaneEdge {
    CGFloat from, began;
    BOOL held, moved;
}
- (void)drawRect:(NSRect)dirty {
    [lineColor() setFill];
    NSRectFill(NSMakeRect(2, 0, 1, NSHeight(self.bounds)));
}
- (void)resetCursorRects { [self addCursorRect:self.bounds cursor:NSCursor.resizeLeftRightCursor]; }
- (BOOL)acceptsFirstMouse:(NSEvent *)event { return YES; }
- (BOOL)mouseDownCanMoveWindow { return NO; }
- (void)mouseDown:(NSEvent *)event {
    held = event.clickCount == 1;
    moved = NO;
    if (event.clickCount == 2) { self.drag(kPaneWidth, YES); return; }
    from = event.locationInWindow.x;
    began = self.width();
}
- (void)mouseDragged:(NSEvent *)event {
    if (!held) return;
    moved = YES;
    self.drag(began + from - event.locationInWindow.x, NO);
}
- (void)mouseUp:(NSEvent *)event {
    // A click that did not travel leaves the width alone.
    if (held && moved) self.drag(began + from - event.locationInWindow.x, YES);
    held = NO;
}
@end

@interface Leaf : NSObject <NSApplicationDelegate, NSTableViewDataSource, NSTableViewDelegate,
                              NSCollectionViewDataSource, NSCollectionViewDelegate,
                              NSTextFieldDelegate, NSMenuDelegate, DropHost, ChangeHistory,
                              QLPreviewPanelDataSource, QLPreviewPanelDelegate> {
    leaf::Session session;
    NSWindow *window;
    StripView *tabs, *favorites;
    NSButton *backButton, *forwardButton, *starButton;
    NSTextField *heading, *location, *filter, *status;
    FileTable *table;
    NSArray<NSDictionary *> *all, *visible;
    NSUInteger generation;
    BOOL showHidden;
    NSString *sortKey;              // Name, Modified or Size.
    BOOL sortUp;
    NSButton *plusButton;
    NSBox *listRule;
    NSScrollView *list;
    CGFloat topInset;
    NSWindow *settings;
    NSArray<NSString *> *cutPaths;  // Items waiting to move. Valid while the clipboard is unchanged.
    NSInteger cutChange;
    NSSet<NSString *> *pending;     // Names to select once the next listing arrives.
    FSEventStreamRef watch;         // Reports changes to the folder on screen.
    NSString *watched;
    NSUInteger watchDepth;          // Path components of the watched folder, symlinks resolved.
    BOOL loaded;                    // The folder on screen has a listing.
    BOOL checking, stale;           // A recheck is running. Another change arrived meanwhile.
    NSMutableArray<NSArray<NSURL *> *> *waiting; // Items handed over before the window existed.
    dispatch_queue_t worker;        // File jobs run here one at a time.
    NSMutableArray<Job *> *jobs;    // The running job first, then the ones waiting.
    NSTimer *jobTimer;
    NSView *jobBox;                 // Progress in the status bar: text, bar and Stop.
    NSTextField *jobText;
    NSProgressIndicator *jobBar;
    NSMutableArray<Change *> *past, *future; // Changes that can be undone and redone.
    BOOL quitting;                  // Quit once the running jobs have stopped.
    BOOL icons;                     // The icon view is showing instead of the list.
    NSScrollView *gridBox;
    FileGrid *grid;
    CGFloat iconSide;               // The edge of a picture in the icon view.
    PaneView *pane;                 // The preview pane on the right.
    PaneEdge *paneEdge;
    CGFloat paneWide;               // The width the pane was given. A narrow window shows less.
    NSUInteger paneRun;             // Counts what the pane shows, so late answers are dropped.
    QLThumbnailGenerationRequest *paneAsking;
    NSMutableArray<NSArray<NSString *> *> *paneFacts;
    BOOL searching, seeking;        // Search results are on screen. The walk is still going.
    BOOL searchCapped;
    NSString *searchText;
    NSMutableArray<NSDictionary *> *found;
    NSSet<NSString *> *searchPick;  // Names to select once a repeated search is done.
    StopFlag searchStop;
    NSUInteger searchRun;
    BOOL folderSizes;               // The Size column also shows what folders hold.
    NSMutableDictionary<NSString *, NSNumber *> *sizes;   // Bytes by folder path. Kept between visits.
    NSMutableDictionary<NSString *, NSNumber *> *sizeDue; // When a folder may be added up again.
    NSMutableSet<NSString *> *sizing;                     // Folders being added up now.
    NSMutableSet<NSString *> *touched;                    // Child folders whose contents changed.
    BOOL remeasuring;               // A pass over the touched folders is scheduled.
    StopFlag sizeStop;
    dispatch_queue_t sizer;         // Folders are added up here one at a time.
}
- (void)refresh;
- (void)openRow:(NSInteger)row inTab:(BOOL)newTab;
- (void)openItem:(NSDictionary *)item inTab:(BOOL)newTab;
- (void)askRename:(NSURL *)url folder:(BOOL)isFolder;
- (void)transfer:(NSArray<NSURL *> *)sources to:(NSString *)here moving:(BOOL)moving;
- (void)showCount;
- (void)applySettings;
- (void)showSort;
- (void)trash:(NSArray<NSDictionary *> *)items;
- (void)rename:(NSURL *)url to:(NSString *)entry;
- (BOOL)cutPending;
- (void)redrawRows;
- (void)selectionChanged;
- (void)endSearch;
- (void)search:(NSString *)wanted;
- (void)stopMeasuring;
- (void)measure:(NSArray<NSDictionary *> *)rows onlyNew:(BOOL)onlyNew;
- (NSString *)sizeText:(NSDictionary *)item;
- (NSArray<NSDictionary *> *)targets:(id)sender;
- (void)warn:(NSString *)title details:(NSArray<NSString *> *)details;
- (void)changed:(NSString *)folder select:(NSArray<NSString *> *)names
          title:(NSString *)title problems:(NSArray<NSString *> *)problems;
- (void)folderEvents:(NSArray<NSString *> *)paths flags:(const FSEventStreamEventFlags *)flags count:(size_t)count;
@end

static void folderChanged(ConstFSEventStreamRef, void *info, size_t count, void *paths,
                          const FSEventStreamEventFlags flags[], const FSEventStreamEventId[]) {
    [(__bridge Leaf *)info folderEvents:(__bridge NSArray *)paths flags:flags count:count];
}

@implementation Leaf
- (NSMenu *)menu:(NSString *)title {
    NSMenuItem *item = [NSApp.mainMenu addItemWithTitle:title action:NULL keyEquivalent:@""];
    item.submenu = [[NSMenu alloc] initWithTitle:title];
    return item.submenu;
}
// The standard About panel shows the icon, name, version and copyright from the bundle. This
// adds what Leaf is, what it promises, and where its source and license are.
- (void)showAbout:(id)sender {
    NSMutableParagraphStyle *middle = [NSMutableParagraphStyle new];
    middle.alignment = NSTextAlignmentCenter;
    middle.paragraphSpacing = 7;
    NSDictionary *plain = @{NSFontAttributeName:[NSFont systemFontOfSize:11], NSParagraphStyleAttributeName:middle,
                            NSForegroundColorAttributeName:NSColor.labelColor};
    NSMutableDictionary *quiet = [plain mutableCopy];
    quiet[NSForegroundColorAttributeName] = NSColor.secondaryLabelColor;
    NSString *site = @"https://github.com/KillerTonix/leaf-explorer";
    NSMutableDictionary *link = [plain mutableCopy];
    link[NSLinkAttributeName] = [NSURL URLWithString:site];
    NSMutableAttributedString *credits = [NSMutableAttributedString new];
    auto add = [credits](NSString *words, NSDictionary *look) {
        [credits appendAttributedString:[[NSAttributedString alloc] initWithString:words attributes:look]];
    };
    // The panel gives this text a fixed height and scrolls the rest, so it is kept to seven lines.
    add(@"A tabbed folder browser for macOS with bookmarks, previews, search and archives.\n", plain);
    add(@"Leaf never overwrites a file. Removed items go to the Trash, and changes can be undone.\n", plain);
    add(@"Source and new versions:\u2028", quiet);
    add([site substringFromIndex:8], link);
    add(@"\nMIT License. Comes without warranty.", quiet);
    [NSApp orderFrontStandardAboutPanelWithOptions:@{NSAboutPanelOptionCredits:credits}];
}
- (void)makeMenus {
    NSEventModifierFlags shifted = NSEventModifierFlagCommand | NSEventModifierFlagShift;
    NSApp.mainMenu = [NSMenu new];
    NSMenu *app = [self menu:@"Leaf"];
    command(app, @"About Leaf", self, @selector(showAbout:), @"");
    command(app, @"Settings…", self, @selector(showSettings:), @",");
    command(app, @"Hide Leaf", NSApp, @selector(hide:), @"h");
    command(app, @"Quit Leaf", NSApp, @selector(terminate:), @"q");
    NSMenu *file = [self menu:@"File"];
    command(file, @"New Tab", self, @selector(newTab:), @"t");
    command(file, @"Duplicate Tab", self, @selector(duplicate:), @"k");
    command(file, @"Open Folder…", self, @selector(choose:), @"o");
    command(file, @"Open Selected Item", self, @selector(openSelection:), @"\uF701");
    command(file, @"Quick Look", self, @selector(quickLook:), @"y");
    command(file, @"Close Tab", self, @selector(closeCurrent:), @"w");
    command(file, @"Reopen Closed Tab", self, @selector(reopen:), @"t").keyEquivalentModifierMask = shifted;
    [file addItem:NSMenuItem.separatorItem];
    command(file, @"New Folder", self, @selector(newFolder:), @"n").keyEquivalentModifierMask = shifted;
    command(file, @"Rename…", self, @selector(renameItem:), @"\uF705").keyEquivalentModifierMask = 0;
    command(file, @"Compress to ZIP", self, @selector(compressZip:), @"");
    command(file, @"Compress to 7z", self, @selector(compress7z:), @"");
    command(file, @"Extract", self, @selector(extractItems:), @"");
    [file addItem:NSMenuItem.separatorItem];
    command(file, @"Properties", self, @selector(properties:), @"i");
    command(file, @"Show in Finder", self, @selector(reveal:), @"r").keyEquivalentModifierMask = shifted;
    command(file, @"Toggle Bookmark", self, @selector(bookmark:), @"d");
    NSMenu *edit = [self menu:@"Edit"];
    command(edit, @"Undo", nil, @selector(undo:), @"z");
    command(edit, @"Redo", nil, @selector(redo:), @"z").keyEquivalentModifierMask = shifted;
    command(edit, @"Cut", nil, @selector(cut:), @"x");
    command(edit, @"Copy", nil, @selector(copy:), @"c");
    command(edit, @"Paste", nil, @selector(paste:), @"v");
    command(edit, @"Move to Trash", nil, @selector(delete:), @"\x08");
    command(edit, @"Select All", nil, @selector(selectAll:), @"a");
    NSMenu *view = [self menu:@"View"];
    command(view, @"as List", self, @selector(showAs:), @"1").tag = 0;
    command(view, @"as Icons", self, @selector(showAs:), @"2").tag = 1;
    command(view, @"Larger Icons", self, @selector(resizeIcons:), @"+").tag = 1;
    // On most keyboards + needs Shift. The same key without it does the same.
    NSMenuItem *plain = command(view, @"Larger Icons", self, @selector(resizeIcons:), @"=");
    plain.tag = 1;
    plain.hidden = plain.allowsKeyEquivalentWhenHidden = YES;
    command(view, @"Smaller Icons", self, @selector(resizeIcons:), @"-").tag = -1;
    [view addItem:NSMenuItem.separatorItem];
    NSMenu *order = [[NSMenu alloc] initWithTitle:@"Sort By"];
    [view addItemWithTitle:@"Sort By" action:NULL keyEquivalent:@""].submenu = order;
    for (NSArray<NSString *> *each in @[@[@"Name", @"Name"], @[@"Date Modified", @"Modified"], @[@"Size", @"Size"]])
        command(order, each[0], self, @selector(sortFromMenu:), @"").representedObject = each[1];
    [view addItem:NSMenuItem.separatorItem];
    command(view, @"Show Preview Pane", self, @selector(previewPane:), @"p").keyEquivalentModifierMask = shifted;
    command(view, @"Show Folder Sizes", self, @selector(folderSizes:), @"");
    command(view, @"Show Bookmarks Bar", self, @selector(bookmarksBar:), @"b").keyEquivalentModifierMask = shifted;
    command(view, @"Show Hidden Files", self, @selector(hidden:), @".").keyEquivalentModifierMask = shifted;
    NSMenu *go = [self menu:@"Go"];
    command(go, @"Back", self, @selector(back:), @"[");
    command(go, @"Forward", self, @selector(forward:), @"]");
    command(go, @"Enclosing Folder", self, @selector(up:), @"\uF700");
    command(go, @"Edit Location", self, @selector(editPath:), @"l");
    command(go, @"Filter Folder", self, @selector(find:), @"f");
    command(go, @"Search Subfolders", self, @selector(searchBelow:), @"f").keyEquivalentModifierMask = shifted;
    command(go, @"Reload", self, @selector(reload:), @"r");
    NSEventModifierFlags reverse = NSEventModifierFlagControl | NSEventModifierFlagShift;
    command(go, @"Next Tab", self, @selector(next:), @"\t").keyEquivalentModifierMask = NSEventModifierFlagControl;
    // Shift-Tab arrives as the back-tab character. A tab key equivalent ignores Shift and would
    // be claimed by Next Tab.
    command(go, @"Previous Tab", self, @selector(previous:), @"\x19").keyEquivalentModifierMask = reverse;
}

- (LeafButton *)button:(NSView *)parent frame:(NSRect)frame image:(NSString *)icon
                  hint:(NSString *)hint action:(SEL)action {
    LeafButton *b = [[LeafButton alloc] initWithFrame:frame];
    b.title = @"";
    b.bordered = NO;
    b.image = symbol(icon, hint, 15);
    b.contentTintColor = glyphColor();
    [b setAccessibilityLabel:hint];
    b.imagePosition = NSImageOnly;
    b.toolTip = hint;
    b.target = self;
    b.action = action;
    b.autoresizingMask = NSViewMinYMargin;
    [parent addSubview:b];
    return b;
}
- (StripView *)strip:(NSRect)frame {
    StripView *s = [[StripView alloc] initWithFrame:frame];
    [s registerForDraggedTypes:@[NSPasteboardTypeFileURL]];
    s.drawsBackground = NO;
    // No scroll bar. One that is set to always show would take the strip's height. A swipe or
    // Shift with the wheel still scrolls, and the selected tab is kept in view.
    s.hasHorizontalScroller = NO;
    s.verticalScrollElasticity = NSScrollElasticityNone;
    s.autoresizingMask = NSViewWidthSizable | NSViewMinYMargin;
    s.documentView = [[NSView alloc] initWithFrame:NSMakeRect(0,0,1,frame.size.height)];
    [window.contentView addSubview:s];
    return s;
}
- (NSBox *)line:(NSRect)frame mask:(NSAutoresizingMaskOptions)mask {
    NSBox *rule = [[NSBox alloc] initWithFrame:frame];
    rule.boxType = NSBoxCustom;
    rule.borderWidth = 0;
    rule.fillColor = lineColor();
    rule.autoresizingMask = NSViewWidthSizable | mask;
    [window.contentView addSubview:rule];
    return rule;
}
// A text field in a rounded box, with an optional leading symbol.
- (NSTextField *)field:(NSRect)frame mask:(NSAutoresizingMaskOptions)mask icon:(NSString *)icon
                 label:(NSString *)label {
    NSBox *box = [[NSBox alloc] initWithFrame:frame];
    box.boxType = NSBoxCustom;
    box.cornerRadius = 6;
    box.borderWidth = 1;
    box.borderColor = shade(0.78, 0.36);
    box.fillColor = NSColor.textBackgroundColor;
    box.contentViewMargins = NSZeroSize;
    box.autoresizingMask = mask;
    CGFloat left = icon ? 28 : 8;
    if (icon) {
        NSImageView *glyph = [[NSImageView alloc] initWithFrame:NSMakeRect(7, 3, 18, 18)];
        glyph.image = symbol(icon, nil, 13);
        glyph.contentTintColor = NSColor.secondaryLabelColor;
        [box.contentView addSubview:glyph];
    }
    NSTextField *f = [[NSTextField alloc] initWithFrame:NSMakeRect(left, 4, frame.size.width - left - 10, 17)];
    f.bezeled = NO;
    f.drawsBackground = NO;
    f.focusRingType = NSFocusRingTypeNone;
    f.font = [NSFont systemFontOfSize:13];
    f.usesSingleLineMode = YES;
    f.lineBreakMode = NSLineBreakByClipping;
    [(NSTextFieldCell *)f.cell setScrollable:YES];
    [f setAccessibilityLabel:label];
    f.delegate = self;
    f.autoresizingMask = NSViewWidthSizable;
    [box.contentView addSubview:f];
    [window.contentView addSubview:box];
    return f;
}
- (void)makeWindow {
    [NSWindow setAllowsAutomaticWindowTabbing:NO];
    window = [[NSWindow alloc] initWithContentRect:NSMakeRect(0,0,994,648)
            styleMask:NSWindowStyleMaskTitled | NSWindowStyleMaskResizable |
                      NSWindowStyleMaskClosable | NSWindowStyleMaskMiniaturizable |
                      NSWindowStyleMaskFullSizeContentView
            backing:NSBackingStoreBuffered defer:NO];
    [window setReleasedWhenClosed:NO];
    window.titlebarAppearsTransparent = YES;
    window.titleVisibility = NSWindowTitleHidden;
    window.contentView = [[Backdrop alloc] initWithFrame:NSMakeRect(0,0,994,648)];
    window.contentMinSize = NSMakeSize(680,420);
    [window center];
    NSView *root = window.contentView;
    // The content view runs under the title bar. Rows are placed by their distance from its top.
    CGFloat W = NSWidth(root.bounds), H = NSHeight(root.bounds);
    CGFloat top = H - NSHeight(window.contentLayoutRect);
    auto at = [H](CGFloat x, CGFloat y, CGFloat w, CGFloat h) { return NSMakeRect(x, H - y - h, w, h); };
    NSAutoresizingMaskOptions right = NSViewMinXMargin | NSViewMinYMargin;

    // Leaf draws its own centered title. The window keeps the same title for the system.
    heading = [NSTextField labelWithString:@""];
    heading.frame = at(90, (top - 18) / 2, W - 180, 18);
    heading.alignment = NSTextAlignmentCenter;
    heading.font = [NSFont systemFontOfSize:13 weight:NSFontWeightSemibold];
    heading.lineBreakMode = NSLineBreakByTruncatingMiddle;
    heading.autoresizingMask = NSViewWidthSizable | NSViewMinYMargin;
    [root addSubview:heading];
    for (NSNotificationName name in @[NSWindowDidBecomeMainNotification, NSWindowDidResignMainNotification])
        [NSNotificationCenter.defaultCenter addObserver:self selector:@selector(dimTitle)
                                                   name:name object:window];
    [self line:at(0, top, W, 1) mask:NSViewMinYMargin];
    tabs = [self strip:at(6, top + 1, W - 50, 40)];
    tabs.postsFrameChangedNotifications = YES;
    [NSNotificationCenter.defaultCenter addObserver:self selector:@selector(layoutTabs)
                                               name:NSViewFrameDidChangeNotification object:tabs];
    topInset = top;
    // The new tab button follows the last tab. layoutTabs places it.
    plusButton = [self button:root frame:at(W - 38, top + 7, 28, 28) image:@"plus" hint:@"New tab (⌘T)"
                       action:@selector(newTab:)];
    [self line:at(0, top + 41, W, 1) mask:NSViewMinYMargin];

    backButton = [self button:root frame:at(9, top + 50, 30, 28) image:@"chevron.left"
                         hint:@"Back (⌘[)" action:@selector(back:)];
    forwardButton = [self button:root frame:at(42, top + 50, 30, 28) image:@"chevron.right"
                            hint:@"Forward (⌘])" action:@selector(forward:)];
    [self button:root frame:at(75, top + 50, 30, 28) image:@"arrow.up" hint:@"Up (⌘↑)" action:@selector(up:)];
    [self button:root frame:at(110, top + 50, 30, 28) image:@"arrow.clockwise" hint:@"Reload (⌘R)"
          action:@selector(reload:)];
    location = [self field:at(155, top + 51, W - 450, 26) mask:NSViewWidthSizable | NSViewMinYMargin
                      icon:nil label:@"Folder location"];
    location.target = self;
    location.action = @selector(submit:);
    starButton = [self button:root frame:at(W - 287, top + 50, 30, 28) image:@"star"
                         hint:@"Toggle bookmark (⌘D)" action:@selector(bookmark:)];
    starButton.autoresizingMask = right;
    filter = [self field:at(W - 240, top + 51, 229, 26) mask:right icon:@"magnifyingglass"
                   label:@"Filter this folder"];
    filter.placeholderString = @"Filter this folder";
    filter.superview.superview.toolTip = @"Type to filter this folder. Press Return to search its subfolders too.";
    favorites = [self strip:at(10, top + 90, W - 20, 30)];
    listRule = [self line:at(0, top + 124, W, 1) mask:NSViewMinYMargin];

    list = [[NSScrollView alloc] initWithFrame:NSMakeRect(0, 31, W, H - top - 125 - 31)];
    list.hasVerticalScroller = YES;
    list.autohidesScrollers = YES; // No empty gutter when scroll bars are set to always show.
    list.borderType = NSNoBorder;
    list.autoresizingMask = NSViewWidthSizable | NSViewHeightSizable;
    table = [[FileTable alloc] initWithFrame:list.bounds];
    table.style = NSTableViewStylePlain;
    table.rowHeight = 27;
    table.intercellSpacing = NSZeroSize;
    table.usesAlternatingRowBackgroundColors = YES;
    table.allowsColumnReordering = NO;
    table.columnAutoresizingStyle = NSTableViewFirstColumnOnlyAutoresizingStyle;
    // Where says which subfolder a search result lies in. It shows only with search results.
    for (NSString *key in @[@"Name", @"Where", @"Modified", @"Size"]) {
        NSTableColumn *column = [[NSTableColumn alloc] initWithIdentifier:key];
        column.headerCell = [[HeaderCell alloc] initTextCell:key];
        column.minWidth = 90;
        column.width = [key isEqual:@"Name"] ? W - 379 : ([key isEqual:@"Size"] ? 133 : 246);
        column.hidden = [key isEqual:@"Where"];
        [table addTableColumn:column];
    }
    table.headerView.frame = NSMakeRect(0, 0, W, 30);
    table.dataSource = self;
    table.delegate = self;
    table.target = self;
    table.doubleAction = @selector(doubleClick:);
    __weak Leaf *weakSelf = self;
    table.middleClick = ^(NSInteger row) { [weakSelf openRow:row inTab:YES]; };
    table.allowsMultipleSelection = YES;
    // Rows drag out as files. Files dropped here go into a folder row or the current folder.
    NSDragOperation offered = NSDragOperationCopy | NSDragOperationMove | NSDragOperationLink |
                              NSDragOperationGeneric;
    [table setDraggingSourceOperationMask:offered forLocal:YES];
    [table setDraggingSourceOperationMask:offered forLocal:NO];
    [table registerForDraggedTypes:@[NSPasteboardTypeFileURL]];
    tabs.dropFolders = ^(NSArray<NSURL *> *folders) {
        Leaf *me = weakSelf;
        if (!me) return;
        for (NSURL *url in folders) me->session.open(pathOf(url.path));
        [me refresh];
    };
    favorites.dropFolders = ^(NSArray<NSURL *> *folders) {
        Leaf *me = weakSelf;
        if (!me) return;
        for (NSURL *url in folders)
            if (!me->session.marked(pathOf(url.path))) me->session.toggle(pathOf(url.path));
        [me drawStrips];
        [me save];
    };
    table.menu = [NSMenu new];
    table.menu.autoenablesItems = NO;
    table.menu.delegate = self;
    list.documentView = table;
    [root addSubview:list];
    [table sizeToFit]; // Columns fill the list exactly, so the Name column follows window resizes.

    // The icon view takes the place of the list. applySettings shows one of the two.
    gridBox = [[NSScrollView alloc] initWithFrame:list.frame];
    gridBox.hasVerticalScroller = YES;
    gridBox.autohidesScrollers = YES;
    gridBox.borderType = NSNoBorder;
    gridBox.autoresizingMask = list.autoresizingMask;
    gridBox.hidden = YES;
    grid = [[FileGrid alloc] initWithFrame:gridBox.bounds];
    NSCollectionViewFlowLayout *flow = [NSCollectionViewFlowLayout new];
    flow.sectionInset = NSEdgeInsetsMake(10, 12, 10, 12);
    flow.minimumInteritemSpacing = 4;
    flow.minimumLineSpacing = 6;
    grid.collectionViewLayout = flow;
    [grid registerClass:IconItem.class forItemWithIdentifier:@"icon"];
    grid.selectable = grid.allowsMultipleSelection = grid.allowsEmptySelection = YES;
    grid.backgroundColors = @[NSColor.textBackgroundColor];
    grid.dataSource = self;
    grid.delegate = self;
    grid.target = self;
    grid.menu = table.menu;
    [grid setDraggingSourceOperationMask:offered forLocal:YES];
    [grid setDraggingSourceOperationMask:offered forLocal:NO];
    [grid registerForDraggedTypes:@[NSPasteboardTypeFileURL]];
    grid.middleClick = table.middleClick;
    grid.doubleClick = ^(NSInteger index, NSEvent *event) {
        if (index >= 0) [weakSelf openRow:index inTab:(event.modifierFlags & NSEventModifierFlagCommand) != 0];
        else if ([NSUserDefaults.standardUserDefaults boolForKey:@"emptyGoesUp"]) [weakSelf up:nil];
    };
    grid.folderAt = ^NSString *(NSInteger index) {
        Leaf *me = weakSelf;
        if (!me || (NSUInteger)index >= me->visible.count) return nil;
        return [me->visible[index][@"dir"] boolValue] ? [me->visible[index][@"URL"] path] : nil;
    };
    grid.typeSelect = ^(NSString *letters) { [weakSelf selectTyped:letters]; };
    gridBox.documentView = grid;
    [root addSubview:gridBox];
    for (NSNotificationName name in @[NSWindowDidBecomeKeyNotification, NSWindowDidResignKeyNotification])
        [NSNotificationCenter.defaultCenter addObserver:grid selector:@selector(restyle) name:name object:window];

    pane = [[PaneView alloc] initWithFrame:NSMakeRect(W - kPaneWidth, 31, kPaneWidth, NSHeight(list.frame))];
    pane.autoresizingMask = NSViewMinXMargin | NSViewHeightSizable;
    pane.hidden = YES;
    [root addSubview:pane];
    paneWide = MAX(kPaneMin, [NSUserDefaults.standardUserDefaults doubleForKey:@"paneWidth"]);
    paneEdge = [[PaneEdge alloc] initWithFrame:NSMakeRect(W - kPaneWidth - 3, 31, 8, NSHeight(list.frame))];
    paneEdge.autoresizingMask = pane.autoresizingMask;
    paneEdge.hidden = YES;
    paneEdge.width = ^{ return [weakSelf paneWidth]; };
    paneEdge.drag = ^(CGFloat width, BOOL done) { [weakSelf dragPane:width done:done]; };
    [root addSubview:paneEdge];
    // The pane gives way when the window narrows, and its picture is made again for a new size.
    [NSNotificationCenter.defaultCenter addObserver:self selector:@selector(placePane)
                                               name:NSWindowDidResizeNotification object:window];
    [NSNotificationCenter.defaultCenter addObserver:self selector:@selector(showPane)
                                               name:NSWindowDidEndLiveResizeNotification object:window];
    sizer = dispatch_queue_create("local.leaf.sizes", dispatch_queue_attr_make_with_qos_class(DISPATCH_QUEUE_SERIAL, QOS_CLASS_UTILITY, 0));
    sizes = [NSMutableDictionary dictionary];
    sizeDue = [NSMutableDictionary dictionary];
    sizing = [NSMutableSet set];
    touched = [NSMutableSet set];
    [self line:NSMakeRect(0, 30, W, 1) mask:0];
    status = [NSTextField labelWithString:@""];
    status.frame = NSMakeRect(15, 7, W - 30, 17);
    status.autoresizingMask = NSViewWidthSizable;
    status.font = [NSFont systemFontOfSize:12];
    status.textColor = glyphColor();
    status.lineBreakMode = NSLineBreakByTruncatingTail;
    [root addSubview:status];
    // A running file job shows here: what it is doing, a bar and a Stop button.
    jobBox = [[NSView alloc] initWithFrame:NSMakeRect(W - 412, 3, 402, 24)];
    jobBox.autoresizingMask = NSViewMinXMargin;
    jobBox.hidden = YES;
    jobText = [NSTextField labelWithString:@""];
    jobText.frame = NSMakeRect(0, 4, 250, 17);
    jobText.alignment = NSTextAlignmentRight;
    jobText.font = [NSFont monospacedDigitSystemFontOfSize:12 weight:NSFontWeightRegular];
    jobText.textColor = glyphColor();
    jobText.lineBreakMode = NSLineBreakByTruncatingMiddle;
    [jobBox addSubview:jobText];
    jobBar = [[NSProgressIndicator alloc] initWithFrame:NSMakeRect(258, 6, 118, 12)];
    jobBar.style = NSProgressIndicatorStyleBar;
    jobBar.controlSize = NSControlSizeSmall;
    jobBar.minValue = 0;
    jobBar.maxValue = 1;
    [jobBox addSubview:jobBar];
    [self button:jobBox frame:NSMakeRect(380, 2, 20, 20) image:@"xmark.circle.fill"
            hint:@"Stop" action:@selector(stopJob:)].autoresizingMask = NSViewNotSizable;
    [root addSubview:jobBox];
    worker = dispatch_queue_create("local.leaf.files", DISPATCH_QUEUE_SERIAL);
    jobs = [NSMutableArray array];
    past = [NSMutableArray array];
    future = [NSMutableArray array];
    [window setFrameAutosaveName:@"LeafBrowser"];
}

// Show in Finder must reach Finder even when Leaf is set as the file viewer. A launch argument
// outranks the system-wide setting.
- (void)applicationWillFinishLaunching:(NSNotification *)notification {
    NSUserDefaults *prefs = NSUserDefaults.standardUserDefaults;
    NSMutableDictionary *launch = [[prefs volatileDomainForName:NSArgumentDomain] mutableCopy] ?: [NSMutableDictionary dictionary];
    launch[@"NSFileViewer"] = @"com.apple.finder";
    [prefs setVolatileDomain:launch forName:NSArgumentDomain];
}
- (void)applicationDidFinishLaunching:(NSNotification *)notification {
    NSUserDefaults *prefs = NSUserDefaults.standardUserDefaults;
    NSArray *marks = [prefs arrayForKey:@"bookmarks"] ?: @[NSHomeDirectory(),
        [NSHomeDirectory() stringByAppendingPathComponent:@"Desktop"],
        [NSHomeDirectory() stringByAppendingPathComponent:@"Documents"],
        [NSHomeDirectory() stringByAppendingPathComponent:@"Downloads"], @"/Volumes"];
    [prefs registerDefaults:@{@"bookmarksBar":@YES, @"emptyGoesUp":@YES, @"iconSize":@1,
                               @"paneWidth":@(kPaneWidth)}];
    NSString *savedKey = [prefs stringForKey:@"sortKey"];
    sortKey = [@[@"Modified", @"Size"] containsObject:savedKey] ? savedKey : @"Name";
    sortUp = [prefs objectForKey:@"sortAscending"] ? [prefs boolForKey:@"sortAscending"] : YES;
    showHidden = [prefs boolForKey:@"hidden"];
    session.restore(paths([prefs arrayForKey:@"tabs"]), [prefs integerForKey:@"active"],
                    paths(marks), pathOf(NSHomeDirectory()));
    [self makeMenus];
    [self makeWindow];
    [self showSort];
    [self applySettings];
    [self refresh];
    // Closing the main window ends the app even while Settings is open.
    [NSNotificationCenter.defaultCenter addObserver:NSApp selector:@selector(terminate:)
                                               name:NSWindowWillCloseNotification object:window];
    [window makeKeyAndOrderFront:nil];
    [NSApp activateIgnoringOtherApps:YES];
    // Another app may have replaced the clipboard, which cancels a pending cut.
    [NSNotificationCenter.defaultCenter addObserver:self selector:@selector(redrawRows)
                                               name:NSApplicationDidBecomeActiveNotification object:nil];
    if ([NSBundle.mainBundle objectForInfoDictionaryKey:@"NSServices"]) {
        [NSApp setServicesProvider:self];
        NSUpdateDynamicServices();
    }
    NSArray<NSArray *> *held = waiting;
    waiting = nil;
    for (NSArray<NSURL *> *each in held) [self take:each];
}
// Items handed over by macOS: the open command, a folder dropped on the Dock icon, Open With,
// or another app's Show in Finder once Leaf is set as the file viewer. A folder opens in a
// tab, reusing one that already shows it. A file is never launched from here. Its folder
// opens and the file is selected.
- (void)take:(NSArray<NSURL *> *)urls {
    if (!window) {
        if (!waiting) waiting = [NSMutableArray array];
        [waiting addObject:urls];
        return;
    }
    NSString *shown = nil;
    NSMutableSet<NSString *> *names = [NSMutableSet set];
    for (NSURL *url in urls) {
        if (!url.isFileURL) continue;
        NSString *path = url.path;
        if (!path.length || !present(path)) continue;
        BOOL inside = isFolder(path);
        NSString *folder = inside ? path : path.stringByDeletingLastPathComponent;
        if (!session.show(pathOf(folder))) continue;
        if (![folder isEqual:shown]) [names removeAllObjects];
        shown = folder;
        if (!inside) [names addObject:path.lastPathComponent];
    }
    if (shown) {
        pending = names.count ? names : nil;
        [self refresh];
    }
    [window makeKeyAndOrderFront:nil];
    [NSApp activateIgnoringOtherApps:YES];
}
- (void)application:(NSApplication *)app openURLs:(NSArray<NSURL *> *)urls { [self take:urls]; }
- (BOOL)applicationShouldTerminateAfterLastWindowClosed:(NSApplication *)app { return YES; }
- (void)save {
    NSMutableArray *open = [NSMutableArray array], *marks = [NSMutableArray array];
    for (const auto &tab : session.tabs()) [open addObject:text(tab.path)];
    for (const auto &mark : session.bookmarks()) [marks addObject:text(mark)];
    NSUserDefaults *prefs = NSUserDefaults.standardUserDefaults;
    [prefs setObject:open forKey:@"tabs"];
    [prefs setInteger:session.active() forKey:@"active"];
    [prefs setObject:marks forKey:@"bookmarks"];
}

- (void)dimTitle {
    heading.textColor = window.isMainWindow ? NSColor.labelColor : NSColor.tertiaryLabelColor;
}
// Tabs share the strip. They shrink to a minimum width, then the strip scrolls.
- (void)layoutTabs {
    NSView *bar = tabs.documentView;
    NSUInteger count = bar.subviews.count;
    if (!count) return;
    CGFloat room = NSWidth(tabs.bounds);
    CGFloat width = MAX(kTabMinWidth, MIN(kTabWidth, floor((room - kTabGap * (count - 1)) / count)));
    CGFloat x = 0;
    NSRect selected = NSZeroRect;
    for (TabView *tab in bar.subviews) {
        tab.frame = NSMakeRect(x, 4, width, kTabHeight);
        if (tab.active) selected = tab.frame;
        x += width + kTabGap;
    }
    [bar setFrameSize:NSMakeSize(x - kTabGap, 40)];
    [bar scrollRectToVisible:selected];
    // The new tab button sits just after the last tab until the strip is full.
    CGFloat after = MIN(NSMinX(tabs.frame) + x, NSMaxX(tabs.frame) + 6);
    [plusButton setFrameOrigin:NSMakePoint(after, NSMinY(plusButton.frame))];
}
- (void)drawStrips {
    NSView *bar = tabs.documentView;
    for (NSView *v in [bar.subviews copy]) [v removeFromSuperview];
    for (size_t i = 0; i < session.tabs().size(); i++) {
        TabView *tab = [[TabView alloc] initWithPath:text(session.tabs()[i].path) index:i
                                              active:i == session.active() owner:self];
        NSMenu *menu = [NSMenu new];
        command(menu, @"Duplicate Tab", self, @selector(duplicateTab:), @"").tag = i;
        command(menu, @"Close Tab", self, @selector(closeTab:), @"").tag = i;
        tab.menu = menu;
        [bar addSubview:tab];
    }
    [self layoutTabs];
    bar = favorites.documentView;
    for (NSView *v in [bar.subviews copy]) [v removeFromSuperview];
    NSMutableParagraphStyle *clip = [NSMutableParagraphStyle new];
    clip.lineBreakMode = NSLineBreakByTruncatingMiddle;
    NSDictionary *style = @{NSFontAttributeName:[NSFont systemFontOfSize:13],
                            NSForegroundColorAttributeName:NSColor.labelColor,
                            NSParagraphStyleAttributeName:clip};
    CGFloat x = 0;
    for (size_t i = 0; i < session.bookmarks().size(); i++) {
        NSString *p = text(session.bookmarks()[i]);
        LeafButton *b = [self button:bar frame:NSMakeRect(x,0,120,30) image:@"folder"
                                 hint:p action:@selector(visit:)];
        NSString *title = [@"  " stringByAppendingString:nameOf(p)];
        b.attributedTitle = [[NSAttributedString alloc] initWithString:title attributes:style];
        b.imagePosition = NSImageLeft;
        CGFloat width = MIN(200, ceil([title sizeWithAttributes:style].width) + 34);
        b.frame = NSMakeRect(x,0,width,30);
        b.tag = i;
        b.middleAction = @selector(visitInTab:);
        b.moveAction = @selector(moveMark:);
        NSMenu *menu = [NSMenu new];
        command(menu, @"Open in New Tab", self, @selector(visitInTab:), @"").tag = i;
        command(menu, @"Remove Bookmark", self, @selector(removeMark:), @"").tag = i;
        b.menu = menu;
        x += width + 14;
    }
    [bar setFrameSize:NSMakeSize(MAX(x,1),30)];
    BOOL marked = session.marked(session.current().path);
    starButton.image = symbol(marked ? @"star.fill" : @"star", @"Bookmark", 16);
    starButton.contentTintColor = marked ? [NSColor colorWithSRGBRed:0.98 green:0.72 blue:0.05 alpha:1]
                                         : glyphColor();
}

- (void)refresh {
    [self save];
    [self drawStrips];
    NSString *p = text(session.current().path);
    location.stringValue = p;
    filter.stringValue = @"";
    window.title = heading.stringValue = [@"Leaf  •  " stringByAppendingString:nameOf(p)];
    backButton.enabled = !session.current().previous.empty();
    forwardButton.enabled = !session.current().next.empty();
    [self endSearch];
    [self stopMeasuring];
    [window makeFirstResponder:[self focus]];
    all = visible = @[];
    [self reloadList];
    status.stringValue = @"Loading folder…";
    status.toolTip = nil;
    NSUInteger request = ++generation;
    loaded = NO;
    [self watch:p];
    NSString *orderKey = sortKey;
    BOOL orderUp = sortUp, hidden = showHidden;
    NSDictionary *known = [[self weights] copy];
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED,0), ^{
        @autoreleasepool {
            NSError *error = nil;
            NSArray<NSDictionary *> *ordered = sortRows(listFolder(p, hidden, &error), orderKey, orderUp, known);
            dispatch_async(dispatch_get_main_queue(), ^{
                // A later navigation may have completed while a network volume was responding.
                if (request != self->generation) return;
                if (error) { [self failed:error]; return; }
                // The sort may have changed while the folder was loading.
                BOOL current = [orderKey isEqual:self->sortKey] && orderUp == self->sortUp;
                self->all = current ? ordered : sortRows(ordered, self->sortKey, self->sortUp, [self weights]);
                self->loaded = YES;
                [self measure:self->all onlyNew:NO];
                [self filterRows];
            });
        }
    });
}
// The list or the icon view, whichever is showing. Both show `visible`.
- (NSView *)focus { return icons ? grid : table; }
- (NSIndexSet *)chosen {
    if (!icons) return table.selectedRowIndexes;
    NSMutableIndexSet *rows = [NSMutableIndexSet indexSet];
    for (NSIndexPath *each in grid.selectionIndexPaths) [rows addIndex:each.item];
    return rows;
}
- (void)pick:(NSIndexSet *)rows {
    if (!icons) {
        [table selectRowIndexes:rows byExtendingSelection:NO];
        return;
    }
    NSMutableSet<NSIndexPath *> *paths = [NSMutableSet set];
    [rows enumerateIndexesUsingBlock:^(NSUInteger row, BOOL *) {
        [paths addObject:[NSIndexPath indexPathForItem:row inSection:0]];
    }];
    grid.selectionIndexPaths = paths;
    [self selectionChanged]; // The icon view reports only what the user selects.
}
- (void)scrollTo:(NSUInteger)row {
    if (!icons) [table scrollRowToVisible:row];
    else if (row < visible.count) {
        [grid layoutSubtreeIfNeeded];
        [grid scrollToItemsAtIndexPaths:[NSSet setWithObject:[NSIndexPath indexPathForItem:row inSection:0]]
                         scrollPosition:NSCollectionViewScrollPositionNearestHorizontalEdge];
    }
}
// The row under a right-click, or -1 on empty space.
- (NSInteger)clicked { return icons ? grid.clickedIndex : table.clickedRow; }
- (void)reloadList {
    if (icons) {
        grid.selectionIndexPaths = [NSSet set];
        [grid reloadData];
    } else {
        [table deselectAll:nil];
        [table reloadData];
    }
}
- (void)failed:(NSError *)error {
    [self endSearch];
    all = visible = @[];
    [self reloadList];
    status.stringValue = [NSString stringWithFormat:@"Cannot open folder. %@  Retry with ⌘R.", error.localizedDescription];
    status.toolTip = status.stringValue;
}
// Watch the folder on screen so the list follows changes made elsewhere. FSEvents holds no
// file handle, so a watched volume can still be ejected.
- (void)watch:(NSString *)p {
    if (watch && [p isEqual:watched]) return;
    if (watch) {
        FSEventStreamStop(watch);
        FSEventStreamInvalidate(watch);
        FSEventStreamRelease(watch);
        watch = NULL;
    }
    watched = p;
    if (!p.length) return;
    // Events carry resolved paths, so depth is counted on the resolved folder.
    char real[PATH_MAX];
    NSString *resolved = realpath(p.fileSystemRepresentation, real) ?
        [NSFileManager.defaultManager stringWithFileSystemRepresentation:real length:strlen(real)] : p;
    watchDepth = resolved.pathComponents.count;
    FSEventStreamContext context = {0, (__bridge void *)self, NULL, NULL, NULL};
    watch = FSEventStreamCreate(NULL, folderChanged, &context, (__bridge CFArrayRef)@[p],
        kFSEventStreamEventIdSinceNow, 0.3, kFSEventStreamCreateFlagUseCFTypes |
        kFSEventStreamCreateFlagWatchRoot | kFSEventStreamCreateFlagNoDefer);
    if (!watch) return;
    FSEventStreamSetDispatchQueue(watch, dispatch_get_main_queue());
    if (FSEventStreamStart(watch)) return;
    FSEventStreamInvalidate(watch);
    FSEventStreamRelease(watch);
    watch = NULL;
}
// The stream reports the whole tree below the folder. Only the folder itself and its direct
// children can alter a row. A child folder's own change moves its date.
- (void)folderEvents:(NSArray<NSString *> *)paths flags:(const FSEventStreamEventFlags *)flags count:(size_t)count {
    const FSEventStreamEventFlags wide = kFSEventStreamEventFlagRootChanged | kFSEventStreamEventFlagMustScanSubDirs;
    BOOL rows = NO;
    for (size_t i = 0; i < count && i < paths.count; i++) {
        NSString *each = paths[i];
        while (each.length > 1 && [each hasSuffix:@"/"]) each = [each substringToIndex:each.length - 1];
        NSArray<NSString *> *parts = each.pathComponents;
        if ((flags[i] & wide) || parts.count <= watchDepth + 1) rows = YES;
        if (!folderSizes) continue;
        // A change anywhere below a child folder alters what that folder holds.
        if (flags[i] & wide) [touched addObjectsFromArray:[all valueForKey:@"Name"]];
        else if (parts.count > watchDepth) [touched addObject:parts[watchDepth]];
    }
    if (touched.count && !remeasuring) {
        remeasuring = YES;
        [self performSelector:@selector(remeasure) withObject:nil afterDelay:1];
    }
    if (rows) [self recheck];
}
// Folder sizes. Each folder is added up in the background, one at a time. A size that is
// already known stays on screen until its new value arrives. With onlyNew, folders that have
// a size are left alone.
- (NSDictionary<NSString *, NSNumber *> *)weights { return folderSizes ? sizes : nil; }
- (void)measure:(NSArray<NSDictionary *> *)rows onlyNew:(BOOL)onlyNew {
    if (!folderSizes) return;
    if (!sizeStop) sizeStop = std::make_shared<std::atomic<bool>>(false);
    StopFlag stop = sizeStop;
    for (NSDictionary *row in rows) {
        if (!holdsTree(row)) continue;
        NSURL *url = row[@"URL"];
        NSString *path = url.path;
        if ([sizing containsObject:path] || (onlyNew && sizes[path])) continue;
        [sizing addObject:path];
        dispatch_async(sizer, ^{
            if (stop->load()) return;
            CFAbsoluteTime began = CFAbsoluteTimeGetCurrent();
            long long bytes = bytesIn(url, *stop);
            NSTimeInterval took = CFAbsoluteTimeGetCurrent() - began;
            dispatch_async(dispatch_get_main_queue(), ^{
                if (!stop->load()) [self sized:path bytes:bytes took:took];
            });
        });
    }
}
- (void)sized:(NSString *)path bytes:(long long)bytes took:(NSTimeInterval)took {
    [sizing removeObject:path];
    sizes[path] = @(bytes);
    // A folder that is slow to add up is not added up again for a while, however busy it is.
    sizeDue[path] = @(NSProcessInfo.processInfo.systemUptime + MAX(5, took * 20));
    NSUInteger row = [visible indexOfObjectPassingTest:^BOOL(NSDictionary *each, NSUInteger, BOOL *) {
        return [[each[@"URL"] path] isEqual:path];
    }];
    if (row != NSNotFound && !icons)
        [table reloadDataForRowIndexes:[NSIndexSet indexSetWithIndex:row]
                         columnIndexes:[NSIndexSet indexSetWithIndex:[table columnWithIdentifier:@"Size"]]];
    // Under Size the order settles once every folder is known.
    if (!sizing.count && [sortKey isEqual:@"Size"]) {
        NSArray<NSDictionary *> *ordered = sortRows(all, sortKey, sortUp, sizes);
        if (searching || ![ordered isEqualToArray:all]) {
            all = ordered;
            [self filterRowsKeeping:YES];
        }
    }
    if (row != NSNotFound && [[self chosen] containsIndex:row]) [self selectionChanged];
}
// Add up the child folders that changed, each no sooner than it is due.
- (void)remeasure {
    remeasuring = NO;
    NSTimeInterval now = NSProcessInfo.processInfo.systemUptime, next = 0;
    NSMutableArray<NSDictionary *> *rows = [NSMutableArray array];
    NSMutableSet<NSString *> *later = [NSMutableSet set];
    for (NSDictionary *row in all) {
        if (![touched containsObject:row[@"Name"]]) continue;
        NSTimeInterval due = sizeDue[[row[@"URL"] path]].doubleValue;
        if (due <= now) { [rows addObject:row]; continue; }
        [later addObject:row[@"Name"]];
        next = next ? MIN(next, due) : due;
    }
    touched = later;
    [self measure:rows onlyNew:NO];
    if (!later.count) return;
    remeasuring = YES;
    [self performSelector:@selector(remeasure) withObject:nil afterDelay:next - now + 0.1];
}
// Navigation and turning the setting off both end the work in hand.
- (void)stopMeasuring {
    if (sizeStop) sizeStop->store(true);
    sizeStop = nullptr;
    [sizing removeAllObjects];
    [touched removeAllObjects];
    remeasuring = NO;
    [NSObject cancelPreviousPerformRequestsWithTarget:self selector:@selector(remeasure) object:nil];
    if (sizes.count > 20000) {
        [sizes removeAllObjects];
        [sizeDue removeAllObjects];
    }
}
// What the Size column shows. A folder has a size once it has been added up.
- (NSString *)sizeText:(NSDictionary *)item {
    if (!folderSizes || !holdsTree(item)) return item[@"Size"];
    NSString *path = [item[@"URL"] path];
    NSNumber *known = sizes[path];
    if (known) return [NSByteCountFormatter stringFromByteCount:known.longLongValue countStyle:NSByteCountFormatterCountStyleFile];
    return [sizing containsObject:path] ? @"…" : @"—";
}
// Read the folder on screen again without disturbing the filter, the selection or the scroll
// position. Changes that arrive during a read are folded into one more read.
- (void)recheck {
    if (checking) { stale = YES; return; }
    checking = YES;
    NSString *p = text(session.current().path);
    NSUInteger request = ++generation;
    BOOL hidden = showHidden;
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY,0), ^{
        @autoreleasepool {
            NSError *error = nil;
            NSArray<NSDictionary *> *rows = listFolder(p, hidden, &error);
            dispatch_async(dispatch_get_main_queue(), ^{
                self->checking = NO;
                BOOL again = self->stale;
                self->stale = NO;
                if (request == self->generation) {
                    if (error) [self failed:error];
                    else [self adopt:sortRows(rows, self->sortKey, self->sortUp, [self weights])];
                }
                if (again) [self recheck];
            });
        }
    });
}
- (void)adopt:(NSArray<NSDictionary *> *)rows {
    if (loaded && [rows isEqualToArray:all]) return;
    BOOL keep = loaded; // A recheck that overtook the first load behaves like that load.
    all = rows;
    loaded = YES;
    status.toolTip = nil;
    [self measure:rows onlyNew:YES];
    // Search results are a picture of the moment the search ran. They stay as they are.
    if (!searching) [self filterRowsKeeping:keep];
}
- (void)filterRows { [self filterRowsKeeping:NO]; }
// Puts the rows on screen: the search results, or the folder narrowed by the filter. With keep
// the view stays where it is scrolled and holds on to its selection. Otherwise it returns to
// the top or to the selection.
- (void)filterRowsKeeping:(BOOL)keep {
    NSSet<NSString *> *held = nil;
    if (keep && !pending) held = [NSSet setWithArray:[[[self targets:nil] valueForKey:@"URL"] valueForKey:@"path"]];
    NSString *q = filter.stringValue;
    if (searching) visible = sortRows(found, sortKey, sortUp, [self weights]);
    else visible = q.length ? [all filteredArrayUsingPredicate:[NSPredicate predicateWithBlock:
        ^BOOL(NSDictionary *row, NSDictionary *) {
            return [row[@"Name"] localizedCaseInsensitiveContainsString:q];
        }]] : all;
    [self reloadList];
    if (!keep && visible.count) [self scrollTo:0];
    NSIndexSet *rows = nil;
    if (pending) rows = [visible indexesOfObjectsPassingTest:^BOOL(NSDictionary *row, NSUInteger, BOOL *) {
        return [self->pending containsObject:row[@"Name"]];
    }];
    else if (held.count) rows = [visible indexesOfObjectsPassingTest:^BOOL(NSDictionary *row, NSUInteger, BOOL *) {
        return [held containsObject:[row[@"URL"] path]];
    }];
    pending = nil;
    if (rows.count) {
        [self pick:rows];
        if (!keep) [self scrollTo:rows.firstIndex];
    }
    [self showCount];
    [self selectionChanged];
}
// What items weigh together: files by their size and folders once they have been added up.
// Nil when none of them has a known size.
- (NSString *)weightOf:(NSArray<NSDictionary *> *)items {
    long long sum = 0;
    NSUInteger known = 0, unknown = 0;
    for (NSDictionary *item in items) {
        NSNumber *held = holdsTree(item) ? [self weights][[item[@"URL"] path]] : item[@"bytes"];
        if (held) {
            sum += held.longLongValue;
            known++;
        } else if (holdsTree(item)) unknown++;
    }
    if (!known) return nil;
    NSString *amount = [NSByteCountFormatter stringFromByteCount:sum countStyle:NSByteCountFormatterCountStyleFile];
    return unknown ? [amount stringByAppendingString:@" without folders"] : amount;
}
- (void)showCount {
    if (status.toolTip) return; // The folder failed to load and its error stays up.
    size_t open = session.tabs().size();
    NSString *here = nameOf(text(session.current().path));
    // The selection adds its count and size.
    NSString *picked = @"";
    NSIndexSet *rows = [self chosen];
    if (rows.count && rows.lastIndex < visible.count) {
        NSString *weight = [self weightOf:[visible objectsAtIndexes:rows]];
        picked = [NSString stringWithFormat:@"   •   %lu selected%@", (unsigned long)rows.count,
                  weight ? [@", " stringByAppendingString:weight] : @""];
    }
    if (searching && seeking)
        status.stringValue = [NSString stringWithFormat:@"Searching “%@” and its subfolders…   %lu found%@",
            here, (unsigned long)visible.count, picked];
    else if (searching)
        status.stringValue = [NSString stringWithFormat:@"%lu found in “%@” and its subfolders%@%@   •   Esc returns to the folder",
            (unsigned long)visible.count, here, searchCapped ? @", the first ones only" : @"", picked];
    else status.stringValue = [NSString stringWithFormat:@"%lu of %lu items%@%@   •   %zu %@",
        (unsigned long)visible.count, (unsigned long)all.count, picked,
        filter.stringValue.length ? @"   •   Return searches subfolders" : @"", open, open == 1 ? @"tab" : @"tabs"];
}
// Search in subfolders. Typing in the filter narrows the folder on screen. Return carries the
// same text down the whole tree below it and the matches replace the listing until the text
// changes, Escape is pressed or the folder is left.
- (void)search:(NSString *)wanted {
    wanted = [wanted stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
    if (!wanted.length || status.toolTip) { NSBeep(); return; }
    NSSet<NSString *> *pick = pending;
    pending = nil;
    [self endSearch];
    searching = seeking = YES;
    searchCapped = NO;
    searchText = wanted;
    searchPick = pick;
    found = [NSMutableArray array];
    StopFlag stop = std::make_shared<std::atomic<bool>>(false);
    searchStop = stop;
    NSUInteger run = ++searchRun;
    [table tableColumnWithIdentifier:@"Where"].hidden = NO;
    [table sizeToFit];
    [self filterRows];
    NSString *folder = text(session.current().path);
    BOOL hidden = showHidden;
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        findBelow(folder, wanted, hidden, *stop, ^(NSArray<NSDictionary *> *batch, BOOL done, BOOL capped) {
            dispatch_async(dispatch_get_main_queue(), ^{
                if (run != self->searchRun || !self->searching) return;
                [self->found addObjectsFromArray:batch];
                if (done) {
                    self->seeking = NO;
                    self->searchCapped = capped;
                    self->pending = self->searchPick;
                    self->searchPick = nil;
                }
                if (batch.count || self->pending) [self filterRowsKeeping:YES];
                else [self showCount];
            });
        });
    });
}
// Stops a search and forgets its results. The caller puts the folder back on screen.
- (void)endSearch {
    if (searchStop) searchStop->store(true);
    searchStop = nullptr;
    searchRun++;
    found = nil;
    searchPick = nil;
    if (!searching) return;
    searching = seeking = NO;
    [table tableColumnWithIdentifier:@"Where"].hidden = YES;
    [table sizeToFit];
}
- (void)searchBelow:(id)sender {
    if (filter.stringValue.length) {
        [self search:filter.stringValue];
        if (searching) [window makeFirstResponder:[self focus]];
        return;
    }
    [filter selectText:nil];
    if (!status.toolTip) status.stringValue = @"Type part of a name, then press Return to search this folder and its subfolders.";
}
// Escape in the list or the icon view. Leaves a search and clears the filter.
- (void)clearFilter:(id)sender {
    BOOL narrowed = searching || filter.stringValue.length;
    filter.stringValue = @"";
    [self endSearch];
    if (narrowed && !status.toolTip) [self filterRows];
    [window makeFirstResponder:[self focus]];
}
- (void)controlTextDidChange:(NSNotification *)note {
    if (note.object != filter || status.toolTip) return;
    [self endSearch];
    [self filterRows];
}
// Return in the filter searches the subfolders. Escape clears the filter or restores the
// location, then returns to the list.
- (BOOL)control:(NSControl *)control textView:(NSTextView *)view doCommandBySelector:(SEL)action {
    if (control == filter && action == @selector(insertNewline:)) {
        [self searchBelow:nil];
        return YES;
    }
    if (action != @selector(cancelOperation:)) return NO;
    if (control == filter) [self clearFilter:nil];
    else {
        location.stringValue = text(session.current().path);
        [window makeFirstResponder:[self focus]];
    }
    return YES;
}
- (NSInteger)numberOfRowsInTableView:(NSTableView *)view { return visible.count; }
// Typing selects the next row whose name starts with the typed letters.
- (NSString *)tableView:(NSTableView *)view typeSelectStringForTableColumn:(NSTableColumn *)column row:(NSInteger)row {
    return [column.identifier isEqual:@"Name"] && (NSUInteger)row < visible.count ? visible[row][@"Name"] : nil;
}
// The icon view has no type to select of its own. The first name that starts with the letters wins.
- (void)selectTyped:(NSString *)letters {
    NSStringCompareOptions loose = NSCaseInsensitiveSearch | NSDiacriticInsensitiveSearch | NSAnchoredSearch;
    NSUInteger row = [visible indexOfObjectPassingTest:^BOOL(NSDictionary *each, NSUInteger, BOOL *) {
        return [each[@"Name"] rangeOfString:letters options:loose].location != NSNotFound;
    }];
    if (row == NSNotFound) return;
    [self pick:[NSIndexSet indexSetWithIndex:row]];
    [self scrollTo:row];
}
// A click on a column header sorts by it. A second click reverses the order. Names start
// ascending. Dates and sizes start with the newest and the largest. Search results are not
// sorted by where they lie.
- (void)tableView:(NSTableView *)view didClickTableColumn:(NSTableColumn *)column {
    if (![column.identifier isEqual:@"Where"]) [self sortBy:column.identifier];
}
- (void)sortFromMenu:(NSMenuItem *)sender { [self sortBy:sender.representedObject]; }
- (void)sortBy:(NSString *)key {
    if ([key isEqual:sortKey]) sortUp = !sortUp;
    else {
        sortKey = key;
        sortUp = [sortKey isEqual:@"Name"];
    }
    NSUserDefaults *prefs = NSUserDefaults.standardUserDefaults;
    [prefs setObject:sortKey forKey:@"sortKey"];
    [prefs setBool:sortUp forKey:@"sortAscending"];
    [self showSort];
    if (!all.count && !searching) return;
    NSArray *chosen = [[self targets:nil] valueForKey:@"Name"];
    pending = chosen.count ? [NSSet setWithArray:chosen] : nil;
    all = sortRows(all, sortKey, sortUp, [self weights]);
    [self filterRows];
}
- (void)showSort {
    for (NSTableColumn *column in table.tableColumns)
        [(HeaderCell *)column.headerCell setArrow:[column.identifier isEqual:sortKey] ? (sortUp ? 1 : -1) : 0];
    [table.headerView setNeedsDisplay:YES];
}
- (id<NSPasteboardWriting>)tableView:(NSTableView *)view pasteboardWriterForRow:(NSInteger)row {
    return (NSUInteger)row < visible.count ? visible[row][@"URL"] : nil;
}
// The folder row a drop is aimed at. Anywhere else means the current folder.
- (NSString *)folderAtRow:(NSInteger)row spot:(NSTableViewDropOperation)spot {
    if (spot != NSTableViewDropOn || row < 0 || (NSUInteger)row >= visible.count) return nil;
    return [visible[row][@"dir"] boolValue] ? [visible[row][@"URL"] path] : nil;
}
- (NSDragOperation)tableView:(NSTableView *)view validateDrop:(id<NSDraggingInfo>)info
                 proposedRow:(NSInteger)row proposedDropOperation:(NSTableViewDropOperation)spot {
    NSString *folder = [self folderAtRow:row spot:spot];
    if (!folder) [view setDropRow:-1 dropOperation:NSTableViewDropOn];
    return [self dropKind:info into:folder];
}
- (BOOL)tableView:(NSTableView *)view acceptDrop:(id<NSDraggingInfo>)info row:(NSInteger)row
    dropOperation:(NSTableViewDropOperation)spot {
    return [self acceptDrop:info into:[self folderAtRow:row spot:spot]];
}
// What dropping files into a folder would do. Like Finder, a drop moves within a volume and
// copies across volumes. Option copies. Command moves.
- (NSDragOperation)dropKind:(id<NSDraggingInfo>)info into:(NSString *)folder {
    if (!folder) folder = text(session.current().path);
    NSArray<NSURL *> *urls = fileURLs(info.draggingPasteboard);
    if (!urls.count) return NSDragOperationNone;
    BOOL allHere = YES;
    for (NSURL *url in urls) {
        if (leaf::inside(pathOf(folder), pathOf(url.path))) return NSDragOperationNone;
        if (![url.path.stringByDeletingLastPathComponent isEqual:folder]) allHere = NO;
    }
    NSDragOperation mask = info.draggingSourceOperationMask;
    id from = nil, to = nil;
    [urls[0] getResourceValue:&from forKey:NSURLVolumeIdentifierKey error:nullptr];
    [[NSURL fileURLWithPath:folder isDirectory:YES] getResourceValue:&to forKey:NSURLVolumeIdentifierKey
                                                              error:nullptr];
    BOOL sameVolume = from && to && [from isEqual:to];
    BOOL canMove = (mask & NSDragOperationMove) || (mask & NSDragOperationGeneric);
    BOOL move = canMove && (sameVolume || !(mask & NSDragOperationCopy));
    if (move) return allHere ? NSDragOperationNone : NSDragOperationMove;
    return mask & NSDragOperationCopy ? NSDragOperationCopy : NSDragOperationNone;
}
- (BOOL)acceptDrop:(id<NSDraggingInfo>)info into:(NSString *)folder {
    if (!folder) folder = text(session.current().path);
    NSDragOperation kind = [self dropKind:info into:folder];
    if (kind == NSDragOperationNone) return NO;
    [self transfer:fileURLs(info.draggingPasteboard) to:folder moving:kind == NSDragOperationMove];
    return YES;
}
- (NSView *)tableView:(NSTableView *)view viewForTableColumn:(NSTableColumn *)column row:(NSInteger)row {
    NSDictionary *item = visible[row];
    NSString *key = column.identifier;
    BOOL first = [key isEqual:@"Name"];
    NSTableCellView *cell = [view makeViewWithIdentifier:key owner:nil];
    if (!cell) {
        cell = [[NSTableCellView alloc] initWithFrame:NSMakeRect(0,0,column.width,27)];
        cell.identifier = key;
        CGFloat left = first ? 52 : 11;
        NSTextField *label = [NSTextField labelWithString:@""];
        label.frame = NSMakeRect(left,5,column.width-left-4,18);
        label.autoresizingMask = NSViewWidthSizable;
        // A long path keeps its end, the folder nearest to the item.
        label.lineBreakMode = [key isEqual:@"Where"] ? NSLineBreakByTruncatingHead : NSLineBreakByTruncatingMiddle;
        label.font = [NSFont systemFontOfSize:13];
        [cell addSubview:label];
        cell.textField = label;
        if (first) {
            NSImageView *icon = [[NSImageView alloc] initWithFrame:NSMakeRect(15,3,26,21)];
            [icon unregisterDraggedTypes]; // A drop on the icon belongs to the list.
            [cell addSubview:icon];
            cell.imageView = icon;
        }
    }
    NSString *value = [key isEqual:@"Size"] ? [self sizeText:item] : item[key] ?: @"";
    cell.textField.stringValue = value;
    cell.toolTip = value;
    cell.alphaValue = [self cutPending] && [cutPaths containsObject:[item[@"URL"] path]] ? 0.45 : 1;
    if (first) {
        BOOL dir = [item[@"dir"] boolValue];
        cell.imageView.image = dir ? symbol(@"folder.fill", @"Folder", 16) : fileIcon(item);
        cell.imageView.contentTintColor = dir ? accentColor() : nil;
    }
    return cell;
}
// The icon view shows the same rows. A file starts with the icon of its type and takes a
// picture of its own contents when Quick Look has one.
- (NSInteger)collectionView:(NSCollectionView *)view numberOfItemsInSection:(NSInteger)section { return visible.count; }
- (NSCollectionViewItem *)collectionView:(NSCollectionView *)view itemForRepresentedObjectAtIndexPath:(NSIndexPath *)path {
    IconItem *holder = [view makeItemWithIdentifier:@"icon" forIndexPath:path];
    [self fill:holder with:visible[path.item]];
    return holder;
}
- (void)fill:(IconItem *)holder with:(NSDictionary *)item {
    IconCell *cell = (IconCell *)holder.view;
    NSURL *url = item[@"URL"];
    BOOL dir = [item[@"dir"] boolValue];
    [holder stopAsking];
    holder.representedObject = url;
    cell.side = iconSide;
    cell.label.stringValue = item[@"Name"];
    cell.toolTip = item[@"Where"] ? url.path : item[@"Name"];
    cell.alphaValue = [self cutPending] && [cutPaths containsObject:url.path] ? 0.45 : 1;
    cell.picture.image = dir ? symbol(@"folder.fill", @"Folder", iconSide * 0.68) : fileIcon(item);
    cell.picture.contentTintColor = dir ? accentColor() : nil;
    if (!dir && ![item[@"own"] boolValue]) {
        __weak IconItem *weak = holder;
        holder.asking = picture(item, iconSide, window.backingScaleFactor, ^(NSImage *made) {
            IconItem *still = weak;
            if ([still.representedObject isEqual:url]) ((IconCell *)still.view).picture.image = made;
        });
    }
    cell.needsLayout = YES;
    [cell restyle];
}
- (void)collectionView:(NSCollectionView *)view didSelectItemsAtIndexPaths:(NSSet<NSIndexPath *> *)paths { [self selectionChanged]; }
- (void)collectionView:(NSCollectionView *)view didDeselectItemsAtIndexPaths:(NSSet<NSIndexPath *> *)paths { [self selectionChanged]; }
- (BOOL)collectionView:(NSCollectionView *)view canDragItemsAtIndexPaths:(NSSet<NSIndexPath *> *)paths withEvent:(NSEvent *)event { return YES; }
- (id<NSPasteboardWriting>)collectionView:(NSCollectionView *)view pasteboardWriterForItemAtIndexPath:(NSIndexPath *)path {
    return (NSUInteger)path.item < visible.count ? visible[path.item][@"URL"] : nil;
}

- (void)navigate:(NSString *)p newTab:(BOOL)create {
    if (!p.length) return;
    if (create) session.open(pathOf(p));
    else session.current().navigate(pathOf(p));
    [self refresh];
}
- (void)openRow:(NSInteger)row inTab:(BOOL)newTab {
    if (row >= 0 && (NSUInteger)row < visible.count) [self openItem:visible[row] inTab:newTab];
}
- (void)openItem:(NSDictionary *)item inTab:(BOOL)newTab {
    if (!item) return;
    NSURL *url = item[@"URL"];
    if ([item[@"dir"] boolValue]) [self navigate:url.path newTab:newTab];
    else if (!newTab && ![NSWorkspace.sharedWorkspace openURL:url]) {
        status.stringValue = @"The selected item could not be opened.";
    }
}
// Open With lists the apps that can open an item. The usual one comes first, the rest follow
// by name and Other… picks any application. Leaf itself is left out.
- (NSMenu *)appsFor:(NSURL *)url {
    NSWorkspace *space = NSWorkspace.sharedWorkspace;
    NSMutableArray<NSURL *> *apps = [NSMutableArray array];
    NSMutableSet<NSString *> *seen = [NSMutableSet setWithObject:NSBundle.mainBundle.bundleIdentifier ?: @""];
    auto name = [](NSURL *app) {
        NSString *shown = [NSFileManager.defaultManager displayNameAtPath:app.path];
        return [shown.pathExtension isEqual:@"app"] ? shown.stringByDeletingPathExtension : shown;
    };
    auto note = [&](NSURL *app) {
        NSString *ident = [NSBundle bundleWithURL:app].bundleIdentifier ?: app.path;
        if ([seen containsObject:ident]) return;
        [seen addObject:ident];
        [apps addObject:app];
    };
    NSURL *usual = [space URLForApplicationToOpenURL:url];
    if (usual) note(usual);
    BOOL marked = apps.count > 0;
    for (NSURL *app in [[space URLsForApplicationsToOpenURL:url] sortedArrayUsingComparator:
            ^NSComparisonResult(NSURL *a, NSURL *b) { return [name(a) localizedStandardCompare:name(b)]; }]) note(app);
    NSMenu *menu = [NSMenu new];
    menu.autoenablesItems = NO;
    for (NSUInteger i = 0; i < apps.count; i++) {
        BOOL first = marked && i == 0;
        NSMenuItem *entry = command(menu, first ? [name(apps[i]) stringByAppendingString:@" (default)"] : name(apps[i]),
                                    self, @selector(openWith:), @"");
        entry.representedObject = @{@"url":url, @"app":apps[i]};
        NSImage *icon = [[space iconForFile:apps[i].path] copy];
        icon.size = NSMakeSize(16, 16);
        entry.image = icon;
        if (first && apps.count > 1) [menu addItem:NSMenuItem.separatorItem];
    }
    if (apps.count) [menu addItem:NSMenuItem.separatorItem];
    command(menu, @"Other…", self, @selector(openWith:), @"").representedObject = @{@"url":url};
    return menu;
}
- (void)openWith:(NSMenuItem *)sender {
    NSDictionary *choice = sender.representedObject;
    NSURL *url = choice[@"url"];
    if (choice[@"app"]) { [self open:url with:choice[@"app"]]; return; }
    NSOpenPanel *panel = [NSOpenPanel openPanel];
    panel.directoryURL = [NSURL fileURLWithPath:@"/Applications" isDirectory:YES];
    panel.allowedContentTypes = @[UTTypeApplication];
    panel.prompt = @"Open";
    panel.message = [NSString stringWithFormat:@"Choose an application to open “%@”.", url.lastPathComponent];
    [panel beginSheetModalForWindow:window completionHandler:^(NSModalResponse answer) {
        if (answer == NSModalResponseOK && panel.URL) [self open:url with:panel.URL];
    }];
}
- (void)open:(NSURL *)url with:(NSURL *)app {
    [NSWorkspace.sharedWorkspace openURLs:@[url] withApplicationAtURL:app
        configuration:[NSWorkspaceOpenConfiguration configuration]
        completionHandler:^(NSRunningApplication *, NSError *error) {
            if (!error) return;
            dispatch_async(dispatch_get_main_queue(), ^{
                [self warn:@"The item could not be opened." details:@[error.localizedDescription]];
            });
        }];
}
// The items a command applies to. A context menu entry carries its own. Shortcuts use the
// selection.
- (NSArray<NSDictionary *> *)targets:(id)sender {
    if ([sender isKindOfClass:NSMenuItem.class] && [[sender representedObject] isKindOfClass:NSArray.class])
        return [sender representedObject];
    NSIndexSet *rows = [[self chosen] indexesPassingTest:^BOOL(NSUInteger row, BOOL *) {
        return row < self->visible.count;
    }];
    return [visible objectsAtIndexes:rows];
}
// The archives among some items. Leaf unpacks these.
- (NSArray<NSDictionary *> *)archivesIn:(NSArray<NSDictionary *> *)items {
    return [items filteredArrayUsingPredicate:[NSPredicate predicateWithBlock:^BOOL(NSDictionary *item, NSDictionary *) {
        return ![item[@"dir"] boolValue] && ![item[@"own"] boolValue] && archiveStem(item[@"Name"]) != nil;
    }]];
}
// Right-click menu. On a row it covers that row, or the whole selection when the row is part
// of it. On empty space it covers the current folder. Each entry carries its items, so a
// listing that reloads while the menu is open cannot redirect the action.
- (void)menuNeedsUpdate:(NSMenu *)menu {
    [menu removeAllItems];
    NSInteger row = [self clicked];
    BOOL onRow = row >= 0 && (NSUInteger)row < visible.count;
    NSArray<NSDictionary *> *items = @[];
    if (onRow) items = [[self chosen] containsIndex:row] ? [self targets:nil] : @[visible[row]];
    BOOL single = items.count == 1, folder = single && [items[0][@"dir"] boolValue];
    auto add = [&](NSString *title, SEL action) {
        NSMenuItem *entry = command(menu, title, self, action, @"");
        entry.representedObject = items;
        return entry;
    };
    auto rule = [&] { [menu addItem:NSMenuItem.separatorItem]; };
    if (!onRow) {
        add(@"New Folder", @selector(newFolder:));
        add(@"Paste", @selector(pasteItems:)).enabled = holdsFiles(clipboard());
        rule();
        add(@"Reload", @selector(reload:));
        add(@"Show in Finder", @selector(reveal:));
        rule();
        add(@"Properties", @selector(properties:));
        return;
    }
    if (single) add(@"Open", @selector(openFromMenu:));
    if (folder) add(@"Open in New Tab", @selector(openInTabFromMenu:));
    if (single) [menu addItemWithTitle:@"Open With" action:NULL keyEquivalent:@""].submenu = [self appsFor:items[0][@"URL"]];
    add(@"Quick Look", @selector(quickLook:));
    if (single && searching) add(@"Open Enclosing Folder", @selector(openParent:));
    rule();
    add(@"Cut", @selector(cutItems:));
    add(@"Copy", @selector(copyItems:));
    add(@"Paste", @selector(pasteItems:)).enabled = holdsFiles(clipboard());
    rule();
    if (single) add(@"Rename…", @selector(renameItem:));
    add(@"Move to Trash", @selector(trashItems:));
    rule();
    add(@"Compress to ZIP", @selector(compressZip:));
    add(@"Compress to 7z", @selector(compress7z:));
    NSArray<NSDictionary *> *packed = [self archivesIn:items];
    if (packed.count == items.count)
        add(single ? [NSString stringWithFormat:@"Extract to “%@”", archiveStem(items[0][@"Name"])]
                   : [NSString stringWithFormat:@"Extract %lu Archives", (unsigned long)items.count], @selector(extractItems:));
    rule();
    add(@"Show in Finder", @selector(reveal:));
    add(single ? @"Copy Path" : @"Copy Paths", @selector(copyPaths:));
    if (folder) {
        BOOL marked = session.marked(pathOf([items[0][@"URL"] path]));
        add(marked ? @"Remove from Bookmarks" : @"Add to Bookmarks", @selector(bookmarkFromMenu:));
    }
    if (!single) return;
    rule();
    add(@"Properties", @selector(properties:));
}
- (void)openFromMenu:(NSMenuItem *)sender { [self openItem:[self targets:sender].firstObject inTab:NO]; }
- (void)openInTabFromMenu:(NSMenuItem *)sender { [self openItem:[self targets:sender].firstObject inTab:YES]; }
// From a search result: go to the folder it lies in and select it there.
- (void)openParent:(id)sender {
    NSURL *url = [self targets:sender].firstObject[@"URL"];
    if (!url) { NSBeep(); return; }
    pending = [NSSet setWithObject:url.lastPathComponent];
    [self navigate:url.path.stringByDeletingLastPathComponent newTab:NO];
}
- (void)copyPaths:(id)sender {
    NSArray *lines = [[[self targets:sender] valueForKey:@"URL"] valueForKey:@"path"];
    if (!lines.count) return;
    [clipboard() clearContents];
    [clipboard() setString:[lines componentsJoinedByString:@"\n"] forType:NSPasteboardTypeString];
    [self redrawRows];
}
- (void)bookmarkFromMenu:(NSMenuItem *)sender {
    NSDictionary *item = [self targets:sender].firstObject;
    if (!item) return;
    session.toggle(pathOf([item[@"URL"] path]));
    [self drawStrips];
    [self save];
}

// File operations. Nothing is erased or replaced. Removed items go to the Trash and a name
// that is taken gets a numbered variant.
- (void)warn:(NSString *)title details:(NSArray<NSString *> *)details {
    if (!details.count) return;
    if (details.count > 8) {
        NSString *more = [NSString stringWithFormat:@"…and %lu more.", (unsigned long)details.count - 8];
        details = [[details subarrayWithRange:NSMakeRange(0, 8)] arrayByAddingObject:more];
    }
    NSAlert *alert = [NSAlert new];
    alert.alertStyle = NSAlertStyleWarning;
    alert.messageText = title;
    alert.informativeText = [details componentsJoinedByString:@"\n"];
    [alert beginSheetModalForWindow:window completionHandler:nil];
}
- (BOOL)cutPending { return cutPaths && clipboard().changeCount == cutChange; }
- (void)redrawRows {
    if (!visible.count) return;
    if (!icons) {
        [table reloadDataForRowIndexes:[NSIndexSet indexSetWithIndexesInRange:NSMakeRange(0, visible.count)]
                         columnIndexes:[NSIndexSet indexSetWithIndexesInRange:NSMakeRange(0, table.numberOfColumns)]];
        return;
    }
    for (IconItem *holder in grid.visibleItems) {
        NSIndexPath *path = [grid indexPathForItem:holder];
        if (path && (NSUInteger)path.item < visible.count) [self fill:holder with:visible[path.item]];
    }
}
// Reload the folder if it is still showing, select what changed and report failures. Search
// results are gathered again, wherever the change was made.
- (void)changed:(NSString *)folder select:(NSArray<NSString *> *)names
          title:(NSString *)title problems:(NSArray<NSString *> *)problems {
    if (searching || [folder isEqual:text(session.current().path)]) pending = names.count ? [NSSet setWithArray:names] : nil;
    if (searching) [self search:searchText];
    else if ([folder isEqual:text(session.current().path)]) [self refresh];
    [self warn:title details:problems];
}
- (void)place:(id)sender cut:(BOOL)cut {
    NSArray *urls = [[self targets:sender] valueForKey:@"URL"];
    if (!urls.count) { NSBeep(); return; }
    NSPasteboard *board = clipboard();
    [board clearContents];
    [board writeObjects:urls];
    cutPaths = cut ? [urls valueForKey:@"path"] : nil;
    cutChange = board.changeCount;
    [self redrawRows];
}
- (void)copyItems:(id)sender { [self place:sender cut:NO]; }
- (void)cutItems:(id)sender { [self place:sender cut:YES]; }
// Paste into the current folder. A cut moves the items. Anything else is copied.
- (void)pasteItems:(id)sender {
    NSPasteboard *board = clipboard();
    NSArray<NSURL *> *sources = fileURLs(board);
    if (!sources.count) { NSBeep(); return; }
    BOOL moving = [self cutPending];
    if (moving) {
        cutPaths = nil;
        [board clearContents];
    }
    [self transfer:sources to:text(session.current().path) moving:moving];
}
// File jobs. Each one is queued, runs on the worker and reports back on the main thread.
- (Job *)queue:(NSString *)verb count:(NSUInteger)count bytes:(BOOL)bytes {
    Job *job = [Job new];
    job.verb = verb;
    job.bytes = bytes;
    job.began = NSProcessInfo.processInfo.systemUptime;
    job->count = (int)count;
    [jobs addObject:job];
    if (!jobTimer) {
        jobTimer = [NSTimer timerWithTimeInterval:0.1 target:self selector:@selector(showJob) userInfo:nil repeats:YES];
        [NSRunLoop.mainRunLoop addTimer:jobTimer forMode:NSRunLoopCommonModes];
    }
    return job;
}
- (void)finish:(Job *)job {
    [jobs removeObjectIdenticalTo:job];
    [self showJob];
    if (quitting && !jobs.count) [NSApp replyToApplicationShouldTerminate:YES];
}
// A job that ends quickly never shows. A longer one takes the right of the status bar.
- (void)showJob {
    Job *job = jobs.firstObject;
    BOOL show = job && NSProcessInfo.processInfo.systemUptime - job.began > 0.4;
    if (!job) {
        [jobTimer invalidate];
        jobTimer = nil;
    }
    if (show == jobBox.hidden) {
        jobBox.hidden = !show;
        NSRect frame = status.frame;
        frame.size.width = MAX(0, NSWidth(status.superview.bounds) - 30 - (show ? NSWidth(jobBox.frame) + 12 : 0));
        status.frame = frame;
        if (!show) [jobBar stopAnimation:nil];
    }
    if (!show) return;
    int count = job->count, index = MIN(MAX(job->index.load(), 1), MAX(count, 1));
    long long total = job->total, done = job->done;
    if (total > 0) done = MIN(done, total);
    BOOL measured = job.bytes && job->sized && total > 0;
    BOOL counted = !job.bytes && total > 0; // An archive job that knows how many entries it has.
    NSMutableString *line = [NSMutableString stringWithString:job->stop ? @"Stopping" : job.verb];
    if (job.bytes && !job->sized && !job->stop) [line setString:@"Preparing"];
    else if (count > 1) [line appendFormat:@" %d of %d", index, count];
    auto plural = [](long long number) {
        return [NSString stringWithFormat:@"%@ %@", [NSNumberFormatter localizedStringFromNumber:@(number)
            numberStyle:NSNumberFormatterDecimalStyle], number == 1 ? @"item" : @"items"];
    };
    if (measured)
        [line appendFormat:@"  ·  %@ of %@", [NSByteCountFormatter stringFromByteCount:done countStyle:NSByteCountFormatterCountStyleFile],
            [NSByteCountFormatter stringFromByteCount:total countStyle:NSByteCountFormatterCountStyleFile]];
    else if (counted) [line appendFormat:@"  ·  %lld of %@", done, plural(total)];
    else if (!job.bytes && done > 0) [line appendFormat:@"  ·  %@", plural(done)];
    if (jobs.count > 1) [line appendFormat:@"  ·  %lu waiting", (unsigned long)jobs.count - 1];
    jobText.stringValue = line;
    BOOL known = measured || counted || (!job.bytes && count > 1);
    jobBar.indeterminate = !known;
    if (known) jobBar.doubleValue = measured || counted ? (double)done / total : (double)(index - 1) / count;
    else [jobBar startAnimation:nil];
}
- (void)stopJob:(id)sender {
    Job *job = jobs.firstObject;
    if (job) job->stop = true;
    [self showJob];
}
// Quitting in the middle of a job would leave a half-written copy behind, so the job is
// stopped first and the app quits when it has cleaned up.
- (NSApplicationTerminateReply)applicationShouldTerminate:(NSApplication *)app {
    if (!jobs.count) return NSTerminateNow;
    if (!quitting) {
        NSAlert *alert = [NSAlert new];
        alert.messageText = @"Leaf is still working on files.";
        alert.informativeText = @"Quitting stops the work. Items that are finished stay. An unfinished copy is not kept.";
        [alert addButtonWithTitle:@"Keep Working"];
        [alert addButtonWithTitle:@"Stop and Quit"];
        if (window.visible ? [alert runModal] == NSAlertFirstButtonReturn : NO) return NSTerminateCancel;
        if (!jobs.count) return NSTerminateNow;
        quitting = YES;
    }
    for (Job *job in jobs) job->stop = true;
    return NSTerminateLater;
}
// Changes made here can be undone and redone, one job at a time.
- (void)note:(NSString *)name steps:(NSArray<Step *> *)steps {
    if (!steps.count) return;
    Change *change = [Change new];
    change.name = name;
    change.steps = steps;
    [past addObject:change];
    if (past.count > 50) [past removeObjectAtIndex:0];
    [future removeAllObjects];
}
- (NSString *)changeTitle:(BOOL)redo {
    Change *change = (redo ? future : past).lastObject;
    if (!change || jobs.count) return nil;
    return [NSString stringWithFormat:@"%@ %@", redo ? @"Redo" : @"Undo", change.name];
}
- (void)undoChange:(id)sender { [self replay:NO]; }
- (void)redoChange:(id)sender { [self replay:YES]; }
- (void)replay:(BOOL)redo {
    NSMutableArray<Change *> *source = redo ? future : past, *other = redo ? past : future;
    Change *change = source.lastObject;
    if (!change || jobs.count) { NSBeep(); return; }
    [source removeLastObject];
    // The last step taken is the first one reversed.
    NSArray<Step *> *steps = change.steps.reverseObjectEnumerator.allObjects;
    Job *job = [self queue:[NSString stringWithFormat:@"%@ %@", redo ? @"Redoing" : @"Undoing", change.name]
                     count:steps.count bytes:NO];
    dispatch_async(worker, ^{
        NSMutableArray<NSString *> *problems = [NSMutableArray array];
        NSArray<Step *> *left = nil;
        NSArray<Step *> *reverse = perform(steps, job, problems, &left);
        dispatch_async(dispatch_get_main_queue(), ^{
            if (reverse.count) {
                Change *back = [Change new];
                back.name = change.name;
                back.steps = reverse;
                [other addObject:back];
            }
            if (left.count) {
                Change *rest = [Change new];
                rest.name = change.name;
                rest.steps = left.reverseObjectEnumerator.allObjects;
                [source addObject:rest];
            }
            [self finish:job];
            // Select what came back into the folder on screen.
            NSString *showing = text(self->session.current().path);
            NSMutableArray<NSString *> *names = [NSMutableArray array];
            for (Step *step in reverse) {
                NSURL *now = step.from; // A reversing step starts where the item is now.
                if (step.kind != StepRestore && [now.path.stringByDeletingLastPathComponent isEqual:showing])
                    [names addObject:now.lastPathComponent];
            }
            if (names.count || self->searching) [self changed:showing select:names title:@"" problems:nil];
            else [self recheck];
            [self warn:redo ? @"Some changes could not be redone." : @"Some changes could not be undone." details:problems];
        });
    });
}
// Copy or move items into a folder in the background. Used by paste and by drops. A copy
// reports its progress in bytes and can be stopped part way. A move reports items.
- (void)transfer:(NSArray<NSURL *> *)sources to:(NSString *)here moving:(BOOL)moving {
    NSURL *folder = [NSURL fileURLWithPath:here isDirectory:YES];
    Job *job = [self queue:moving ? @"Moving" : @"Copying" count:sources.count bytes:!moving];
    dispatch_async(worker, ^{
        NSFileManager *files = [NSFileManager new];
        NSMutableArray *made = [NSMutableArray array], *problems = [NSMutableArray array];
        NSMutableArray<Step *> *reverse = [NSMutableArray array];
        NSMutableSet *emptied = [NSMutableSet set];
        NSMutableArray<NSNumber *> *lengths = [NSMutableArray array];
        if (!moving) {
            long long sum = 0;
            // A placeholder has no size until its app has filled it, so sizing waits for that too.
            for (NSURL *source in sources) {
                __block long long length = 0;
                readSettled(source, job, ^(NSURL *settled) { length = bytesIn(settled, job->stop); });
                [lengths addObject:@(length)];
                sum += length;
            }
            job->total = sum;
            job->sized = true;
        }
        long long finished = 0;
        NSString *unfinished = nil;
        for (NSUInteger i = 0; i < sources.count && !job->stop; i++) {
            NSURL *source = sources[i];
            job->index = (int)i + 1;
            long long size = moving ? 0 : lengths[i].longLongValue;
            NSString *from = source.path;
            if (moving && [from.stringByDeletingLastPathComponent isEqual:here]) continue;
            BOOL isFolder = NO;
            [files fileExistsAtPath:from isDirectory:&isFolder];
            NSString *why = nil;
            NSURL *target = nil;
            if (isFolder && leaf::inside(pathOf(here), pathOf(from)))
                why = [NSString stringWithFormat:@"“%@” cannot be placed inside itself.", from.lastPathComponent];
            else {
                target = freeURL(folder, from.lastPathComponent, isFolder, !moving);
                NSError *error = nil;
                if (!moving) {
                    __block NSString *failed = nil;
                    why = readSettled(source, job, ^(NSURL *settled) { failed = copyItem(settled, target, job); }) ?: failed;
                } else if (![files moveItemAtURL:source toURL:target error:&error]) why = error.localizedDescription;
            }
            finished += size;
            if (!moving) job->done = finished;
            if (why) {
                // Half a copy looks like a whole one, so it leaves through the Trash.
                if (!moving && target && present(target.path) &&
                    [files trashItemAtURL:target resultingItemURL:nil error:nullptr]) unfinished = from.lastPathComponent;
                if (!job->stop) [problems addObject:why];
                continue;
            }
            [made addObject:target.lastPathComponent];
            [reverse addObject:moving ? [Step kind:StepMove from:target to:source] : [Step kind:StepTrash from:target to:nil]];
            if (moving) [emptied addObject:from.stringByDeletingLastPathComponent];
        }
        BOOL stopped = job->stop;
        dispatch_async(dispatch_get_main_queue(), ^{
            [self finish:job];
            [self note:moving ? @"Move" : @"Copy" steps:reverse];
            // Reload when the visible folder gained items or lost some to a move.
            NSString *showing = text(self->session.current().path);
            if ([showing isEqual:here])
                [self changed:here select:made title:@"" problems:nil];
            else if ([emptied containsObject:showing]) [self refresh];
            else [self showCount];
            if (stopped) {
                NSMutableArray *report = [NSMutableArray arrayWithObject:[NSString stringWithFormat:@"%lu of %lu %@ %@.",
                    (unsigned long)made.count, (unsigned long)sources.count, sources.count == 1 ? @"item was" : @"items were",
                    moving ? @"moved" : @"copied"]];
                if (unfinished) [report addObject:[NSString stringWithFormat:@"The unfinished copy of “%@” is in the Trash.", unfinished]];
                [report addObjectsFromArray:problems];
                [self warn:moving ? @"The move was stopped." : @"The copy was stopped." details:report];
            } else [self warn:moving ? @"Some items could not be moved." : @"Some items could not be copied."
                      details:problems];
        });
    });
}
// Archives. The tool runs as a job, so it shows progress and can be stopped. An archive is
// written beside its first item under a free name. Each archive unpacks into a new folder of
// its own beside it, so nothing that is already there can be touched.
- (void)compressZip:(id)sender { [self compress:[self targets:sender] format:@"zip"]; }
- (void)compress7z:(id)sender { [self compress:[self targets:sender] format:@"7zip"]; }
- (void)compress:(NSArray<NSDictionary *> *)items format:(NSString *)format {
    if (!items.count) { NSBeep(); return; }
    NSArray<NSURL *> *sources = [items valueForKey:@"URL"];
    NSURL *folder = sources[0].URLByDeletingLastPathComponent;
    // One item lends the archive its name. A file gives up its extension, so the folder the
    // archive later unpacks into does not look like a file.
    NSString *stem = @"Archive";
    if (items.count == 1) {
        NSString *name = items[0][@"Name"], *bare = name.stringByDeletingPathExtension;
        stem = [items[0][@"dir"] boolValue] || !bare.length ? name : bare;
    }
    NSString *ending = [format isEqual:@"zip"] ? @"zip" : @"7z";
    Job *job = [self queue:@"Compressing" count:1 bytes:NO];
    dispatch_async(worker, ^{
        long long entries = 0;
        for (NSURL *source in sources) entries += entriesIn(source, job->stop);
        job->total = entries;
        NSURL *target = freeURL(folder, [stem stringByAppendingPathExtension:ending], NO, NO);
        // Leaf creates the file, and only if nothing has that name. The tool writes into it
        // through /dev/stdout. Asked to write to "-" it would pad the archive with zeros.
        int file = open(target.fileSystemRepresentation, O_WRONLY | O_CREAT | O_EXCL, 0644);
        NSString *why = file < 0 ? @(strerror(errno)) : nil;
        BOOL unfinished = NO;
        if (file >= 0) {
            // Names are given as ./name and stored without it, so a name cannot pass for an option.
            // Archives stay free of Mac-only extras that turn up as clutter on other systems.
            NSMutableArray<NSString *> *arguments = [@[@"-c", @"--format", format, @"--no-mac-metadata",
                @"--exclude", @".DS_Store", @"-v", @"-s", @",^\\./,,", @"-f", @"/dev/stdout"] mutableCopy];
            for (NSURL *source in sources)
                [arguments addObjectsFromArray:@[@"-C", source.URLByDeletingLastPathComponent.path,
                                                 [@"./" stringByAppendingString:source.lastPathComponent]]];
            NSFileHandle *output = [[NSFileHandle alloc] initWithFileDescriptor:file closeOnDealloc:YES];
            why = runTar(arguments, output, job);
            [output closeFile];
            // Half an archive looks like a whole one, so it leaves through the Trash.
            if (why) unfinished = [[NSFileManager new] trashItemAtURL:target resultingItemURL:nil error:nullptr];
        }
        BOOL stopped = job->stop;
        dispatch_async(dispatch_get_main_queue(), ^{
            [self finish:job];
            if (!why) [self note:@"Compress" steps:@[[Step kind:StepTrash from:target to:nil]]];
            [self changed:folder.path select:why ? nil : @[target.lastPathComponent] title:@"" problems:nil];
            NSMutableArray<NSString *> *report = [NSMutableArray array];
            if (why && !stopped) [report addObject:why];
            if (unfinished) [report addObject:@"The unfinished archive is in the Trash."];
            [self warn:stopped ? @"Compressing was stopped." : @"The archive could not be created." details:report];
        });
    });
}
- (void)extractItems:(id)sender {
    NSArray<NSURL *> *archives = [[self archivesIn:[self targets:sender]] valueForKey:@"URL"];
    if (!archives.count) { NSBeep(); return; }
    Job *job = [self queue:@"Extracting" count:archives.count bytes:NO];
    dispatch_async(worker, ^{
        NSFileManager *files = [NSFileManager new];
        NSMutableArray<NSString *> *made = [NSMutableArray array], *problems = [NSMutableArray array];
        NSMutableArray<Step *> *reverse = [NSMutableArray array];
        NSUInteger unfinished = 0;
        for (NSUInteger i = 0; i < archives.count && !job->stop; i++) {
            NSURL *archive = archives[i];
            job->index = (int)i + 1;
            NSURL *target = freeURL(archive.URLByDeletingLastPathComponent, archiveStem(archive.lastPathComponent), YES, NO);
            NSError *error = nil;
            if (![files createDirectoryAtURL:target withIntermediateDirectories:NO attributes:nil error:&error]) {
                [problems addObject:error.localizedDescription];
                continue;
            }
            // The tool refuses entries that point outside the folder it unpacks into.
            NSString *why = runTar(@[@"-x", @"-v", @"-f", archive.path, @"-C", target.path], nil, job);
            if (!why) {
                passQuarantine(archive, target);
                [made addObject:target.lastPathComponent];
                [reverse addObject:[Step kind:StepTrash from:target to:nil]];
                continue;
            }
            // Part of an archive looks like all of it, so it leaves through the Trash.
            if ([files trashItemAtURL:target resultingItemURL:nil error:nullptr]) unfinished++;
            if (!job->stop) [problems addObject:[NSString stringWithFormat:@"“%@” was not extracted. %@", archive.lastPathComponent, why]];
        }
        BOOL stopped = job->stop;
        dispatch_async(dispatch_get_main_queue(), ^{
            [self finish:job];
            [self note:@"Extract" steps:reverse];
            [self changed:archives[0].path.stringByDeletingLastPathComponent select:made title:@"" problems:nil];
            NSMutableArray<NSString *> *report = [NSMutableArray array];
            if (stopped) [report addObject:[NSString stringWithFormat:@"%lu of %lu %@ extracted.", (unsigned long)made.count,
                (unsigned long)archives.count, archives.count == 1 ? @"archive was" : @"archives were"]];
            [report addObjectsFromArray:problems];
            if (unfinished) [report addObject:unfinished == 1 ? @"The unfinished folder is in the Trash."
                                                              : @"The unfinished folders are in the Trash."];
            [self warn:stopped ? @"Extracting was stopped." : @"Some archives could not be extracted." details:report];
        });
    });
}
- (void)trashItems:(id)sender {
    NSArray<NSDictionary *> *items = [self targets:sender];
    if (!items.count) { NSBeep(); return; }
    if (![NSUserDefaults.standardUserDefaults boolForKey:@"confirmTrash"]) {
        [self trash:items];
        return;
    }
    NSAlert *alert = [NSAlert new];
    alert.messageText = items.count == 1
        ? [NSString stringWithFormat:@"Move “%@” to the Trash?", items[0][@"Name"]]
        : [NSString stringWithFormat:@"Move %lu items to the Trash?", (unsigned long)items.count];
    [alert addButtonWithTitle:@"Move to Trash"];
    [alert addButtonWithTitle:@"Cancel"];
    [alert beginSheetModalForWindow:window completionHandler:^(NSModalResponse answer) {
        if (answer == NSAlertFirstButtonReturn) [self trash:items];
    }];
}
- (void)trash:(NSArray<NSDictionary *> *)items {
    NSMutableArray *problems = [NSMutableArray array];
    NSMutableArray<Step *> *reverse = [NSMutableArray array];
    for (NSDictionary *item in items) {
        NSError *error = nil;
        NSURL *resting = nil;
        if (![NSFileManager.defaultManager trashItemAtURL:item[@"URL"] resultingItemURL:&resting error:&error])
            [problems addObject:error.localizedDescription];
        else if (resting) [reverse addObject:[Step kind:StepRestore from:resting to:item[@"URL"]]];
    }
    [self note:@"Move to Trash" steps:reverse];
    [self changed:text(session.current().path) select:nil
            title:@"Some items could not be moved to the Trash." problems:problems];
}
- (void)newFolder:(id)sender {
    NSString *here = text(session.current().path);
    NSURL *url = freeURL([NSURL fileURLWithPath:here isDirectory:YES], @"untitled folder", YES, NO);
    NSError *error = nil;
    if (![NSFileManager.defaultManager createDirectoryAtURL:url withIntermediateDirectories:NO
                                                 attributes:nil error:&error]) {
        [self warn:@"The folder could not be created." details:@[error.localizedDescription]];
        return;
    }
    [self note:@"New Folder" steps:@[[Step kind:StepTrash from:url to:nil]]];
    [self changed:here select:@[url.lastPathComponent] title:@"" problems:nil];
    [self askRename:url folder:YES];
}
- (void)renameItem:(id)sender {
    NSArray<NSDictionary *> *items = [self targets:sender];
    if (items.count != 1) { NSBeep(); return; }
    [self askRename:items[0][@"URL"] folder:[items[0][@"dir"] boolValue]];
}
- (void)askRename:(NSURL *)url folder:(BOOL)isFolder {
    NSString *old = url.lastPathComponent;
    NSAlert *alert = [NSAlert new];
    alert.messageText = [NSString stringWithFormat:@"Rename “%@”", old];
    [alert addButtonWithTitle:@"Rename"];
    [alert addButtonWithTitle:@"Cancel"];
    NSTextField *field = [[NSTextField alloc] initWithFrame:NSMakeRect(0, 0, 300, 24)];
    field.stringValue = old;
    [field setAccessibilityLabel:@"New name"];
    alert.accessoryView = field;
    alert.window.initialFirstResponder = field;
    [alert beginSheetModalForWindow:window completionHandler:^(NSModalResponse answer) {
        if (answer == NSAlertFirstButtonReturn) [self rename:url to:field.stringValue];
    }];
    // Select the name without its extension, ready to type over.
    dispatch_async(dispatch_get_main_queue(), ^{
        [alert.window makeFirstResponder:field];
        NSUInteger stem = isFolder ? old.length : old.stringByDeletingPathExtension.length;
        field.currentEditor.selectedRange = NSMakeRange(0, stem ?: old.length);
    });
}
- (void)rename:(NSURL *)url to:(NSString *)entry {
    NSString *old = url.lastPathComponent;
    NSString *name = [entry stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
    if (!name.length || [name isEqual:old]) return;
    NSString *title = [NSString stringWithFormat:@"“%@” was not renamed.", old];
    if (!leaf::validName(pathOf(name))) {
        [self warn:title details:@[@"A name cannot be “.” or “..” and cannot contain “/”."]];
        return;
    }
    NSURL *target = [url.URLByDeletingLastPathComponent URLByAppendingPathComponent:name];
    // A change of letter case names the same item on most Mac volumes.
    BOOL sameItem = [name caseInsensitiveCompare:old] == NSOrderedSame;
    if (!sameItem && present(target.path)) {
        [self warn:title details:@[[NSString stringWithFormat:@"“%@” already exists in this folder.", name]]];
        return;
    }
    NSError *error = nil;
    if (![NSFileManager.defaultManager moveItemAtURL:url toURL:target error:&error]) {
        [self warn:title details:@[error.localizedDescription]];
        return;
    }
    [self note:@"Rename" steps:@[[Step kind:StepMove from:target to:url]]];
    [self changed:url.path.stringByDeletingLastPathComponent select:@[name] title:@"" problems:nil];
}
// Properties of one item, or of the current folder when nothing is selected.
- (void)properties:(id)sender {
    NSArray<NSDictionary *> *items = [self targets:sender];
    if (items.count > 1) { NSBeep(); return; }
    NSURL *url = items.count ? items[0][@"URL"]
                             : [NSURL fileURLWithPath:text(session.current().path) isDirectory:YES];
    NSError *error = nil;
    NSDictionary *facts = [NSFileManager.defaultManager attributesOfItemAtPath:url.path error:&error];
    if (!facts) {
        [self warn:@"Properties are not available." details:@[error.localizedDescription]];
        return;
    }
    BOOL folder = [facts[NSFileType] isEqual:NSFileTypeDirectory];
    NSString *kind = nil;
    [url getResourceValue:&kind forKey:NSURLLocalizedTypeDescriptionKey error:nullptr];
    unsigned long mode = [facts[NSFilePosixPermissions] unsignedLongValue] & 0777;
    NSMutableString *access = [NSMutableString string];
    for (int bit = 8; bit >= 0; bit--)
        [access appendString:(mode >> bit) & 1 ? @[@"x", @"w", @"r"][bit % 3] : @"-"];
    [access appendFormat:@"  (%lo)", mode];
    auto when = [](NSDate *date) -> NSString * {
        return date ? [NSDateFormatter localizedStringFromDate:date dateStyle:NSDateFormatterLongStyle
                                                     timeStyle:NSDateFormatterShortStyle] : @"—";
    };
    auto amount = [](long long bytes) {
        return [NSByteCountFormatter stringFromByteCount:bytes countStyle:NSByteCountFormatterCountStyleFile];
    };
    auto count = [](unsigned long long number) {
        return [NSNumberFormatter localizedStringFromNumber:@(number) numberStyle:NSNumberFormatterDecimalStyle];
    };
    long long bytes = [facts[NSFileSize] longLongValue];
    NSString *size = folder ? @"Calculating…"
                            : [NSString stringWithFormat:@"%@  (%@ bytes)", amount(bytes), count(bytes)];
    NSArray<NSArray<NSString *> *> *rows = @[
        @[@"Kind", kind ?: @"—"], @[@"Where", url.path.stringByDeletingLastPathComponent],
        @[@"Size", size], @[@"Created", when(facts[NSFileCreationDate])],
        @[@"Modified", when(facts[NSFileModificationDate])], @[@"Permissions", access],
        @[@"Owner", facts[NSFileOwnerAccountName] ?: @"—"]];
    NSGridView *sheet = [NSGridView gridViewWithNumberOfColumns:2 rows:0];
    sheet.rowSpacing = 6;
    sheet.columnSpacing = 10;
    NSTextField *sizeLabel = nil;
    for (NSArray<NSString *> *row in rows) {
        NSTextField *key = [NSTextField labelWithString:row[0]];
        key.textColor = NSColor.secondaryLabelColor;
        NSTextField *value = [NSTextField labelWithString:row[1]];
        value.selectable = YES;
        value.lineBreakMode = NSLineBreakByTruncatingMiddle;
        value.toolTip = row[1];
        [sheet addRowWithViews:@[key, value]];
        if ([row[0] isEqual:@"Size"]) sizeLabel = value;
    }
    [sheet columnAtIndex:0].xPlacement = NSGridCellPlacementTrailing;
    [sheet columnAtIndex:1].width = 300;
    [sheet setFrameSize:sheet.fittingSize];
    NSAlert *alert = [NSAlert new];
    alert.messageText = nameOf(url.path);
    alert.icon = [NSWorkspace.sharedWorkspace iconForFile:url.path];
    alert.accessoryView = sheet;
    [alert addButtonWithTitle:@"Done"];
    auto closed = std::make_shared<std::atomic<bool>>(false);
    [alert beginSheetModalForWindow:window completionHandler:^(NSModalResponse) { closed->store(true); }];
    if (!folder) return;
    // Add up a folder in the background. Closing the sheet stops the walk.
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY,0), ^{
        long long total = 0;
        unsigned long long seen = 0;
        NSDirectoryEnumerator<NSURL *> *walk = [[NSFileManager new] enumeratorAtURL:url
            includingPropertiesForKeys:@[NSURLIsRegularFileKey, NSURLFileSizeKey] options:0
            errorHandler:^BOOL(NSURL *, NSError *) { return YES; }];
        for (NSURL *each in walk) {
            if (closed->load()) return;
            seen++;
            NSNumber *regular = nil, *length = nil;
            [each getResourceValue:&regular forKey:NSURLIsRegularFileKey error:nullptr];
            if (regular.boolValue && [each getResourceValue:&length forKey:NSURLFileSizeKey error:nullptr])
                total += length.longLongValue;
        }
        dispatch_async(dispatch_get_main_queue(), ^{
            sizeLabel.stringValue = [NSString stringWithFormat:@"%@ in %@ %@", amount(total), count(seen),
                                                               seen == 1 ? @"item" : @"items"];
            sizeLabel.toolTip = sizeLabel.stringValue;
        });
    });
}
- (void)openSelection:(id)sender {
    NSIndexSet *rows = [self chosen];
    [self openRow:rows.count ? rows.lastIndex : -1 inTab:NO];
}
// Quick Look previews the selection. Space or ⌘Y opens and closes the panel. The panel finds
// this object through the responder chain.
- (void)quickLook:(id)sender {
    if (QLPreviewPanel.sharedPreviewPanelExists && QLPreviewPanel.sharedPreviewPanel.isVisible) {
        [QLPreviewPanel.sharedPreviewPanel orderOut:nil];
        return;
    }
    NSArray<NSDictionary *> *items = [self targets:sender];
    if (!items.count) { NSBeep(); return; }
    // An item chosen from the right-click menu may not be selected yet.
    if ([sender isKindOfClass:NSMenuItem.class] && [[sender representedObject] isKindOfClass:NSArray.class]) {
        NSIndexSet *rows = [visible indexesOfObjectsPassingTest:^BOOL(NSDictionary *row, NSUInteger, BOOL *) {
            return [items containsObject:row];
        }];
        if (!rows.count) { NSBeep(); return; }
        if (![rows isEqualToIndexSet:[self chosen]]) [self pick:rows];
    }
    [window makeFirstResponder:[self focus]];
    [QLPreviewPanel.sharedPreviewPanel makeKeyAndOrderFront:nil];
}
- (BOOL)acceptsPreviewPanelControl:(QLPreviewPanel *)panel { return YES; }
- (void)beginPreviewPanelControl:(QLPreviewPanel *)panel {
    panel.dataSource = self;
    panel.delegate = self;
}
- (void)endPreviewPanelControl:(QLPreviewPanel *)panel {}
- (NSInteger)numberOfPreviewItemsInPreviewPanel:(QLPreviewPanel *)panel { return [self targets:nil].count; }
- (id<QLPreviewItem>)previewPanel:(QLPreviewPanel *)panel previewItemAtIndex:(NSInteger)i {
    NSArray<NSDictionary *> *items = [self targets:nil];
    return i >= 0 && (NSUInteger)i < items.count ? items[i][@"URL"] : nil;
}
// The arrows keep moving through the items while the panel has the keyboard. In the icon view
// Left and Right move too, unless the panel needs them to step through several previews.
- (BOOL)previewPanel:(QLPreviewPanel *)panel handleEvent:(NSEvent *)event {
    if (event.type != NSEventTypeKeyDown) return NO;
    BOOL upDown = event.keyCode == 125 || event.keyCode == 126;
    BOOL sideways = (event.keyCode == 123 || event.keyCode == 124) && icons && [self chosen].count < 2;
    if (!upDown && !sideways) return NO;
    [[self focus] keyDown:event];
    return YES;
}
// The panel grows out of the item's icon.
- (NSRect)previewPanel:(QLPreviewPanel *)panel sourceFrameOnScreenForPreviewItem:(id<QLPreviewItem>)item {
    NSUInteger row = [visible indexOfObjectPassingTest:^BOOL(NSDictionary *each, NSUInteger, BOOL *) {
        return [each[@"URL"] isEqual:item];
    }];
    if (row == NSNotFound) return NSZeroRect;
    NSView *icon = nil;
    if (icons) icon = ((IconCell *)[grid itemAtIndexPath:[NSIndexPath indexPathForItem:row inSection:0]].view).picture;
    else if (NSIntersectsRect([table rectOfRow:row], table.visibleRect))
        icon = ((NSTableCellView *)[table viewAtColumn:0 row:row makeIfNecessary:NO]).imageView;
    return icon ? [window convertRectToScreen:[icon convertRect:icon.bounds toView:nil]] : NSZeroRect;
}
- (void)showLooks {
    if (QLPreviewPanel.sharedPreviewPanelExists && QLPreviewPanel.sharedPreviewPanel.isVisible)
        [QLPreviewPanel.sharedPreviewPanel reloadData];
    [self showPane];
    if (loaded) [self showCount]; // The status bar counts the selection. A folder still loading says so.
}
// A reload clears and restores the selection, so the Quick Look panel and the preview pane are
// told once the view has settled.
- (void)selectionChanged {
    [NSObject cancelPreviousPerformRequestsWithTarget:self selector:@selector(showLooks) object:nil];
    [self performSelector:@selector(showLooks) withObject:nil afterDelay:0 inModes:@[NSRunLoopCommonModes]];
}
- (void)tableViewSelectionDidChange:(NSNotification *)note { [self selectionChanged]; }
// The preview pane describes the selection: one item in full, several in sum, and the folder
// on screen when nothing is selected. Nothing here reads a file on the main thread.
- (void)showPane {
    if (pane.hidden) return;
    NSUInteger run = ++paneRun;
    if (paneAsking) [QLThumbnailGenerator.sharedGenerator cancelRequest:paneAsking];
    paneAsking = nil;
    NSArray<NSDictionary *> *items = [self targets:nil];
    paneFacts = [NSMutableArray array];
    CGFloat side = pane.side;
    NSString *name = nil;
    NSDictionary *pictured = nil; // The one file whose own picture is wanted.
    NSImage *image = symbol(@"folder.fill", @"Folder", side * 0.55);
    NSColor *tint = accentColor();
    if (items.count == 1) {
        NSDictionary *item = items[0];
        NSURL *url = item[@"URL"];
        BOOL dir = [item[@"dir"] boolValue];
        UTType *type = [UTType typeWithIdentifier:item[@"type"]];
        name = item[@"Name"];
        [paneFacts addObject:@[@"Kind", dir ? @"Folder" : type.localizedDescription ?: @"Document"]];
        NSString *size = [self sizeText:item];
        if (![size isEqual:@"—"]) [paneFacts addObject:@[@"Size", size]];
        [paneFacts addObject:@[@"Modified", item[@"Modified"]]];
        if (item[@"Where"]) [paneFacts addObject:@[@"Where", item[@"Where"]]];
        if (!dir) {
            image = fileIcon(item);
            tint = nil;
            if (![item[@"own"] boolValue]) pictured = item;
        }
        // The rest takes a look at the file itself.
        BOOL drawn = [type conformsToType:UTTypeImage];
        dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
            NSDate *born = nil;
            [url getResourceValue:&born forKey:NSURLCreationDateKey error:nullptr];
            NSString *kind = nil, *pixels = nil;
            [url getResourceValue:&kind forKey:NSURLLocalizedTypeDescriptionKey error:nullptr];
            CGImageSourceRef source = drawn ? CGImageSourceCreateWithURL((__bridge CFURLRef)url, NULL) : NULL;
            if (source) {
                NSDictionary *about = CFBridgingRelease(CGImageSourceCopyPropertiesAtIndex(source, 0, NULL));
                NSNumber *wide = numeric(about[(__bridge NSString *)kCGImagePropertyPixelWidth]);
                NSNumber *tall = numeric(about[(__bridge NSString *)kCGImagePropertyPixelHeight]);
                if (wide && tall) pixels = [NSString stringWithFormat:@"%@ × %@", wide, tall];
                CFRelease(source);
            }
            dispatch_async(dispatch_get_main_queue(), ^{
                if (run != self->paneRun) return;
                if ([kind isKindOfClass:NSString.class] && kind.length) self->paneFacts[0] = @[@"Kind", kind];
                if ([born isKindOfClass:NSDate.class])
                    [self->paneFacts addObject:@[@"Created", [NSDateFormatter localizedStringFromDate:born
                        dateStyle:NSDateFormatterMediumStyle timeStyle:NSDateFormatterShortStyle]]];
                if (pixels) [self->paneFacts insertObject:@[@"Dimensions", pixels] atIndex:1];
                [self->pane show:name facts:self->paneFacts];
            });
        });
    } else if (items.count > 1) {
        name = [NSString stringWithFormat:@"%lu items", (unsigned long)items.count];
        NSString *weight = [self weightOf:items];
        if (weight) [paneFacts addObject:@[@"Size", weight]];
        image = symbol(@"square.on.square", @"Several items", side * 0.5);
        tint = NSColor.secondaryLabelColor;
    } else {
        name = nameOf(text(session.current().path));
        [paneFacts addObject:@[@"Kind", @"Folder"]];
        if (loaded) [paneFacts addObject:@[@"Contains", [NSString stringWithFormat:@"%lu %@", (unsigned long)all.count,
                                                         all.count == 1 ? @"item" : @"items"]]];
    }
    pane.picture.image = image;
    pane.picture.contentTintColor = tint;
    [pane show:name facts:paneFacts];
    // Asked last. A picture made before arrives at once and must not be replaced by the icon.
    if (pictured)
        paneAsking = picture(pictured, side, window.backingScaleFactor, ^(NSImage *made) {
            if (run == self->paneRun) self->pane.picture.image = made;
        });
}
// A double-click in the list. The icon view reports its own.
- (void)doubleClick:(id)sender {
    NSEvent *event = NSApp.currentEvent;
    if (table.clickedRow >= 0) {
        [self openRow:table.clickedRow inTab:(event.modifierFlags & NSEventModifierFlagCommand) != 0];
        return;
    }
    // A double-click on the empty area below the rows goes up one folder. The header floats over
    // the top of the visible area, so test against the table itself.
    if ([NSUserDefaults.standardUserDefaults boolForKey:@"emptyGoesUp"] &&
        NSPointInRect([table convertPoint:event.locationInWindow fromView:nil], table.bounds))
        [self up:nil];
}
- (void)reveal:(id)sender {
    NSArray *urls = [[self targets:sender] valueForKey:@"URL"];
    if (!urls.count) urls = @[[NSURL fileURLWithPath:text(session.current().path) isDirectory:YES]];
    [NSWorkspace.sharedWorkspace activateFileViewerSelectingURLs:urls];
}
- (void)choose:(id)sender {
    NSOpenPanel *panel = [NSOpenPanel openPanel];
    panel.canChooseDirectories = YES;
    panel.canChooseFiles = NO;
    panel.allowsMultipleSelection = YES;
    panel.canCreateDirectories = NO;
    [panel beginSheetModalForWindow:window completionHandler:^(NSModalResponse result) {
        if (result != NSModalResponseOK) return;
        for (NSURL *url in panel.URLs) self->session.open(pathOf(url.path));
        [self refresh];
    }];
}
- (void)editPath:(id)sender { [location selectText:nil]; }
- (void)find:(id)sender { [filter selectText:nil]; }
- (void)submit:(id)sender {
    NSString *p = location.stringValue.stringByExpandingTildeInPath;
    if (!p.length) { location.stringValue = text(session.current().path); return; }
    if (!p.isAbsolutePath) p = [text(session.current().path) stringByAppendingPathComponent:p];
    [self navigate:[NSURL fileURLWithPath:p isDirectory:YES].URLByStandardizingPath.path newTab:NO];
}
- (void)back:(id)sender { if (session.current().step(false)) [self refresh]; }
- (void)forward:(id)sender { if (session.current().step(true)) [self refresh]; }
- (void)up:(id)sender {
    [self navigate:text(session.current().path).stringByDeletingLastPathComponent newTab:NO];
}
- (void)reload:(id)sender { [self refresh]; }
- (void)flip:(NSString *)key {
    NSUserDefaults *prefs = NSUserDefaults.standardUserDefaults;
    [prefs setBool:![prefs boolForKey:key] forKey:key];
    [self applySettings];
}
- (void)hidden:(id)sender { [self flip:@"hidden"]; }
- (void)bookmarksBar:(id)sender { [self flip:@"bookmarksBar"]; }
- (void)previewPane:(id)sender { [self flip:@"previewPane"]; }
- (void)folderSizes:(id)sender { [self flip:@"folderSizes"]; }
// The View menu. An entry's tag is the view it shows, or the step it takes in icon size.
- (void)showAs:(NSMenuItem *)sender {
    [NSUserDefaults.standardUserDefaults setInteger:sender.tag forKey:@"view"];
    [self applySettings];
}
- (void)resizeIcons:(NSMenuItem *)sender {
    NSUserDefaults *prefs = NSUserDefaults.standardUserDefaults;
    [prefs setInteger:MAX(0, MIN(3, [prefs integerForKey:@"iconSize"] + sender.tag)) forKey:@"iconSize"];
    [self applySettings];
}
- (BOOL)validateMenuItem:(NSMenuItem *)item {
    NSUserDefaults *prefs = NSUserDefaults.standardUserDefaults;
    SEL action = item.action;
    if (action == @selector(hidden:)) item.state = [prefs boolForKey:@"hidden"];
    if (action == @selector(bookmarksBar:)) item.state = [prefs boolForKey:@"bookmarksBar"];
    if (action == @selector(previewPane:)) item.state = [prefs boolForKey:@"previewPane"];
    if (action == @selector(folderSizes:)) item.state = [prefs boolForKey:@"folderSizes"];
    if (action == @selector(showAs:)) item.state = item.tag == (icons ? 1 : 0);
    if (action == @selector(sortFromMenu:)) item.state = [item.representedObject isEqual:sortKey];
    if (action == @selector(resizeIcons:)) {
        NSInteger next = [prefs integerForKey:@"iconSize"] + item.tag;
        return icons && next >= 0 && next <= 3;
    }
    if (action == @selector(compressZip:) || action == @selector(compress7z:)) return [self targets:nil].count > 0;
    if (action == @selector(extractItems:)) {
        NSArray<NSDictionary *> *items = [self targets:nil];
        return items.count > 0 && [self archivesIn:items].count == items.count;
    }
    if (action == @selector(quickLook:))
        return [self targets:nil].count > 0 ||
               (QLPreviewPanel.sharedPreviewPanelExists && QLPreviewPanel.sharedPreviewPanel.isVisible);
    return YES;
}
- (void)newTab:(id)sender {
    BOOL here = [NSUserDefaults.standardUserDefaults integerForKey:@"newTab"] == 1;
    [self navigate:here ? text(session.current().path) : NSHomeDirectory() newTab:YES];
}

// Settings live in the same preferences as the session. Every change applies at once.
// The pane keeps the width it was given while the window has room for it. In a narrow window
// it gives way to the listing, down to its smallest width.
- (CGFloat)paneWidth {
    return round(MAX(kPaneMin, MIN(paneWide, NSWidth(window.contentView.bounds) - kListMin - 1)));
}
// The listing and the preview pane share the width of the window.
- (void)placePane {
    NSUserDefaults *prefs = NSUserDefaults.standardUserDefaults;
    BOOL bar = [prefs boolForKey:@"bookmarksBar"], side = [prefs boolForKey:@"previewPane"];
    NSRect bounds = window.contentView.bounds;
    CGFloat edge = NSHeight(bounds) - topInset - (bar ? 124 : 86) - 1;
    CGFloat wide = side ? [self paneWidth] : 0, width = NSWidth(bounds) - (side ? wide + 1 : 0);
    NSRect body = NSMakeRect(0, 31, width, edge - 31);
    if (!NSEqualRects(list.frame, body)) list.frame = body;
    if (!NSEqualRects(gridBox.frame, body)) gridBox.frame = body;
    // The edge reaches two points over the listing and five into the pane.
    paneEdge.frame = NSMakeRect(width - 2, 31, 8, edge - 31);
    pane.frame = NSMakeRect(width + 1, 31, wide, edge - 31);
    pane.hidden = paneEdge.hidden = !side;
}
- (void)dragPane:(CGFloat)width done:(BOOL)done {
    paneWide = MAX(kPaneMin, MIN(width, NSWidth(window.contentView.bounds) - kListMin - 1));
    [self placePane];
    if (!done) return;
    [NSUserDefaults.standardUserDefaults setDouble:paneWide forKey:@"paneWidth"];
    [self showPane]; // The picture is made again for its new size.
}
- (void)applySettings {
    NSUserDefaults *prefs = NSUserDefaults.standardUserDefaults;
    NSInteger look = [prefs integerForKey:@"appearance"];
    NSApp.appearance = look == 1 ? [NSAppearance appearanceNamed:NSAppearanceNameAqua]
                     : look == 2 ? [NSAppearance appearanceNamed:NSAppearanceNameDarkAqua] : nil;
    NSArray<NSColor *> *accents = @[NSColor.systemBlueColor, NSColor.systemGreenColor, NSColor.systemOrangeColor,
                                    NSColor.systemPurpleColor, NSColor.systemPinkColor, NSColor.systemGrayColor];
    NSInteger accent = [prefs integerForKey:@"accent"];
    chosenAccent = accent >= 1 && accent <= (NSInteger)accents.count ? accents[accent - 1] : nil;
    // The list and the icon view share one place. Whichever shows takes over the selection.
    BOOL nowIcons = [prefs integerForKey:@"view"] == 1;
    NSIndexSet *kept = nowIcons != icons ? [self chosen] : nil;
    BOOL focused = window.firstResponder == [self focus];
    icons = nowIcons;
    static const CGFloat sides[] = {48, 72, 108, 160};
    iconSide = sides[MAX(0, MIN(3, [prefs integerForKey:@"iconSize"]))];
    NSSize cell = NSMakeSize(MAX(iconSide + 24, 100), iconSide + 54);
    NSCollectionViewFlowLayout *flow = (NSCollectionViewFlowLayout *)grid.collectionViewLayout;
    if (!NSEqualSizes(flow.itemSize, cell)) flow.itemSize = cell;
    // The bookmarks bar gives its row to the list when hidden. The preview pane takes its width
    // from the list, so the window must be wide enough for both.
    BOOL bar = [prefs boolForKey:@"bookmarksBar"], side = [prefs boolForKey:@"previewPane"];
    window.contentMinSize = NSMakeSize(side ? kListMin + 1 + kPaneMin : 680, 420);
    CGFloat narrow = window.contentMinSize.width - NSWidth(window.contentView.bounds);
    if (narrow > 0) {
        NSRect frame = window.frame;
        frame.size.width += narrow;
        [window setFrame:frame display:YES];
    }
    NSRect bounds = window.contentView.bounds;
    favorites.hidden = !bar;
    listRule.frame = NSMakeRect(0, NSHeight(bounds) - topInset - (bar ? 124 : 86) - 1, NSWidth(bounds), 1);
    list.hidden = icons;
    gridBox.hidden = !icons;
    [self placePane];
    if (kept) {
        [self reloadList];
        if (kept.count) {
            [self pick:kept];
            [self scrollTo:kept.firstIndex];
        }
        if (focused) [window makeFirstResponder:[self focus]];
    }
    for (NSControl *control in settings.contentView.subviews.firstObject.subviews) {
        if ([control isKindOfClass:NSPopUpButton.class])
            [(NSPopUpButton *)control selectItemAtIndex:[prefs integerForKey:control.identifier]];
        else if ([control isKindOfClass:NSButton.class])
            [(NSButton *)control setState:[prefs boolForKey:control.identifier]];
    }
    // Folder sizes start for the folder on screen as soon as they are wanted.
    if (folderSizes != [prefs boolForKey:@"folderSizes"]) {
        folderSizes = !folderSizes;
        if (folderSizes) [self measure:all onlyNew:NO];
        else [self stopMeasuring];
        if ([sortKey isEqual:@"Size"] && all.count) {
            all = sortRows(all, sortKey, sortUp, [self weights]);
            [self filterRowsKeeping:YES];
        }
    }
    BOOL reload = showHidden != [prefs boolForKey:@"hidden"];
    showHidden = [prefs boolForKey:@"hidden"];
    if (reload) [self refresh];
    else if (all) {
        [self drawStrips];
        [self redrawRows];
        [self selectionChanged];
    }
}
- (void)changeSetting:(NSControl *)sender {
    NSUserDefaults *prefs = NSUserDefaults.standardUserDefaults;
    if ([sender isKindOfClass:NSPopUpButton.class])
        [prefs setInteger:[(NSPopUpButton *)sender indexOfSelectedItem] forKey:sender.identifier];
    else [prefs setBool:[(NSButton *)sender state] == NSControlStateValueOn forKey:sender.identifier];
    [self applySettings];
}
- (void)showSettings:(id)sender {
    if (!settings) {
        settings = [[NSWindow alloc] initWithContentRect:NSMakeRect(0, 0, 440, 300)
            styleMask:NSWindowStyleMaskTitled | NSWindowStyleMaskClosable
            backing:NSBackingStoreBuffered defer:NO];
        [settings setReleasedWhenClosed:NO];
        settings.title = @"Leaf Settings";
        NSGridView *form = [NSGridView gridViewWithNumberOfColumns:2 rows:0];
        form.rowSpacing = 10;
        form.columnSpacing = 10;
        auto choice = [&](NSString *label, NSString *key, NSArray<NSString *> *options) {
            NSPopUpButton *menu = [[NSPopUpButton alloc] initWithFrame:NSZeroRect pullsDown:NO];
            [menu addItemsWithTitles:options];
            menu.identifier = key;
            menu.target = self;
            menu.action = @selector(changeSetting:);
            [menu setAccessibilityLabel:label];
            [form addRowWithViews:@[[NSTextField labelWithString:[label stringByAppendingString:@":"]], menu]];
        };
        auto toggle = [&](NSString *label, NSString *key) {
            NSButton *box = [NSButton checkboxWithTitle:label target:self action:@selector(changeSetting:)];
            box.identifier = key;
            [form addRowWithViews:@[NSGridCell.emptyContentView, box]];
        };
        choice(@"Appearance", @"appearance", @[@"Match System", @"Light", @"Dark"]);
        choice(@"Accent color", @"accent", @[@"Match System", @"Blue", @"Green", @"Orange", @"Purple", @"Pink", @"Graphite"]);
        choice(@"New tabs open", @"newTab", @[@"Home folder", @"Current folder"]);
        choice(@"Show items as", @"view", @[@"List", @"Icons"]);
        toggle(@"Show preview pane", @"previewPane");
        toggle(@"Show folder sizes", @"folderSizes");
        toggle(@"Show bookmarks bar", @"bookmarksBar");
        toggle(@"Show hidden files", @"hidden");
        toggle(@"Double-click empty space to go up", @"emptyGoesUp");
        toggle(@"Ask before moving items to the Trash", @"confirmTrash");
        [form columnAtIndex:0].xPlacement = NSGridCellPlacementTrailing;
        form.rowAlignment = NSGridRowAlignmentFirstBaseline;
        NSSize fit = form.fittingSize;
        [settings setContentSize:NSMakeSize(fit.width + 60, fit.height + 44)];
        form.frame = NSMakeRect(30, 22, fit.width, fit.height);
        [settings.contentView addSubview:form];
        [settings center];
        [self applySettings];
    }
    [settings makeKeyAndOrderFront:nil];
}
- (void)duplicate:(id)sender { if (session.duplicate(session.active())) [self refresh]; }
- (void)duplicateTab:(NSMenuItem *)sender { if (session.duplicate(sender.tag)) [self refresh]; }
- (void)selectTab:(NSView *)sender { if (session.select(sender.tag)) [self refresh]; }
- (void)moveTab:(TabView *)sender {
    if (session.move(sender.tag, sender.destination)) session.select(sender.destination);
    [self refresh];
}
- (void)next:(id)sender {
    session.select((session.active()+1) % session.tabs().size());
    [self refresh];
}
- (void)previous:(id)sender {
    size_t n = session.tabs().size();
    session.select((session.active()+n-1) % n);
    [self refresh];
}
- (void)closeIndex:(size_t)i {
    if (session.close(i)) [self refresh];
    else if (session.tabs().size() == 1) [window performClose:nil];
}
- (void)closeCurrent:(id)sender { [self closeIndex:session.active()]; }
- (void)closeTab:(id)sender { [self closeIndex:[(NSView *)sender tag]]; }
- (void)reopen:(id)sender { if (session.reopen()) [self refresh]; else NSBeep(); }
- (void)bookmark:(id)sender {
    session.toggle(session.current().path);
    [self drawStrips];
    [self save];
}
- (void)removeMark:(NSMenuItem *)sender {
    if ((size_t)sender.tag >= session.bookmarks().size()) return;
    session.toggle(session.bookmarks()[sender.tag]);
    [self drawStrips];
    [self save];
}
- (void)moveMark:(LeafButton *)sender {
    session.moveBookmark(sender.tag, sender.destination);
    [self drawStrips];
    [self save];
}
- (void)visit:(NSButton *)sender {
    if ((size_t)sender.tag < session.bookmarks().size())
        [self navigate:text(session.bookmarks()[sender.tag])
                newTab:(NSApp.currentEvent.modifierFlags & NSEventModifierFlagCommand) != 0];
}
- (void)visitInTab:(id)sender {
    size_t i = [(NSControl *)sender tag];
    if (i < session.bookmarks().size()) [self navigate:text(session.bookmarks()[i]) newTab:YES];
}

// Explicit Finder service. Only accept folder URLs, never launch supplied files.
- (void)openInLeaf:(NSPasteboard *)board userData:(NSString *)data error:(NSString **)error {
    NSArray *urls = [board readObjectsForClasses:@[NSURL.class]
        options:@{NSPasteboardURLReadingFileURLsOnlyKey:@YES}];
    BOOL added = NO;
    for (NSURL *url in urls) {
        BOOL dir = NO;
        if (url.isFileURL && [NSFileManager.defaultManager fileExistsAtPath:url.path isDirectory:&dir] && dir) {
            session.open(pathOf(url.path));
            added = YES;
        }
    }
    if (!added) {
        if (error) *error = @"Select one or more available folders in Finder.";
        return;
    }
    [self refresh];
    [window makeKeyAndOrderFront:nil];
    [NSApp activateIgnoringOtherApps:YES];
}
@end

int main() {
    @autoreleasepool {
        NSApplication *app = NSApplication.sharedApplication;
        [app setActivationPolicy:NSApplicationActivationPolicyRegular];
        __attribute__((objc_precise_lifetime)) Leaf *delegate = [Leaf new];
        app.delegate = delegate;
        [app run];
    }
    return 0;
}
