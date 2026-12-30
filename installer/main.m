#import <AppKit/AppKit.h>
#import <mach-o/ldsyms.h>
#import <sys/event.h>
#import <sys/stat.h>
#import "peer.h"
#import "installer.h"

// Blood callbacks run synchronously on the handling thread. No persistent job,
// shared mutable request state, user-specified path, launch argument or PID.
typedef struct {
    NSURL *host;
    NSData *original;
    xpc_object_t reply;
    xpc_connection_t peer;
    SecRequirementRef requirement;
    int queue;
    bool ready, exited, launched;
    NSData *candidate;
} Job;
static _Thread_local Job *job;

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

static BOOL unchanged(void) {
    NSDictionary *current = validated(job->host, job->requirement);
    return [job->original isEqual:current[(__bridge id)kSecCodeInfoUnique]];
}

uint64_t su_inspect(const uint8_t *bytes, size_t length, uint8_t *out, size_t capacity) {
    NSString *path = [[NSString alloc] initWithBytes:bytes length:length encoding:NSUTF8StringEncoding];
    if (!path.length || !unchanged()) return 0;
    NSURL *url = [NSURL fileURLWithPath:path isDirectory:YES];
    NSDictionary *signing = validated(url, job->requirement);
    NSDictionary *info = signing[(__bridge id)kSecCodeInfoPList];
    if (!info) return 0;
    NSArray *arch = CFBridgingRelease(CFBundleCopyExecutableArchitecturesForURL((__bridge CFURLRef)url));
    if (![arch containsObject:@(_mh_execute_header.cputype)] || info[@"LSMinimumSystemVersionByArchitecture"]) return 0;
    NSString *minimum = info[@"LSMinimumSystemVersion"];
    if (![minimum isKindOfClass:NSString.class] || !minimum.length) return 0;
    NSDictionary *app = bundle(url, signing);
    if (!app) return 0;
    NSOperatingSystemVersion os = NSProcessInfo.processInfo.operatingSystemVersion;
    NSData *encoded = json(@{@"app":app, @"minimum":minimum, @"major":@(os.majorVersion),
                             @"minor":@(os.minorVersion), @"patch":@(os.patchVersion)});
    if (!encoded.length || encoded.length > capacity) return 0;
    NSData *hash = signing[(__bridge id)kSecCodeInfoUnique];
    if (!hash || (job->candidate && ![hash isEqual:job->candidate])) return 0;
    job->candidate = hash;
    memcpy(out, encoded.bytes, encoded.length);
    return encoded.length;
}

static void respond(uint64_t status) {
    xpc_dictionary_set_uint64(job->reply, "status", status);
    xpc_connection_send_message(job->peer, job->reply);
}

bool su_exit(void) {
    struct kevent event;
    struct timespec now = {0}, timeout = {30, 0};
    if (kevent(job->queue, NULL, 0, &event, 1, &now) != 0) return false;
    job->ready = true;
    // An exit alone is ambiguous. The client might have timed out or crashed
    // before seeing readiness. Require a reply on this request's reply port.
    dispatch_semaphore_t confirmed = dispatch_semaphore_create(0);
    xpc_dictionary_set_uint64(job->reply, "status", 1);
    xpc_dictionary_set_double(job->reply, "expires", NSProcessInfo.processInfo.systemUptime + 5);
    xpc_connection_send_message_with_reply(job->peer, job->reply, NULL, ^(xpc_object_t ack) {
        if (xpc_get_type(ack) == XPC_TYPE_DICTIONARY &&
            xpc_dictionary_get_bool(ack, "quit")) dispatch_semaphore_signal(confirmed);
    });
    if (dispatch_semaphore_wait(confirmed, dispatch_time(DISPATCH_TIME_NOW, 5 * NSEC_PER_SEC))) return false;
    job->exited = kevent(job->queue, NULL, 0, &event, 1, &timeout) == 1 &&
        !(event.flags & EV_ERROR) && (event.fflags & NOTE_EXIT);
    return job->exited;
}

