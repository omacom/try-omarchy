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

int screen_locked(void) {
    @autoreleasepool {
        io_object_t root = IORegistryGetRootEntry(kIOMainPortDefault);
        if (!root) return -1;
        NSNumber *locked = property(root, CFSTR("IOConsoleLocked"));
        IOObjectRelease(root);
        return [locked isKindOfClass:NSNumber.class] ? locked.boolValue : -1;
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
