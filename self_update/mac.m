#import "peer.h"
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
        NSString *rule = peerRule(NSBundle.mainBundle.bundleIdentifier);
        SecStaticCodeRef staged = NULL;
        SecRequirementRef requirement = NULL;
        BOOL valid = rule &&
            SecStaticCodeCreateWithPath((__bridge CFURLRef)candidate, 0, &staged) == errSecSuccess &&
            SecRequirementCreateWithString((__bridge CFStringRef)rule, 0, &requirement) == errSecSuccess &&
            SecStaticCodeCheckValidity(staged, kSecCSStrictValidate | kSecCSCheckNestedCode |
                kSecCSCheckAllArchitectures, requirement) == errSecSuccess;
        if (requirement) CFRelease(requirement);
        if (staged) CFRelease(staged);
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

uint64_t su_policy(uint8_t *out, size_t capacity) {
    @autoreleasepool {
        NSDictionary *info = NSBundle.mainBundle.infoDictionary[@"BloodUpdate"];
        if (![info isKindOfClass:NSDictionary.class] || ![NSJSONSerialization isValidJSONObject:info]) return 0;
        return encode(info, out, capacity);
    }
}

uint64_t su_handoff(const uint8_t *manifest, size_t length, const uint8_t *archive, size_t size,
                    uint64_t readySeconds, uint64_t confirmSeconds) {
    @autoreleasepool {
        NSString *name = [NSBundle.mainBundle.bundleIdentifier stringByAppendingString:@".installer"];
        NSString *rule = peerRule(name);
        if (!rule) return 0;
        xpc_connection_t service = xpc_connection_create(name.UTF8String, NULL);
        if (!service || xpc_connection_set_peer_code_signing_requirement(service, rule.UTF8String)) return 0;
        xpc_connection_set_event_handler(service, ^(xpc_object_t event) { (void)event; });
        xpc_connection_activate(service);
        xpc_object_t request = xpc_dictionary_create_empty();
        xpc_dictionary_set_data(request, "manifest", manifest, length);
        xpc_dictionary_set_data(request, "archive", archive, size);
        dispatch_semaphore_t done = dispatch_semaphore_create(0);
        __block xpc_object_t response = nil;
        xpc_connection_send_message_with_reply(service, request, NULL, ^(xpc_object_t reply) {
            if (xpc_get_type(reply) == XPC_TYPE_DICTIONARY)
                response = reply;
            dispatch_semaphore_signal(done);
        });
        long timeout = dispatch_semaphore_wait(done, dispatch_time(DISPATCH_TIME_NOW, readySeconds * NSEC_PER_SEC));
        uint64_t status = !timeout && response ? xpc_dictionary_get_uint64(response, "status") : 0;
        if (status == 1) {
            xpc_object_t ack = xpc_dictionary_create_reply(response);
            // A suspended host may resume after the helper has discarded the stage.
            double remaining = xpc_dictionary_get_double(response, "expires") - NSProcessInfo.processInfo.systemUptime;
            if (!ack || !(remaining > 0 && remaining <= confirmSeconds)) {
                xpc_connection_cancel(service);
                return 0;
            }
            xpc_dictionary_set_bool(ack, "quit", true);
            xpc_connection_send_message(service, ack);
            // The host can terminate as soon as this function returns.
            xpc_connection_send_barrier(service, ^{ dispatch_semaphore_signal(done); });
            // Once enqueued, the acknowledgment may already have reached the
            // installer. A delayed local barrier cannot revoke that decision.
            dispatch_semaphore_wait(done, dispatch_time(DISPATCH_TIME_NOW, (int64_t)(remaining * NSEC_PER_SEC)));
        }
        xpc_connection_cancel(service);
        return status;
    }
}
