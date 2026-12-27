// Leaf for macOS. AppKit owns all UI and file access. Session owns navigation.
#import <Cocoa/Cocoa.h>
#import <Quartz/Quartz.h>
#import <UniformTypeIdentifiers/UniformTypeIdentifiers.h>
#include "../Core/Session.hpp"
#include "../Core/Names.hpp"
#include <atomic>
#include <copyfile.h>
#include <sys/stat.h>
#include <memory>

static const CGFloat kTabWidth = 184, kTabMinWidth = 128, kTabGap = 4, kTabHeight = 32;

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

// Order a listing. Folders stay first. Within each group the chosen column decides and the
// name settles ties. Folders have no size, so under Size they keep their name order.
static NSArray<NSDictionary *> *sortRows(NSArray<NSDictionary *> *rows, NSString *key, BOOL up) {
    return [rows sortedArrayUsingComparator:^NSComparisonResult(NSDictionary *a, NSDictionary *b) {
        BOOL folder = [a[@"dir"] boolValue];
        if (folder != [b[@"dir"] boolValue]) return folder ? NSOrderedAscending : NSOrderedDescending;
        NSComparisonResult byName = [a[@"Name"] localizedStandardCompare:b[@"Name"]];
        NSComparisonResult order = byName;
        if ([key isEqual:@"Modified"]) order = [a[@"when"] compare:b[@"when"]];
        else if ([key isEqual:@"Size"]) order = folder ? NSOrderedSame : [a[@"bytes"] compare:b[@"bytes"]];
        if (order == NSOrderedSame) return byName;
        return up ? order : (NSComparisonResult)-order;
    }];
}

// A column header. The sorted column shows an arrow. 1 points up for ascending.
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
    std::atomic<long long> total, done; // Bytes when `bytes` is set and `sized` is true.
    std::atomic<int> index, count;      // The item in hand and how many there are.
    std::atomic<bool> stop, sized;
}
@property (copy) NSString *verb;
@property BOOL bytes;
@property NSTimeInterval began;
@end
@implementation Job
@end

