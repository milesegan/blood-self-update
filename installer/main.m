#import <AppKit/AppKit.h>
#import <mach-o/ldsyms.h>
#import <sys/event.h>
#import <sys/stat.h>
#import "peer.h"
#import "installer.h"

// Blood callbacks run synchronously on the handling thread. No persistent job,
// shared mutable request state, user-specified path, launch argument or PID.
struct installer_Session {
    NSURL *host;
    NSData *original;
    xpc_object_t reply;
    xpc_connection_t peer;
    SecRequirementRef requirement;
    int queue;
    bool replied;
    NSData *candidate;
};

static NSString *hostID(void) {
    NSString *name = NSBundle.mainBundle.bundleIdentifier;
    if (![name hasSuffix:@".installer"]) return nil;
    return [name substringToIndex:name.length - @".installer".length];
}

static NSData *json(NSDictionary *info) {
    return info && [NSJSONSerialization isValidJSONObject:info] ? [NSJSONSerialization dataWithJSONObject:info options:0 error:nil] : nil;
}

static NSDictionary *validated(NSURL *url, SecRequirementRef requirement) {
    SecStaticCodeRef code = NULL;
    if (SecStaticCodeCreateWithPath((__bridge CFURLRef)url, 0, &code)) return nil;
    SecCSFlags flags = kSecCSStrictValidate | kSecCSCheckNestedCode | kSecCSCheckAllArchitectures;
    CFDictionaryRef raw = NULL;
    OSStatus error = SecStaticCodeCheckValidity(code, flags, requirement);
    if (!error) error = SecCodeCopySigningInformation(code, kSecCSSigningInformation, &raw);
    CFRelease(code);
    if (error) return nil;
    NSDictionary *signing = CFBridgingRelease(raw);
    NSDictionary *info = signing[(__bridge id)kSecCodeInfoPList];
    NSDictionary *rights = signing[(__bridge id)kSecCodeInfoEntitlementsDict];
    if (![rights[@"com.apple.security.app-sandbox"] isEqual:@YES] ||
        ![info[@"CFBundleIdentifier"] isEqual:hostID()] || ![info[@"CFBundlePackageType"] isEqual:@"APPL"] ||
        ![info[@"CFBundleShortVersionString"] isKindOfClass:NSString.class] ||
        ![info[@"CFBundleVersion"] isKindOfClass:NSString.class]) return nil;
    return signing;
}

static NSDictionary *bundle(NSURL *url, NSDictionary *signing) {
    NSDictionary *info = signing[(__bridge id)kSecCodeInfoPList];
    if (!info) return nil;
    return @{@"path":url.path, @"identifier":hostID(), @"version":info[@"CFBundleShortVersionString"],
                  @"build":info[@"CFBundleVersion"], @"feed":@""};
}

static BOOL unchanged(installer_Session *job) {
    NSDictionary *current = validated(job->host, job->requirement);
    return [job->original isEqual:current[(__bridge id)kSecCodeInfoUnique]];
}

uint64_t su_inspect(installer_Session *job, const uint8_t *bytes, size_t length, uint8_t *out, size_t capacity) {
    NSString *path = [[NSString alloc] initWithBytes:bytes length:length encoding:NSUTF8StringEncoding];
    if (!path.length || !unchanged(job)) return 0;
    NSURL *url = [NSURL fileURLWithPath:path isDirectory:YES];
    NSDictionary *signing = validated(url, job->requirement);
    NSDictionary *info = signing[(__bridge id)kSecCodeInfoPList];
    if (!info) return 0;
    NSArray *arch = CFBridgingRelease(CFBundleCopyExecutableArchitecturesForURL((__bridge CFURLRef)url));
    NSString *minimum = info[@"LSMinimumSystemVersion"];
    if (![minimum isKindOfClass:NSString.class]) return 0;
    NSDictionary *app = bundle(url, signing);
    if (!app) return 0;
    NSOperatingSystemVersion os = NSProcessInfo.processInfo.operatingSystemVersion;
    NSData *encoded = json(@{@"app":app, @"minimum":minimum, @"major":@(os.majorVersion),
                             @"architecture":@([arch containsObject:@(_mh_execute_header.cputype)]),
                             @"per_arch_minimum":@((BOOL)(info[@"LSMinimumSystemVersionByArchitecture"] != nil)),
                             @"minor":@(os.minorVersion), @"patch":@(os.patchVersion)});
    if (!encoded.length || encoded.length > capacity) return 0;
    NSData *hash = signing[(__bridge id)kSecCodeInfoUnique];
    if (!hash || (job->candidate && ![hash isEqual:job->candidate])) return 0;
    job->candidate = hash;
    memcpy(out, encoded.bytes, encoded.length);
    return encoded.length;
}

