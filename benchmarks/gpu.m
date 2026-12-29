#import <CoreGraphics/CoreGraphics.h>
#import <Foundation/Foundation.h>
#import <IOKit/IOKitLib.h>

static id property(io_object_t service, CFStringRef key) {
    return CFBridgingRelease(IORegistryEntryCreateCFProperty(service, key, NULL, 0));
}

int display_asleep(void) {
    CGDirectDisplayID display = CGMainDisplayID();
    return display ? (int)CGDisplayIsAsleep(display) : -1;
}

int window_geometry(pid_t pid, int *sizes) {
    @autoreleasepool {
        NSArray *windows = CFBridgingRelease(CGWindowListCopyWindowInfo(
            kCGWindowListOptionOnScreenOnly | kCGWindowListExcludeDesktopElements, kCGNullWindowID));
        CGRect frame = CGRectZero;
        for (NSDictionary *window in windows) {
            if ([window[(__bridge id)kCGWindowOwnerPID] intValue] != pid) continue;
            CGRect bounds;
            if (CGRectMakeWithDictionaryRepresentation((__bridge CFDictionaryRef)window[(__bridge id)kCGWindowBounds], &bounds)
                && bounds.size.width * bounds.size.height > frame.size.width * frame.size.height) {
                frame = bounds;
            }
        }
        CGDirectDisplayID display;
        uint32_t count;
        if (CGRectIsEmpty(frame) || CGGetDisplaysWithRect(frame, 1, &display, &count) != kCGErrorSuccess || !count) {
            return -1;
        }
        CGRect screen = CGDisplayBounds(display);
        CGDisplayModeRef mode = CGDisplayCopyDisplayMode(display);
        if (!mode) return -1;
        sizes[0] = frame.size.width;
        sizes[1] = frame.size.height;
        sizes[2] = screen.size.width;
        sizes[3] = screen.size.height;
        sizes[4] = (int)CGDisplayModeGetPixelWidth(mode);
        sizes[5] = (int)CGDisplayModeGetPixelHeight(mode);
        CGDisplayModeRelease(mode);
        return CGRectEqualToRect(frame, screen);
    }
}

int screen_locked(void) {
    @autoreleasepool {
        NSDictionary *session = CFBridgingRelease(CGSessionCopyCurrentDictionary());
        NSNumber *onConsole = session[(__bridge id)kCGSessionOnConsoleKey];
        NSNumber *locked = session[@"CGSSessionScreenIsLocked"];
        if (![onConsole isKindOfClass:NSNumber.class]) return -1;
        return !onConsole.boolValue || locked.boolValue;
    }
}

int64_t sample_gpu(pid_t pid, int *devicePercent) {
    @autoreleasepool {
        *devicePercent = -1;
        io_service_t gpu = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("IOAccelerator"));
        if (!gpu) return -1;
        NSDictionary *statistics = property(gpu, CFSTR("PerformanceStatistics"));
        NSNumber *busy = [statistics isKindOfClass:NSDictionary.class] ? statistics[@"Device Utilization %"] : nil;
        if ([busy isKindOfClass:NSNumber.class]) *devicePercent = busy.intValue;
        io_iterator_t clients;
        kern_return_t status = IORegistryEntryGetChildIterator(gpu, kIOServicePlane, &clients);
        IOObjectRelease(gpu);
        if (status != KERN_SUCCESS) return -1;
        io_object_t client;
        BOOL found = NO;
        int64_t total = 0;
        while ((client = IOIteratorNext(clients))) {
            NSString *creator = property(client, CFSTR("IOUserClientCreator"));
            int owner;
            if (pid > 0 && [creator isKindOfClass:NSString.class] &&
                sscanf(creator.UTF8String, "pid %d", &owner) == 1 && owner == pid) {
                NSArray *usage = property(client, CFSTR("AppUsage"));
                if ([usage isKindOfClass:NSArray.class]) {
                    for (NSDictionary *queue in usage) {
                        if (![queue isKindOfClass:NSDictionary.class]) continue;
                        NSNumber *time = queue[@"accumulatedGPUTime"];
                        if (![time isKindOfClass:NSNumber.class]) continue;
                        found = YES;
                        total += time.longLongValue;
                    }
                }
            }
            IOObjectRelease(client);
        }
        BOOL valid = IOIteratorIsValid(clients);
        IOObjectRelease(clients);
        return valid && found ? total : -1;
    }
}
