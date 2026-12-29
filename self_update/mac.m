#import <Foundation/Foundation.h>
#import <Security/Security.h>
#import <mach-o/ldsyms.h>

static NSString *stringValue(id value) {
    return [value isKindOfClass:NSString.class] ? value : @"";
}

static uint64_t encode(NSDictionary *fields, uint8_t *out, size_t capacity) {
    NSData *data = [NSJSONSerialization dataWithJSONObject:fields options:0 error:nil];
    if (!data.length || data.length > capacity) return 0;
    memcpy(out, data.bytes, data.length);
    return data.length;
}

uint64_t su_running_bundle(const uint8_t *key, size_t length, uint8_t *out, size_t capacity) {
    @autoreleasepool {
        NSBundle *app = NSBundle.mainBundle;
        NSDictionary *info = app.infoDictionary;
        NSString *field = length ? [[NSString alloc] initWithBytes:key length:length encoding:NSUTF8StringEncoding] : @"";
        return encode(@{@"path":app.bundlePath, @"identifier":stringValue(app.bundleIdentifier),
                        @"version":stringValue(info[@"CFBundleShortVersionString"]),
                        @"build":stringValue(info[@"CFBundleVersion"]),
                        @"feed":field.length ? stringValue(info[field]) : @""}, out, capacity);
    }
}

// NSBundle caches values. Always read the destination from disk under the caller's lock.
static NSDictionary *metadata(NSURL *bundle) {
    return [NSDictionary dictionaryWithContentsOfURL:[bundle URLByAppendingPathComponent:@"Contents/Info.plist"] error:nil];
}

uint64_t su_installed_bundle(uint8_t *out, size_t capacity) {
    @autoreleasepool {
        NSDictionary *info = metadata(NSBundle.mainBundle.bundleURL);
        return encode(@{@"identifier":stringValue(info[@"CFBundleIdentifier"]),
                        @"version":stringValue(info[@"CFBundleShortVersionString"])}, out, capacity);
    }
}

uint64_t su_signed_bundle(const uint8_t *path, size_t length, uint8_t *out, size_t capacity) {
    @autoreleasepool {
        NSString *name = [[NSString alloc] initWithBytes:path length:length encoding:NSUTF8StringEncoding];
        if (!name.length) return 0;
        NSURL *candidate = [NSURL fileURLWithPath:name isDirectory:YES];
        NSBundle *app = NSBundle.mainBundle;
        SecCodeRef running = NULL;
        SecStaticCodeRef staged = NULL;
        SecRequirementRef requirement = NULL;
        CFDictionaryRef details = NULL;
        BOOL valid = NO;
        if (SecCodeCopySelf(kSecCSDefaultFlags, &running) == errSecSuccess &&
            SecCodeCopySigningInformation(running, kSecCSSigningInformation, &details) == errSecSuccess &&
            SecStaticCodeCreateWithPath((__bridge CFURLRef)candidate, kSecCSDefaultFlags, &staged) == errSecSuccess) {
            NSString *team = ((__bridge NSDictionary *)details)[(__bridge id)kSecCodeInfoTeamIdentifier];
            NSString *identifier = app.bundleIdentifier;
            // Require a Developer ID Application signature from our own team.
            NSString *rule = [NSString stringWithFormat:
                @"anchor apple generic and identifier \"%@\" and certificate leaf[subject.OU] = \"%@\""
                @" and certificate 1[field.1.2.840.113635.100.6.2.6] exists"
                @" and certificate leaf[field.1.2.840.113635.100.6.1.13] exists", identifier, team];
            if (team.length && identifier.length &&
                SecRequirementCreateWithString((__bridge CFStringRef)rule, 0, &requirement) == errSecSuccess &&
                SecStaticCodeCheckValidity(staged, kSecCSStrictValidate | kSecCSCheckNestedCode |
                    kSecCSCheckAllArchitectures, requirement) == errSecSuccess) {
                valid = YES;
            }
        }
        if (details) CFRelease(details);
        if (requirement) CFRelease(requirement);
        if (staged) CFRelease(staged);
        if (running) CFRelease(running);
        if (!valid) return 0;
        NSDictionary *info = metadata(candidate);
        NSArray *cpus = CFBridgingRelease(CFBundleCopyExecutableArchitecturesForURL((__bridge CFURLRef)candidate));
        NSOperatingSystemVersion os = NSProcessInfo.processInfo.operatingSystemVersion;
        id minimum = info[@"LSMinimumSystemVersion"];
        if (minimum && ![minimum isKindOfClass:NSString.class]) return 0;
        return encode(@{@"identifier":stringValue(info[@"CFBundleIdentifier"]),
                        @"version":stringValue(info[@"CFBundleShortVersionString"]),
                        @"architecture":@([cpus containsObject:@(_mh_execute_header.cputype)]),
                        @"minimum":minimum ?: @"", @"major":@(os.majorVersion),
                        @"minor":@(os.minorVersion), @"patch":@(os.patchVersion)}, out, capacity);
    }
}