static void respond(installer_Session *job, self_update_HandoffStatus status) {
    xpc_dictionary_set_uint64(job->reply, "status", status);
    xpc_connection_send_message(job->peer, job->reply);
}

bool su_confirm(installer_Session *job, uint64_t seconds) {
    struct kevent event;
    struct timespec now = {0};
    if (kevent(job->queue, NULL, 0, &event, 1, &now) != 0) return false;
    job->replied = true;
    // An exit alone is ambiguous. The client might have timed out or crashed
    // before seeing readiness. Require a reply on this request's reply port.
    dispatch_semaphore_t done = dispatch_semaphore_create(0);
    __block bool confirmed = false;
    xpc_dictionary_set_uint64(job->reply, "status", self_update_HandoffStatus_Ready);
    xpc_dictionary_set_double(job->reply, "expires", NSProcessInfo.processInfo.systemUptime + seconds);
    xpc_connection_send_message_with_reply(job->peer, job->reply, NULL, ^(xpc_object_t ack) {
        confirmed = xpc_get_type(ack) == XPC_TYPE_DICTIONARY && xpc_dictionary_get_bool(ack, "quit");
        // A disconnect is a terminal refusal. Unwind immediately on XPC errors.
        dispatch_semaphore_signal(done);
    });
    return !dispatch_semaphore_wait(done, dispatch_time(DISPATCH_TIME_NOW, seconds * NSEC_PER_SEC)) && confirmed;
}

bool su_exit(installer_Session *job, uint64_t seconds) {
    struct kevent event;
    struct timespec timeout = {(time_t)seconds, 0};
    return kevent(job->queue, NULL, 0, &event, 1, &timeout) == 1 &&
        !(event.flags & EV_ERROR) && (event.fflags & NOTE_EXIT);
}

uint64_t su_launch(installer_Session *job, uint64_t target, uint64_t seconds) {
    // LaunchTarget is a fieldless @repr(u64) enum.
    if (target > 1) return 0;
    NSData *hash = validated(job->host, job->requirement)[(__bridge id)kSecCodeInfoUnique];
    if (![hash isEqual:(target == 1 ? job->original : job->candidate)]) return 0;
    dispatch_semaphore_t done = dispatch_semaphore_create(0);
    NSURL *expected = job->host;
    __block uint64_t outcome = 2;
    NSWorkspaceOpenConfiguration *config = NSWorkspaceOpenConfiguration.configuration;
    config.createsNewApplicationInstance = YES;
    [[NSWorkspace sharedWorkspace] openApplicationAtURL:job->host configuration:config
        completionHandler:^(NSRunningApplication *app, NSError *error) {
            if (!app && error) outcome = 0;
            else if (app && !error && [app.bundleURL.path isEqual:expected.path]) outcome = 1;
            dispatch_semaphore_signal(done);
        }];
    // A late completion is ambiguous. Never swap under a possibly running new app.
    if (dispatch_semaphore_wait(done, dispatch_time(DISPATCH_TIME_NOW, seconds * NSEC_PER_SEC))) return 2;
    return outcome;
}

