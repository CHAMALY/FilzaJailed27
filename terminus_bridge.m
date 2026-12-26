#import "terminus_bridge.h"

#import <Foundation/Foundation.h>
#import <fcntl.h>
#import <sys/sysctl.h>
#import <unistd.h>

#import "terminus/krw/krw.h"
#import "terminus/krw/sandbox_token.h"

extern int64_t sandbox_extension_consume(const char *token);

static NSString *SysctlString(const char *name) {
    char value[128] = {0};
    size_t size = sizeof value - 1;
    if (sysctlbyname(name, value, &size, NULL, 0) != 0) return nil;
    return @(value);
}

static NSURL *StateURL(NSString *name) {
    NSURL *documents = [NSFileManager.defaultManager
        URLsForDirectory:NSDocumentDirectory inDomains:NSUserDomainMask]
        .firstObject;
    return [documents URLByAppendingPathComponent:name];
}

// Tokens are keyed to the boot they were issued in.
static NSString *BootIdentity(void) {
    NSString *session = SysctlString("kern.bootsessionuuid");
    if (session.length) return session;
    struct timeval boot = {0};
    size_t size = sizeof boot;
    if (sysctlbyname("kern.boottime", &boot, &size, NULL, 0) != 0) return nil;
    return [NSString stringWithFormat:@"boot-%ld", (long)boot.tv_sec];
}

// One-line outcome in Documents/terminus_status.txt, readable from Filza
// itself when no console is attached.
static NSString *gLastStatus;

const char *terminus_last_status(void) {
    @synchronized ([NSFileManager class]) {
        return gLastStatus.UTF8String;
    }
}

static void RecordStatus(NSString *status) {
    NSLog(@"[Terminus] %@", status);
    @synchronized ([NSFileManager class]) {
        gLastStatus = [NSString stringWithFormat:@"%@ %@: %@",
            SysctlString("hw.machine") ?: @"?",
            SysctlString("kern.osversion") ?: @"?", status];
    }
    NSString *line = [NSString stringWithFormat:@"%@ %@ %@ %@\n", [NSDate date],
        SysctlString("hw.machine") ?: @"?", SysctlString("kern.osversion") ?: @"?",
        status];
    [line writeToURL:StateURL(@"terminus_status.txt") atomically:YES
            encoding:NSUTF8StringEncoding error:nil];
}

static BOOL CanWriteOutsideContainer(void) {
    int fd = open("/var/mobile/.sbx_check", O_WRONLY | O_CREAT | O_TRUNC, 0644);
    if (fd < 0) return NO;
    close(fd);
    unlink("/var/mobile/.sbx_check");
    return YES;
}

static BOOL ConsumeTokens(NSDictionary<NSString *, NSString *> *tokens) {
    BOOL any = NO;
    for (NSString *path in tokens) {
        int64_t handle = sandbox_extension_consume(tokens[path].UTF8String);
        NSLog(@"[Terminus] consume %@ -> handle %lld", path, handle);
        any = any || handle >= 0;
    }
    return any && CanWriteOutsideContainer();
}

bool terminus_os_supported(void) {
    NSString *build = SysctlString("kern.osversion");
    return [build hasPrefix:@"24A"] || [build hasPrefix:@"24B"];
}

bool terminus_consume_cached_tokens(void) {
    NSDictionary *cache =
        [NSDictionary dictionaryWithContentsOfURL:StateURL(@".terminus_tokens")];
    NSString *boot = BootIdentity();
    NSDictionary *tokens = cache[@"tokens"];
    if (!boot.length || ![cache[@"boot"] isEqual:boot] ||
        ![tokens isKindOfClass:NSDictionary.class] || !tokens.count) {
        return false;
    }
    BOOL escaped = ConsumeTokens(tokens);
    if (escaped) RecordStatus(@"OK: cached sandbox tokens consumed");
    else NSLog(@"[Terminus] cached tokens rejected");
    return escaped;
}