uint64_t su_launch(bool original) {
    NSData *hash = validated(job->host, job->requirement)[(__bridge id)kSecCodeInfoUnique];
    if (![hash isEqual:(original ? job->original : job->candidate)]) return 0;
    job->launched = true;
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
    if (dispatch_semaphore_wait(done, dispatch_time(DISPATCH_TIME_NOW, 30 * NSEC_PER_SEC))) return 2;
    return outcome;
}

static uint64_t handle(xpc_object_t message) {
    size_t m = 0, n = 0;
    const void *manifest = xpc_dictionary_get_data(message, "manifest", &m);
    const void *archive = xpc_dictionary_get_data(message, "archive", &n);
    if (!m || !n || m > 1048576 || n > 134217728 || xpc_dictionary_get_count(message) != 2) return 0;
    struct kevent watch;
    EV_SET(&watch, xpc_connection_get_pid(job->peer), EVFILT_PROC, EV_ADD | EV_ONESHOT, NOTE_EXIT, 0, NULL);
    if (kevent(job->queue, &watch, 1, NULL, 0, NULL)) return 0;
    SecCodeRef sender = NULL;
    if (SecCodeCreateWithXPCMessage(message, 0, &sender)) return 0;
    CFURLRef path = NULL;
    OSStatus error = SecCodeCheckValidity(sender, 0, job->requirement);
    if (!error) error = SecCodeCopyPath(sender, 0, &path);
    CFDictionaryRef raw = NULL;
    if (!error) error = SecCodeCopySigningInformation(sender, kSecCSSigningInformation, &raw);
    CFRelease(sender);
    if (error) {
        if (path) CFRelease(path);
        return 0;
    }
    NSDictionary *running = CFBridgingRelease(raw);
    NSURL *host = CFBridgingRelease(path);
    NSString *nested = [host.path stringByAppendingPathComponent:@"Contents/XPCServices/Installer.xpc"];
    char physical[PATH_MAX];
    if (!realpath(nested.fileSystemRepresentation, physical) || strcmp(physical, nested.fileSystemRepresentation) ||
        ![nested isEqual:NSBundle.mainBundle.bundlePath]) {
        return 0;
    }
    NSDictionary *signedHost = validated(host, job->requirement);
    NSDictionary *info = signedHost[(__bridge id)kSecCodeInfoPList];
    NSData *metadata = json(bundle(host, signedHost));
    if (![info[@"BloodUpdate"] isKindOfClass:NSDictionary.class]) return 0;
    NSData *policy = json(info[@"BloodUpdate"]);
    if (!metadata || !policy) return 0;
    struct stat st;
    if (!geteuid() || lstat(host.path.fileSystemRepresentation, &st) || !S_ISDIR(st.st_mode) || st.st_uid != geteuid() ||
        access(host.URLByDeletingLastPathComponent.path.fileSystemRepresentation, W_OK | X_OK)) return 2;
    job->host = host;
    job->original = signedHost[(__bridge id)kSecCodeInfoUnique];
    if (![job->original isEqual:running[(__bridge id)kSecCodeInfoUnique]]) return 0;
    uint64_t result = su_install(metadata.bytes, metadata.length, policy.bytes, policy.length, manifest, m, archive, n);
    // A post-exit refusal before exchange can still restart the authenticated original.
    if (job->exited && !job->launched && unchanged()) su_launch(true);
    return result;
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
                Job current = {.peer=peer, .reply=reply, .queue=kqueue()};
                job = &current;
                id activity = [NSProcessInfo.processInfo beginActivityWithOptions:NSActivityUserInitiated reason:@"Install update"];
                uint64_t status = 0;
                if (current.queue >= 0 && !SecRequirementCreateWithString((__bridge CFStringRef)rule, 0, &current.requirement))
                    status = handle(message);
                if (!current.ready) respond(status);
                if (current.queue >= 0) close(current.queue);
                if (current.requirement) CFRelease(current.requirement);
                job = NULL;
                [NSProcessInfo.processInfo endActivity:activity];
            }
        });
        xpc_connection_activate(peer);
    }
}

int main(void) { xpc_main(connectPeer); }