static self_update_HandoffStatus handle(installer_Session *job, xpc_object_t message) {
    size_t m = 0, n = 0;
    const void *manifest = xpc_dictionary_get_data(message, "manifest", &m);
    const void *archive = xpc_dictionary_get_data(message, "archive", &n);
    if (!m || !n || m > 1048576 || n > 134217728 || xpc_dictionary_get_count(message) != 2) return self_update_HandoffStatus_Refused;
    struct kevent watch;
    EV_SET(&watch, xpc_connection_get_pid(job->peer), EVFILT_PROC, EV_ADD | EV_ONESHOT, NOTE_EXIT, 0, NULL);
    if (kevent(job->queue, &watch, 1, NULL, 0, NULL)) return self_update_HandoffStatus_Refused;
    SecCodeRef sender = NULL;
    if (SecCodeCreateWithXPCMessage(message, 0, &sender)) return self_update_HandoffStatus_Refused;
    CFURLRef path = NULL;
    OSStatus error = SecCodeCheckValidity(sender, 0, job->requirement);
    if (!error) error = SecCodeCopyPath(sender, 0, &path);
    CFDictionaryRef raw = NULL;
    if (!error) error = SecCodeCopySigningInformation(sender, kSecCSSigningInformation, &raw);
    CFRelease(sender);
    if (error) {
        if (path) CFRelease(path);
        return self_update_HandoffStatus_Refused;
    }
    NSDictionary *running = CFBridgingRelease(raw);
    NSURL *host = CFBridgingRelease(path);
    NSString *nested = [host.path stringByAppendingPathComponent:@"Contents/XPCServices/Installer.xpc"];
    char physical[PATH_MAX];
    if (!realpath(nested.fileSystemRepresentation, physical) || strcmp(physical, nested.fileSystemRepresentation) ||
        ![nested isEqual:NSBundle.mainBundle.bundlePath]) {
        return self_update_HandoffStatus_Refused;
    }
    NSDictionary *signedHost = validated(host, job->requirement);
    NSDictionary *info = signedHost[(__bridge id)kSecCodeInfoPList];
    NSData *metadata = json(bundle(host, signedHost));
    if (![info[@"BloodUpdate"] isKindOfClass:NSDictionary.class]) return self_update_HandoffStatus_Refused;
    NSData *policy = json(info[@"BloodUpdate"]);
    if (!metadata || !policy) return self_update_HandoffStatus_Refused;
    job->host = host;
    job->original = signedHost[(__bridge id)kSecCodeInfoUnique];
    if (![job->original isEqual:running[(__bridge id)kSecCodeInfoUnique]]) return self_update_HandoffStatus_Refused;
    struct stat st;
    bool writable = geteuid() && !lstat(host.path.fileSystemRepresentation, &st) &&
        S_ISDIR(st.st_mode) && st.st_uid == geteuid() &&
        !access(host.URLByDeletingLastPathComponent.path.fileSystemRepresentation, W_OK | X_OK);
    return su_install(job, writable, metadata.bytes, metadata.length, policy.bytes, policy.length, manifest, m, archive, n);
}

static void connectPeer(xpc_connection_t peer) {
    @autoreleasepool {
        NSString *rule = peerRule(hostID());
        if (!rule || xpc_connection_set_peer_code_signing_requirement(peer, rule.UTF8String)) {
            xpc_connection_cancel(peer);
            return;
        }
        xpc_connection_set_event_handler(peer, ^(xpc_object_t message) {
            @autoreleasepool {
                if (xpc_get_type(message) != XPC_TYPE_DICTIONARY || xpc_connection_get_euid(peer) != geteuid()) return;
                xpc_object_t reply = xpc_dictionary_create_reply(message);
                if (!reply) return;
                installer_Session current = {.peer=peer, .reply=reply, .queue=kqueue()};
                // Sending readiness ends the implicit XPC transaction. Keep our own
                // through host termination, exchange, relaunch and cleanup.
                xpc_transaction_begin();
                self_update_HandoffStatus status = self_update_HandoffStatus_Refused;
                if (current.queue >= 0 && !SecRequirementCreateWithString((__bridge CFStringRef)rule, 0, &current.requirement))
                    status = handle(&current, message);
                if (!current.replied) respond(&current, status);
                if (current.queue >= 0) close(current.queue);
                if (current.requirement) CFRelease(current.requirement);
                xpc_transaction_end();
            }
        });
        xpc_connection_activate(peer);
    }
}

int main(void) { xpc_main(connectPeer); }