// A run that takes the device down never reaches the cleanup below, so its
// marker survives into the next boot. Two such runs in a row turn the exploit
// off until the user deletes Documents/.terminus_attempts. A marker left in
// the same boot only means the app was closed or killed while it was working
// (the KASLR step alone can take a minute); that is harmless and never locks.
static const NSInteger kMaximumPanics = 2;

// Right after a boot the system is still starting daemons and paging; the
// kernel-stack groom and the ANE loads are unreliable until that settles.
static const double kBootCooldownSeconds = 90;
static const double kRetryCooldownSeconds = 45;

static double SecondsSinceBoot(void) {
    struct timeval boot = {0};
    size_t size = sizeof boot;
    if (sysctlbyname("kern.boottime", &boot, &size, NULL, 0) != 0 ||
        boot.tv_sec <= 0) return 1e9;
    return [NSDate date].timeIntervalSince1970 - (double)boot.tv_sec;
}

static NSString *const kRebootHint =
    @"\nThis failed more than once. Reboot the device, wait about two "
    @"minutes after unlocking, then open the app again.";

// Consecutive failed runs of this build; a success clears it.
static NSInteger NoteFailure(BOOL failed) {
    NSURL *url = StateURL(@".terminus_failures");
    if (!failed) {
        [NSFileManager.defaultManager removeItemAtURL:url error:nil];
        return 0;
    }
    NSInteger count = [[NSString stringWithContentsOfURL:url
        encoding:NSUTF8StringEncoding error:nil] integerValue] + 1;
    [[NSString stringWithFormat:@"%ld\n", (long)count] writeToURL:url
        atomically:YES encoding:NSUTF8StringEncoding error:nil];
    return count;
}

