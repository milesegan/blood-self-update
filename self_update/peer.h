#import <Foundation/Foundation.h>
#import <Security/Security.h>
#import <xpc/xpc.h>

// Take the team from our own code signature, never from a request or Info.plist.
static NSString *peerRule(NSString *identifier) {
    SecCodeRef code = NULL;
    CFDictionaryRef info = NULL;
    if (SecCodeCopySelf(0, &code)) return nil;
    OSStatus status = SecCodeCopySigningInformation(code, kSecCSSigningInformation, &info);
    CFRelease(code);
    if (status) return nil;
    NSDictionary *fields = CFBridgingRelease(info);
    NSString *team = fields[(__bridge id)kSecCodeInfoTeamIdentifier];
    NSCharacterSet *invalid = [[NSCharacterSet characterSetWithCharactersInString:
        @"ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789.-"] invertedSet];
    if (!identifier.length || !team.length || [identifier rangeOfCharacterFromSet:invalid].location != NSNotFound ||
        [team rangeOfCharacterFromSet:invalid].location != NSNotFound) return nil;
    return [NSString stringWithFormat:
        @"anchor apple generic and identifier \"%@\" and certificate leaf[subject.OU] = \"%@\""
        @" and certificate 1[field.1.2.840.113635.100.6.2.6] exists"
        @" and certificate leaf[field.1.2.840.113635.100.6.1.13] exists", identifier, team];
}
