// Draws the Leaf app icon into an .iconset folder. build.sh turns that into Leaf.icns.
#import <Cocoa/Cocoa.h>
#include <initializer_list>

static NSColor *rgb(int hex) {
    return [NSColor colorWithSRGBRed:((hex >> 16) & 255) / 255.0 green:((hex >> 8) & 255) / 255.0
                                blue:(hex & 255) / 255.0 alpha:1];
}
// The artwork lives on a 1024 point canvas. Smaller sizes scale it down.
static void draw(CGFloat pixels) {
    NSAffineTransform *fit = [NSAffineTransform transform];
    [fit scaleBy:pixels / 1024];
    [fit concat];
    NSBezierPath *plate = [NSBezierPath bezierPathWithRoundedRect:NSMakeRect(100, 100, 824, 824)
                                                          xRadius:186 yRadius:186];
    [NSGraphicsContext saveGraphicsState];
    NSShadow *lift = [NSShadow new];
    lift.shadowOffset = NSMakeSize(0, -12 * pixels / 1024);
    lift.shadowBlurRadius = 24 * pixels / 1024;
    lift.shadowColor = [NSColor colorWithWhite:0 alpha:0.28];
    [lift set];
    [rgb(0x2E9E4F) setFill];
    [plate fill];
    [NSGraphicsContext restoreGraphicsState];
    [[[NSGradient alloc] initWithStartingColor:rgb(0x1F8A45) endingColor:rgb(0x6AD478)]
        drawInBezierPath:plate angle:90];

    // A leaf from the lower left to its tip at the upper right, with a short stem.
    NSBezierPath *leaf = [NSBezierPath bezierPath];
    [leaf moveToPoint:NSMakePoint(330, 330)];
    [leaf curveToPoint:NSMakePoint(750, 750) controlPoint1:NSMakePoint(250, 640)
         controlPoint2:NSMakePoint(470, 790)];
    [leaf curveToPoint:NSMakePoint(330, 330) controlPoint1:NSMakePoint(790, 470)
         controlPoint2:NSMakePoint(640, 250)];
    [leaf closePath];
    [[NSColor colorWithWhite:1 alpha:0.97] setFill];
    [leaf fill];
    NSBezierPath *stem = [NSBezierPath bezierPath];
    [stem moveToPoint:NSMakePoint(262, 262)];
    [stem lineToPoint:NSMakePoint(350, 350)];
    stem.lineWidth = 34;
    stem.lineCapStyle = NSLineCapStyleRound;
    [[NSColor colorWithWhite:1 alpha:0.97] setStroke];
    [stem stroke];
    // The midrib and veins are cut in the plate color. Tiny sizes skip the veins.
    [rgb(0x2E9E4F) setStroke];
    NSBezierPath *rib = [NSBezierPath bezierPath];
    [rib moveToPoint:NSMakePoint(372, 372)];
    [rib lineToPoint:NSMakePoint(668, 668)];
    rib.lineWidth = 24;
    rib.lineCapStyle = NSLineCapStyleRound;
    [rib stroke];
    if (pixels < 64) return;
    NSBezierPath *veins = [NSBezierPath bezierPath];
    for (CGFloat at : {450.0, 540.0, 630.0}) {
        CGFloat reach = at < 600 ? 105 : 70;
        [veins moveToPoint:NSMakePoint(at, at)];
        [veins lineToPoint:NSMakePoint(at - reach * 0.25, at + reach)];
        [veins moveToPoint:NSMakePoint(at, at)];
        [veins lineToPoint:NSMakePoint(at + reach, at - reach * 0.25)];
    }
    veins.lineWidth = 16;
    veins.lineCapStyle = NSLineCapStyleRound;
    [veins stroke];
}

int main(int argc, char **argv) {
    @autoreleasepool {
        if (argc < 2) return 2;
        NSString *folder = @(argv[1]);
        [NSFileManager.defaultManager createDirectoryAtPath:folder withIntermediateDirectories:YES
                                                 attributes:nil error:nullptr];
        for (int points : {16, 32, 128, 256, 512}) {
            for (int scale : {1, 2}) {
                int pixels = points * scale;
                NSBitmapImageRep *page = [[NSBitmapImageRep alloc] initWithBitmapDataPlanes:nullptr
                    pixelsWide:pixels pixelsHigh:pixels bitsPerSample:8 samplesPerPixel:4 hasAlpha:YES
                    isPlanar:NO colorSpaceName:NSCalibratedRGBColorSpace bytesPerRow:0 bitsPerPixel:0];
                [NSGraphicsContext saveGraphicsState];
                NSGraphicsContext.currentContext = [NSGraphicsContext graphicsContextWithBitmapImageRep:page];
                draw(pixels);
                [NSGraphicsContext restoreGraphicsState];
                NSString *name = [NSString stringWithFormat:@"icon_%dx%d%@.png", points, points,
                                                            scale == 2 ? @"@2x" : @""];
                NSData *png = [page representationUsingType:NSBitmapImageFileTypePNG properties:@{}];
                if (![png writeToFile:[folder stringByAppendingPathComponent:name] atomically:YES]) return 1;
            }
        }
    }
    return 0;
}