// The bytes a copy of this item has to write, for the progress bar.
static long long bytesIn(NSURL *url, Job *job) {
    NSArray *keys = @[NSURLIsRegularFileKey, NSURLFileSizeKey];
    NSDictionary *own = [url resourceValuesForKeys:@[NSURLIsRegularFileKey, NSURLFileSizeKey, NSURLIsDirectoryKey,
                                                     NSURLIsSymbolicLinkKey] error:nullptr];
    if (numeric(own[NSURLIsRegularFileKey]).boolValue) return numeric(own[NSURLFileSizeKey]).longLongValue;
    if (!numeric(own[NSURLIsDirectoryKey]).boolValue || numeric(own[NSURLIsSymbolicLinkKey]).boolValue) return 0;
    long long sum = 0;
    for (NSURL *each in [NSFileManager.defaultManager enumeratorAtURL:url includingPropertiesForKeys:keys
                                                              options:(NSDirectoryEnumerationOptions)0 errorHandler:nil]) {
        if (job->stop) break;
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

// Reads one folder into unsorted rows. Runs off the main thread.
static NSArray<NSDictionary *> *listFolder(NSString *p, BOOL hidden, NSError **error) {
    NSDirectoryEnumerationOptions opts = hidden ? (NSDirectoryEnumerationOptions)0 :
                                                  NSDirectoryEnumerationSkipsHiddenFiles;
    NSArray *keys = @[NSURLIsDirectoryKey, NSURLIsPackageKey, NSURLFileSizeKey,
                      NSURLContentModificationDateKey, NSURLIsSymbolicLinkKey, NSURLContentTypeKey];
    NSURL *folder = [NSURL fileURLWithPath:p isDirectory:YES];
    NSArray *items = [NSFileManager.defaultManager contentsOfDirectoryAtURL:folder
              includingPropertiesForKeys:keys options:opts error:error];
    NSMutableArray *rows = [NSMutableArray arrayWithCapacity:items.count];
    for (NSURL *url in items) {
        @autoreleasepool {
            NSDictionary *props = [url resourceValuesForKeys:keys error:nullptr];
            BOOL directory = numeric(props[NSURLIsDirectoryKey]).boolValue && !numeric(props[NSURLIsPackageKey]).boolValue;
            if (numeric(props[NSURLIsSymbolicLinkKey]).boolValue) {
                BOOL isDir = NO;
                [NSFileManager.defaultManager fileExistsAtPath:url.path isDirectory:&isDir];
                directory = isDir && ![NSWorkspace.sharedWorkspace isFilePackageAtPath:url.path];
            }
            NSDate *date = props[NSURLContentModificationDateKey];
            if (![date isKindOfClass:NSDate.class]) date = nil;
            NSNumber *bytes = numeric(props[NSURLFileSizeKey]);
            UTType *type = props[NSURLContentTypeKey];
            if (![type isKindOfClass:UTType.class]) type = nil;
            [rows addObject:@{@"URL":url, @"Name":url.lastPathComponent, @"dir":@(directory),
                @"type":type.identifier ?: @"", @"own":@(numeric(props[NSURLIsPackageKey]).boolValue),
                @"when":date ?: NSDate.distantPast, @"bytes":bytes ?: @0,
                @"Modified":date ? [NSDateFormatter localizedStringFromDate:date
                             dateStyle:NSDateFormatterMediumStyle timeStyle:NSDateFormatterShortStyle] : @"—",
                @"Size":directory || !bytes ? @"—" : [NSByteCountFormatter stringFromByteCount:bytes.longLongValue
                                                                               countStyle:NSByteCountFormatterCountStyleFile]}];
        }
    }
    return rows;
}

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

// The controller decides what a drop of files into a folder does.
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

// The list forwards Undo and Redo here while it has focus.
@protocol ChangeHistory
- (NSString *)changeTitle:(BOOL)redo; // Nil when there is nothing to undo or redo.
- (void)undoChange:(id)sender;
- (void)redoChange:(id)sender;
@end

@interface FileTable : NSTableView
@property (copy) void (^middleClick)(NSInteger);
@end
@implementation FileTable {
    NSTimeInterval typed; // When the last letter of a typed name arrived.
}
- (void)otherMouseDown:(NSEvent *)event {
    NSInteger row = [self rowAtPoint:[self convertPoint:event.locationInWindow fromView:nil]];
    if (event.buttonNumber == 2 && row >= 0 && self.middleClick) self.middleClick(row);
    else [super otherMouseDown:event];
}
// Edit menu commands reach the list when it has focus. Text fields keep their own.
- (void)cut:(id)sender { [NSApp sendAction:@selector(cutItems:) to:self.target from:sender]; }
- (void)copy:(id)sender { [NSApp sendAction:@selector(copyItems:) to:self.target from:sender]; }
- (void)paste:(id)sender { [NSApp sendAction:@selector(pasteItems:) to:self.target from:sender]; }
- (void)delete:(id)sender { [NSApp sendAction:@selector(trashItems:) to:self.target from:sender]; }
- (void)undo:(id)sender { [(id<ChangeHistory>)self.target undoChange:sender]; }
- (void)redo:(id)sender { [(id<ChangeHistory>)self.target redoChange:sender]; }
- (BOOL)validateUserInterfaceItem:(id<NSValidatedUserInterfaceItem>)item {
    SEL action = item.action;
    if (action == @selector(undo:) || action == @selector(redo:)) {
        BOOL redo = action == @selector(redo:);
        NSString *title = [(id<ChangeHistory>)self.target changeTitle:redo];
        if ([(id)item isKindOfClass:NSMenuItem.class]) [(NSMenuItem *)item setTitle:title ?: (redo ? @"Redo" : @"Undo")];
        return title != nil;
    }
    if (action == @selector(cut:) || action == @selector(copy:) || action == @selector(delete:))
        return self.selectedRow >= 0;
    if (action == @selector(paste:)) return holdsFiles(clipboard());
    return [super validateUserInterfaceItem:item];
}
- (void)keyDown:(NSEvent *)event {
    NSEventModifierFlags held = event.modifierFlags & NSEventModifierFlagDeviceIndependentFlagsMask &
        (NSEventModifierFlagCommand | NSEventModifierFlagOption | NSEventModifierFlagControl);
    if ((event.keyCode == 36 || event.keyCode == 76) && self.selectedRow >= 0)
        [NSApp sendAction:@selector(openSelection:) to:self.target from:self];
    // Backspace alone goes back, as in a browser. With Command it is Move to Trash.
    else if (event.keyCode == 51 && !held) [NSApp sendAction:@selector(back:) to:self.target from:self];
    // Space opens Quick Look, unless it is part of a name being typed.
    else if (event.keyCode == 49 && !held && event.timestamp - typed > 1)
        [NSApp sendAction:@selector(quickLook:) to:self.target from:self];
    else {
        unichar key = event.characters.length ? [event.characters characterAtIndex:0] : 0;
        if (!held && key >= ' ' && key != 0x7f && (key < 0xF700 || key > 0xF8FF)) typed = event.timestamp;
        [super keyDown:event];
    }
}
@end

@interface Leaf : NSObject <NSApplicationDelegate, NSTableViewDataSource, NSTableViewDelegate,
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
- (void)makeMenus {
    NSEventModifierFlags shifted = NSEventModifierFlagCommand | NSEventModifierFlagShift;
    NSApp.mainMenu = [NSMenu new];
    NSMenu *app = [self menu:@"Leaf"];
    command(app, @"About Leaf", NSApp, @selector(orderFrontStandardAboutPanel:), @"");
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
    command(view, @"Show Bookmarks Bar", self, @selector(bookmarksBar:), @"b").keyEquivalentModifierMask = shifted;
    command(view, @"Show Hidden Files", self, @selector(hidden:), @".").keyEquivalentModifierMask = shifted;
    NSMenu *go = [self menu:@"Go"];
    command(go, @"Back", self, @selector(back:), @"[");
    command(go, @"Forward", self, @selector(forward:), @"]");
    command(go, @"Enclosing Folder", self, @selector(up:), @"\uF700");
    command(go, @"Edit Location", self, @selector(editPath:), @"l");
    command(go, @"Filter Folder", self, @selector(find:), @"f");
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
    for (NSString *key in @[@"Name", @"Modified", @"Size"]) {
        NSTableColumn *column = [[NSTableColumn alloc] initWithIdentifier:key];
        column.headerCell = [[HeaderCell alloc] initTextCell:key];
        column.minWidth = 90;
        column.width = [key isEqual:@"Name"] ? W - 379 : ([key isEqual:@"Size"] ? 133 : 246);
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
    [prefs registerDefaults:@{@"bookmarksBar":@YES, @"emptyGoesUp":@YES}];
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
    [window makeFirstResponder:table];
    all = visible = @[];
    [table deselectAll:nil];
    [table reloadData];
    status.stringValue = @"Loading folder…";
    status.toolTip = nil;
    NSUInteger request = ++generation;
    loaded = NO;
    [self watch:p];
    NSString *orderKey = sortKey;
    BOOL orderUp = sortUp, hidden = showHidden;
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED,0), ^{
        @autoreleasepool {
            NSError *error = nil;
            NSArray<NSDictionary *> *ordered = sortRows(listFolder(p, hidden, &error), orderKey, orderUp);
            dispatch_async(dispatch_get_main_queue(), ^{
                // A later navigation may have completed while a network volume was responding.
                if (request != self->generation) return;
                if (error) { [self failed:error]; return; }
                // The sort may have changed while the folder was loading.
                BOOL current = [orderKey isEqual:self->sortKey] && orderUp == self->sortUp;
                self->all = current ? ordered : sortRows(ordered, self->sortKey, self->sortUp);
                self->loaded = YES;
                [self filterRows];
            });
        }
    });
}
- (void)failed:(NSError *)error {
    all = visible = @[];
    [table deselectAll:nil];
    [table reloadData];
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
    for (size_t i = 0; i < count && i < paths.count; i++) {
        NSString *each = paths[i];
        while (each.length > 1 && [each hasSuffix:@"/"]) each = [each substringToIndex:each.length - 1];
        if ((flags[i] & wide) || each.pathComponents.count <= watchDepth + 1) {
            [self recheck];
            return;
        }
    }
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
                    else [self adopt:sortRows(rows, self->sortKey, self->sortUp)];
                }
                if (again) [self recheck];
            });
        }
    });
}
- (void)adopt:(NSArray<NSDictionary *> *)rows {
    if (loaded && [rows isEqualToArray:all]) return;
    BOOL keep = loaded; // A recheck that overtook the first load behaves like that load.
    if (keep && !pending) {
        NSArray *chosen = [[self targets:nil] valueForKey:@"Name"];
        if (chosen.count) pending = [NSSet setWithArray:chosen];
    }
    all = rows;
    loaded = YES;
    status.toolTip = nil;
    [self filterRowsKeeping:keep];
}
- (void)filterRows { [self filterRowsKeeping:NO]; }
// With keep the list stays where it is scrolled. Otherwise it returns to the top or to the selection.
- (void)filterRowsKeeping:(BOOL)keep {
    NSString *q = filter.stringValue;
    visible = q.length ? [all filteredArrayUsingPredicate:[NSPredicate predicateWithBlock:
        ^BOOL(NSDictionary *row, NSDictionary *) {
            return [row[@"Name"] localizedCaseInsensitiveContainsString:q];
        }]] : all;
    [table deselectAll:nil];
    [table reloadData];
    if (!keep && visible.count) [table scrollRowToVisible:0];
    if (pending) {
        NSIndexSet *rows = [visible indexesOfObjectsPassingTest:^BOOL(NSDictionary *row, NSUInteger, BOOL *) {
            return [self->pending containsObject:row[@"Name"]];
        }];
        pending = nil;
        if (rows.count) {
            [table selectRowIndexes:rows byExtendingSelection:NO];
            if (!keep) [table scrollRowToVisible:rows.firstIndex];
        }
    }
    [self showCount];
}
- (void)showCount {
    if (status.toolTip) return; // The folder failed to load and its error stays up.
    size_t open = session.tabs().size();
    status.stringValue = [NSString stringWithFormat:@"%lu of %lu items   •   %zu %@",
        (unsigned long)visible.count, (unsigned long)all.count, open, open == 1 ? @"tab" : @"tabs"];
}
- (void)controlTextDidChange:(NSNotification *)note {
    if (note.object == filter && !status.toolTip) [self filterRows];
}
// Escape clears the filter or restores the location, then returns to the list.
- (BOOL)control:(NSControl *)control textView:(NSTextView *)view doCommandBySelector:(SEL)action {
    if (action != @selector(cancelOperation:)) return NO;
    if (control == filter) {
        filter.stringValue = @"";
        if (!status.toolTip) [self filterRows];
    } else location.stringValue = text(session.current().path);
    [window makeFirstResponder:table];
    return YES;
}
- (NSInteger)numberOfRowsInTableView:(NSTableView *)view { return visible.count; }
// Typing selects the next row whose name starts with the typed letters.
- (NSString *)tableView:(NSTableView *)view typeSelectStringForTableColumn:(NSTableColumn *)column row:(NSInteger)row {
    return [column.identifier isEqual:@"Name"] && (NSUInteger)row < visible.count ? visible[row][@"Name"] : nil;
}
// A click on a column header sorts by it. A second click reverses the order. Names start
// ascending. Dates and sizes start with the newest and the largest.
- (void)tableView:(NSTableView *)view didClickTableColumn:(NSTableColumn *)column {
    if ([column.identifier isEqual:sortKey]) sortUp = !sortUp;
    else {
        sortKey = column.identifier;
        sortUp = [sortKey isEqual:@"Name"];
    }
    NSUserDefaults *prefs = NSUserDefaults.standardUserDefaults;
    [prefs setObject:sortKey forKey:@"sortKey"];
    [prefs setBool:sortUp forKey:@"sortAscending"];
    [self showSort];
    if (!all.count) return;
    NSArray *chosen = [[self targets:nil] valueForKey:@"Name"];
    pending = chosen.count ? [NSSet setWithArray:chosen] : nil;
    all = sortRows(all, sortKey, sortUp);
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
    return [self dropKind:info into:folder ?: text(session.current().path)];
}
- (BOOL)tableView:(NSTableView *)view acceptDrop:(id<NSDraggingInfo>)info row:(NSInteger)row
    dropOperation:(NSTableViewDropOperation)spot {
    return [self acceptDrop:info into:[self folderAtRow:row spot:spot] ?: text(session.current().path)];
}
// What dropping files into a folder would do. Like Finder, a drop moves within a volume and
// copies across volumes. Option copies. Command moves.
- (NSDragOperation)dropKind:(id<NSDraggingInfo>)info into:(NSString *)folder {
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
        label.lineBreakMode = NSLineBreakByTruncatingMiddle;
        label.font = [NSFont systemFontOfSize:13];
        [cell addSubview:label];
        cell.textField = label;
        if (first) {
            NSImageView *icon = [[NSImageView alloc] initWithFrame:NSMakeRect(15,3,26,21)];
            [cell addSubview:icon];
            cell.imageView = icon;
        }
    }
    cell.textField.stringValue = item[key];
    cell.toolTip = item[key];
    cell.alphaValue = [self cutPending] && [cutPaths containsObject:[item[@"URL"] path]] ? 0.45 : 1;
    if (first) {
        BOOL dir = [item[@"dir"] boolValue];
        cell.imageView.image = dir ? symbol(@"folder.fill", @"Folder", 16) : fileIcon(item);
        cell.imageView.contentTintColor = dir ? accentColor() : nil;
    }
    return cell;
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
    NSIndexSet *rows = [table.selectedRowIndexes indexesPassingTest:^BOOL(NSUInteger row, BOOL *) {
        return row < self->visible.count;
    }];
    return [visible objectsAtIndexes:rows];
}
// Right-click menu. On a row it covers that row, or the whole selection when the row is part
// of it. On empty space it covers the current folder. Each entry carries its items, so a
// listing that reloads while the menu is open cannot redirect the action.
- (void)menuNeedsUpdate:(NSMenu *)menu {
    [menu removeAllItems];
    NSInteger row = table.clickedRow;
    BOOL onRow = row >= 0 && (NSUInteger)row < visible.count;
    NSArray<NSDictionary *> *items = @[];
    if (onRow) items = [table.selectedRowIndexes containsIndex:row] ? [self targets:nil] : @[visible[row]];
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
    rule();
    add(@"Cut", @selector(cutItems:));
    add(@"Copy", @selector(copyItems:));
    add(@"Paste", @selector(pasteItems:)).enabled = holdsFiles(clipboard());
    rule();
    if (single) add(@"Rename…", @selector(renameItem:));
    add(@"Move to Trash", @selector(trashItems:));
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
    [table reloadDataForRowIndexes:[NSIndexSet indexSetWithIndexesInRange:NSMakeRange(0, visible.count)]
                     columnIndexes:[NSIndexSet indexSetWithIndexesInRange:NSMakeRange(0, table.numberOfColumns)]];
}
// Reload the folder if it is still showing, select what changed and report failures.
- (void)changed:(NSString *)folder select:(NSArray<NSString *> *)names
          title:(NSString *)title problems:(NSArray<NSString *> *)problems {
    if ([folder isEqual:text(session.current().path)]) {
        pending = names.count ? [NSSet setWithArray:names] : nil;
        [self refresh];
    }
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
    long long total = job->total, done = MIN(job->done.load(), total);
    BOOL measured = job.bytes && job->sized && total > 0;
    NSMutableString *line = [NSMutableString stringWithString:job->stop ? @"Stopping" : job.verb];
    if (job.bytes && !job->sized && !job->stop) [line setString:@"Preparing"];
    else if (count > 1) [line appendFormat:@" %d of %d", index, count];
    if (measured)
        [line appendFormat:@"  ·  %@ of %@", [NSByteCountFormatter stringFromByteCount:done countStyle:NSByteCountFormatterCountStyleFile],
            [NSByteCountFormatter stringFromByteCount:total countStyle:NSByteCountFormatterCountStyleFile]];
    if (jobs.count > 1) [line appendFormat:@"  ·  %lu waiting", (unsigned long)jobs.count - 1];
    jobText.stringValue = line;
    BOOL known = measured || (!job.bytes && count > 1);
    jobBar.indeterminate = !known;
    if (known) jobBar.doubleValue = measured ? (double)done / total : (double)(index - 1) / count;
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
            if (names.count) [self changed:showing select:names title:@"" problems:nil];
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
        NSMutableArray<NSNumber *> *sizes = [NSMutableArray array];
        if (!moving) {
            long long sum = 0;
            for (NSURL *source in sources) {
                [sizes addObject:@(bytesIn(source, job))];
                sum += sizes.lastObject.longLongValue;
            }
            job->total = sum;
            job->sized = true;
        }
        long long finished = 0;
        NSString *unfinished = nil;
        for (NSUInteger i = 0; i < sources.count && !job->stop; i++) {
            NSURL *source = sources[i];
            job->index = (int)i + 1;
            long long size = moving ? 0 : sizes[i].longLongValue;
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
                if (!moving) why = copyItem(source, target, job);
                else if (![files moveItemAtURL:source toURL:target error:&error]) why = error.localizedDescription;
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
    NSGridView *grid = [NSGridView gridViewWithNumberOfColumns:2 rows:0];
    grid.rowSpacing = 6;
    grid.columnSpacing = 10;
    NSTextField *sizeLabel = nil;
    for (NSArray<NSString *> *row in rows) {
        NSTextField *key = [NSTextField labelWithString:row[0]];
        key.textColor = NSColor.secondaryLabelColor;
        NSTextField *value = [NSTextField labelWithString:row[1]];
        value.selectable = YES;
        value.lineBreakMode = NSLineBreakByTruncatingMiddle;
        value.toolTip = row[1];
        [grid addRowWithViews:@[key, value]];
        if ([row[0] isEqual:@"Size"]) sizeLabel = value;
    }
    [grid columnAtIndex:0].xPlacement = NSGridCellPlacementTrailing;
    [grid columnAtIndex:1].width = 300;
    [grid setFrameSize:grid.fittingSize];
    NSAlert *alert = [NSAlert new];
    alert.messageText = nameOf(url.path);
    alert.icon = [NSWorkspace.sharedWorkspace iconForFile:url.path];
    alert.accessoryView = grid;
    [alert addButtonWithTitle:@"Done"];
    auto closed = std::make_shared<std::atomic<bool>>(false);
    [alert beginSheetModalForWindow:window completionHandler:^(NSModalResponse) { closed->store(true); }];
    if (!folder) return;
    // Add up a folder in the background. Closing the sheet stops the walk.
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY,0), ^{
        long long total = 0;
        unsigned long long found = 0;
        NSDirectoryEnumerator<NSURL *> *walk = [[NSFileManager new] enumeratorAtURL:url
            includingPropertiesForKeys:@[NSURLIsRegularFileKey, NSURLFileSizeKey] options:0
            errorHandler:^BOOL(NSURL *, NSError *) { return YES; }];
        for (NSURL *each in walk) {
            if (closed->load()) return;
            found++;
            NSNumber *regular = nil, *length = nil;
            [each getResourceValue:&regular forKey:NSURLIsRegularFileKey error:nullptr];
            if (regular.boolValue && [each getResourceValue:&length forKey:NSURLFileSizeKey error:nullptr])
                total += length.longLongValue;
        }
        dispatch_async(dispatch_get_main_queue(), ^{
            sizeLabel.stringValue = [NSString stringWithFormat:@"%@ in %@ %@", amount(total), count(found),
                                                               found == 1 ? @"item" : @"items"];
            sizeLabel.toolTip = sizeLabel.stringValue;
        });
    });
}
- (void)openSelection:(id)sender { [self openRow:table.selectedRow inTab:NO]; }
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
        if (![rows isEqualToIndexSet:table.selectedRowIndexes]) [table selectRowIndexes:rows byExtendingSelection:NO];
    }
    [window makeFirstResponder:table];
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
// Up and Down keep moving through the list while the panel has the keyboard.
- (BOOL)previewPanel:(QLPreviewPanel *)panel handleEvent:(NSEvent *)event {
    if (event.type != NSEventTypeKeyDown || (event.keyCode != 125 && event.keyCode != 126)) return NO;
    [table keyDown:event];
    return YES;
}
// The panel grows out of the row's icon.
- (NSRect)previewPanel:(QLPreviewPanel *)panel sourceFrameOnScreenForPreviewItem:(id<QLPreviewItem>)item {
    NSUInteger row = [visible indexOfObjectPassingTest:^BOOL(NSDictionary *each, NSUInteger, BOOL *) {
        return [each[@"URL"] isEqual:item];
    }];
    if (row == NSNotFound || !NSIntersectsRect([table rectOfRow:row], table.visibleRect)) return NSZeroRect;
    NSTableCellView *cell = [table viewAtColumn:0 row:row makeIfNecessary:NO];
    NSView *icon = cell.imageView;
    return icon ? [window convertRectToScreen:[icon convertRect:icon.bounds toView:nil]] : NSZeroRect;
}
- (void)showLooks {
    if (QLPreviewPanel.sharedPreviewPanelExists && QLPreviewPanel.sharedPreviewPanel.isVisible)
        [QLPreviewPanel.sharedPreviewPanel reloadData];
}
// A reload clears and restores the selection, so the panel is told once the list has settled.
- (void)tableViewSelectionDidChange:(NSNotification *)note {
    [NSObject cancelPreviousPerformRequestsWithTarget:self selector:@selector(showLooks) object:nil];
    [self performSelector:@selector(showLooks) withObject:nil afterDelay:0];
}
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
- (BOOL)validateMenuItem:(NSMenuItem *)item {
    NSUserDefaults *prefs = NSUserDefaults.standardUserDefaults;
    if (item.action == @selector(hidden:)) item.state = [prefs boolForKey:@"hidden"];
    if (item.action == @selector(bookmarksBar:)) item.state = [prefs boolForKey:@"bookmarksBar"];
    if (item.action == @selector(quickLook:))
        return [self targets:nil].count > 0 ||
               (QLPreviewPanel.sharedPreviewPanelExists && QLPreviewPanel.sharedPreviewPanel.isVisible);
    return YES;
}
- (void)newTab:(id)sender {
    BOOL here = [NSUserDefaults.standardUserDefaults integerForKey:@"newTab"] == 1;
    [self navigate:here ? text(session.current().path) : NSHomeDirectory() newTab:YES];
}