int terminus_sandbox_escape(void) {
    @autoreleasepool {
        // "<panics> <build stamp> <boot>": a new build of the tweak starts
        // from zero, so an update is never locked out by an older build.
        NSURL *attemptsURL = StateURL(@".terminus_attempts");
        NSString *stamp = @(__DATE__ "_" __TIME__);
        stamp = [stamp stringByReplacingOccurrencesOfString:@" " withString:@"_"];
        NSArray<NSString *> *saved = [[[NSString
            stringWithContentsOfURL:attemptsURL encoding:NSUTF8StringEncoding
                              error:nil] stringByTrimmingCharactersInSet:
                NSCharacterSet.whitespaceAndNewlineCharacterSet]
            componentsSeparatedByString:@" "];
        NSString *bootTag = [BootIdentity() ?: @"-"
            stringByReplacingOccurrencesOfString:@" " withString:@"_"];
        NSInteger panics = 0;
        if (saved.count == 3 && [saved[1] isEqual:stamp]) {
            panics = saved[0].integerValue +
                ([saved[2] isEqual:bootTag] ? 0 : 1);
        }
        if (panics >= kMaximumPanics) {
            RecordStatus([NSString stringWithFormat:
                @"disabled: the device restarted during the exploit %ld times "
                @"in a row. Delete Documents/.terminus_attempts to try again.",
                (long)panics]);
            return -10;
        }
        void (^arm)(BOOL) = ^(BOOL armed) {
            if (armed) {
                [[NSString stringWithFormat:@"%ld %@ %@\n", (long)panics,
                    stamp, bootTag] writeToURL:attemptsURL atomically:YES
                             encoding:NSUTF8StringEncoding error:nil];
            } else {
                [NSFileManager.defaultManager removeItemAtURL:attemptsURL
                                                        error:nil];
            }
        };
        // A run that was cut short (app closed or killed) leaves gigabytes
        // of just-freed memory behind, and the kernel-stack groom of the next
        // run then often finds no memory pressure to work with. On the
        // iPad M5, relaunches within 20 s of a killed run mostly found no
        // kernel stack at all; runs spaced a minute apart mostly passed.
        NSDate *lastStart = [[NSFileManager.defaultManager
            attributesOfItemAtPath:attemptsURL.path error:nil]
            fileModificationDate];
        double sinceLast = lastStart ? -lastStart.timeIntervalSinceNow : 1e9;
        if (sinceLast >= 0 && sinceLast < kRetryCooldownSeconds) {
            NSLog(@"[Terminus] previous run started %.0f s ago and did not "
                  @"finish; waiting %.0f s", sinceLast,
                  kRetryCooldownSeconds - sinceLast);
            usleep((useconds_t)((kRetryCooldownSeconds - sinceLast) * 1e6));
        }
        double sinceBoot = SecondsSinceBoot();
        if (sinceBoot < kBootCooldownSeconds) {
            NSLog(@"[Terminus] %.0f s since boot; waiting %.0f s for the "
                  @"system to settle", sinceBoot,
                  kBootCooldownSeconds - sinceBoot);
            usleep((useconds_t)((kBootCooldownSeconds - sinceBoot) * 1e6));
        }
        arm(YES);

        // Closing the app during the kernelcache download is not a crash:
        // the counter is off for exactly that phase.
        krw_log_block_t logger = ^(NSString *line) {
            NSLog(@"[Terminus] %@", line);
            if ([line containsString:@"KASLR KERNELCACHE downloading"]) {
                arm(NO);
            } else if ([line containsString:@"KASLR KERNELCACHE downloaded"] ||
                       [line containsString:@"KASLR KERNELCACHE download failed"]) {
                arm(YES);
            }
        };
        int status = krw_init(logger);
        if (status == KRWStatusSlideStaged) status = krw_init(logger);
        if (status != KRWStatusOK) {
            NSString *build = SysctlString("kern.osversion") ?: @"";
            unichar last = build.length ?
                [build characterAtIndex:build.length - 1] : 0;
            // Beta builds end in a lowercase letter; their ANE driver is laid
            // out differently and has no carrier.
            NSString *hint = (last >= 'a' && last <= 'z') ?
                @"\nThis is a beta build. Only the 27.0-27.2.1 releases are "
                @"supported." : @"";
            // A reboot does not help a build without support or a download
            // that fails.
            NSString *reason = krw_last_error() ?: @"";
            BOOL retryable = !hint.length && ![reason hasPrefix:@"KPF:"] &&
                ![reason containsString:@"kernelcache"];
            if (NoteFailure(retryable) >= 2) hint = kRebootHint;
            RecordStatus([NSString stringWithFormat:
                @"krw_init failed (%d): %@%@", status, reason, hint]);
            // A clean refusal (unsupported geometry, no network for the
            // kernelcache, ...) is not a crash.
            [NSFileManager.defaultManager removeItemAtURL:attemptsURL error:nil];
            return -1;
        }

        NSString *failure = nil;
        NSDictionary<NSString *, NSString *> *tokens = krw_sandbox_issue_tokens(
            @[@"/", @"/private/var"], logger, &failure);
        int closed = krw_deinit();
        NSLog(@"[Terminus] krw_deinit=%d", closed);
        [NSFileManager.defaultManager removeItemAtURL:attemptsURL error:nil];
        if (!tokens.count) {
            RecordStatus([NSString stringWithFormat:@"no sandbox tokens: %@%@",
                failure ?: @"unknown",
                NoteFailure(YES) >= 2 ? kRebootHint : @""]);
            return -2;
        }

        NSString *boot = BootIdentity();
        if (boot.length) {
            [@{@"boot": boot, @"tokens": tokens}
                writeToURL:StateURL(@".terminus_tokens") atomically:YES];
        }
        BOOL escaped = ConsumeTokens(tokens);
        NoteFailure(!escaped);
        RecordStatus(escaped ? @"OK: sandbox tokens consumed" :
            @"tokens issued but the sandbox is still closed");
        return escaped ? 0 : -3;
    }
}
