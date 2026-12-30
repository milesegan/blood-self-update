#import <AppKit/AppKit.h>
#import "fixture.h"
#import "peer.h"

// Simulate a client that disappears before accepting the ready reply.
static int abandonHandoff(void) {
    NSBundle *app = NSBundle.mainBundle;
    NSString *name = [app.bundleIdentifier stringByAppendingString:@".installer"];
    NSString *rule = peerRule(name);
    xpc_connection_t service = xpc_connection_create(name.UTF8String, NULL);
    if (!service || !rule || xpc_connection_set_peer_code_signing_requirement(service, rule.UTF8String)) return 1;
    xpc_connection_set_event_handler(service, ^(xpc_object_t event) { (void)event; });
    xpc_connection_activate(service);
    xpc_object_t request = xpc_dictionary_create_empty();
    NSData *manifest = [NSData dataWithContentsOfFile:[app pathForResource:@"feed" ofType:@"json"]];
    NSData *archive = [NSData dataWithContentsOfFile:[app pathForResource:@"payload" ofType:@"tar.gz"]];
    if (!manifest || !archive) return 1;
    xpc_dictionary_set_data(request, "manifest", manifest.bytes, manifest.length);
    xpc_dictionary_set_data(request, "archive", archive.bytes, archive.length);
    xpc_object_t reply = xpc_connection_send_message_with_reply_sync(service, request);
    return xpc_get_type(reply) == XPC_TYPE_DICTIONARY && xpc_dictionary_get_uint64(reply, "status") == 1 ? 9 : 1;
}

int main(void) {
    @autoreleasepool {
        [NSApplication sharedApplication];
        NSDictionary *info = NSBundle.mainBundle.infoDictionary;
        NSString *state = [NSTemporaryDirectory() stringByAppendingPathComponent:@"fixture-state"];
        if ([info[@"CFBundleVersion"] isEqual:@"11"]) {
            NSString *saved = [NSString stringWithContentsOfFile:state encoding:NSUTF8StringEncoding error:nil];
            if (![saved isEqual:@"draft 42"]) return 3;
            NSString *marker = [state stringByAppendingString:@".restored"];
            if (![NSFileManager.defaultManager moveItemAtPath:state toPath:marker error:nil]) return 4;
            [NSThread sleepForTimeInterval:2];
            return [NSFileManager.defaultManager removeItemAtPath:marker error:nil] ? 0 : 5;
        }
        if (getenv("BLOOD_FIXTURE_ABANDON")) return abandonHandoff();
        if (![NSFileManager.defaultManager createFileAtPath:state contents:[@"draft 42" dataUsingEncoding:NSUTF8StringEncoding]
                                               attributes:nil]) return 5;
        puts(state.fileSystemRepresentation);
        fflush(stdout);
        uint64_t status = fixture_update();
        fprintf(stderr, "handoff %llu\n", status);
        if (status == 1 && getenv("BLOOD_FIXTURE_CANCEL")) {
            // Stay alive beyond the installer's quit deadline.
            [NSThread sleepForTimeInterval:32];
            [NSFileManager.defaultManager removeItemAtPath:state error:nil];
            return 8;
        }
        if (status == 1) return 0;
        [NSFileManager.defaultManager removeItemAtPath:state error:nil];
        return status == 2 ? 7 : 6;
    }
}