// Settings live in the same preferences as the session. Every change applies at once.
- (void)applySettings {
    NSUserDefaults *prefs = NSUserDefaults.standardUserDefaults;
    NSInteger look = [prefs integerForKey:@"appearance"];
    NSApp.appearance = look == 1 ? [NSAppearance appearanceNamed:NSAppearanceNameAqua]
                     : look == 2 ? [NSAppearance appearanceNamed:NSAppearanceNameDarkAqua] : nil;
    NSArray<NSColor *> *accents = @[NSColor.systemBlueColor, NSColor.systemGreenColor, NSColor.systemOrangeColor,
                                    NSColor.systemPurpleColor, NSColor.systemPinkColor, NSColor.systemGrayColor];
    NSInteger accent = [prefs integerForKey:@"accent"];
    chosenAccent = accent >= 1 && accent <= (NSInteger)accents.count ? accents[accent - 1] : nil;
    // The bookmarks bar gives its row to the list when hidden.
    BOOL bar = [prefs boolForKey:@"bookmarksBar"];
    NSRect bounds = window.contentView.bounds;
    CGFloat edge = NSHeight(bounds) - topInset - (bar ? 124 : 86) - 1;
    favorites.hidden = !bar;
    listRule.frame = NSMakeRect(0, edge, NSWidth(bounds), 1);
    list.frame = NSMakeRect(0, 31, NSWidth(bounds), edge - 31);
    for (NSControl *control in settings.contentView.subviews.firstObject.subviews) {
        if ([control isKindOfClass:NSPopUpButton.class])
            [(NSPopUpButton *)control selectItemAtIndex:[prefs integerForKey:control.identifier]];
        else if ([control isKindOfClass:NSButton.class])
            [(NSButton *)control setState:[prefs boolForKey:control.identifier]];
    }
    BOOL reload = showHidden != [prefs boolForKey:@"hidden"];
    showHidden = [prefs boolForKey:@"hidden"];
    if (reload) [self refresh];
    else if (all) {
        [self drawStrips];
        [self redrawRows];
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
        NSGridView *grid = [NSGridView gridViewWithNumberOfColumns:2 rows:0];
        grid.rowSpacing = 10;
        grid.columnSpacing = 10;
        auto choice = [&](NSString *label, NSString *key, NSArray<NSString *> *options) {
            NSPopUpButton *menu = [[NSPopUpButton alloc] initWithFrame:NSZeroRect pullsDown:NO];
            [menu addItemsWithTitles:options];
            menu.identifier = key;
            menu.target = self;
            menu.action = @selector(changeSetting:);
            [menu setAccessibilityLabel:label];
            [grid addRowWithViews:@[[NSTextField labelWithString:[label stringByAppendingString:@":"]], menu]];
        };
        auto toggle = [&](NSString *label, NSString *key) {
            NSButton *box = [NSButton checkboxWithTitle:label target:self action:@selector(changeSetting:)];
            box.identifier = key;
            [grid addRowWithViews:@[NSGridCell.emptyContentView, box]];
        };
        choice(@"Appearance", @"appearance", @[@"Match System", @"Light", @"Dark"]);
        choice(@"Accent color", @"accent", @[@"Match System", @"Blue", @"Green", @"Orange", @"Purple", @"Pink", @"Graphite"]);
        choice(@"New tabs open", @"newTab", @[@"Home folder", @"Current folder"]);
        toggle(@"Show bookmarks bar", @"bookmarksBar");
        toggle(@"Show hidden files", @"hidden");
        toggle(@"Double-click empty space to go up", @"emptyGoesUp");
        toggle(@"Ask before moving items to the Trash", @"confirmTrash");
        [grid columnAtIndex:0].xPlacement = NSGridCellPlacementTrailing;
        grid.rowAlignment = NSGridRowAlignmentFirstBaseline;
        NSSize fit = grid.fittingSize;
        [settings setContentSize:NSMakeSize(fit.width + 60, fit.height + 44)];
        grid.frame = NSMakeRect(30, 22, fit.width, fit.height);
        [settings.contentView addSubview:grid];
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
