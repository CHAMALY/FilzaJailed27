#import "bundleid.h"

#import <UIKit/UIKit.h>
#import <objc/runtime.h>

#include <dlfcn.h>
#include <errno.h>
#include <fcntl.h>
#include <limits.h>
#include <stdlib.h>
#include <string.h>
#include <sys/stat.h>
#include <unistd.h>

#pragma mark - minizip (statically linked in Filza, resolved at runtime)

typedef void *bid_zipFile;

static bid_zipFile (*bid_zipOpen64)(const char *, int);
static int (*bid_zipOpenNewFileInZip64)(bid_zipFile, const char *, const void *,
                                        const void *, unsigned, const void *,
                                        unsigned, const char *, int, int, int);
static int (*bid_zipWriteInFileInZip)(bid_zipFile, const void *, unsigned);
static int (*bid_zipCloseFileInZip)(bid_zipFile);
static int (*bid_zipClose)(bid_zipFile, const char *);

static BOOL BIDLoadMinizip(void) {
    static BOOL loaded = NO;
    static BOOL tried = NO;
    if (tried) return loaded;
    tried = YES;
    bid_zipOpen64 = (bid_zipFile (*)(const char *, int))dlsym(RTLD_DEFAULT, "zipOpen64");
    bid_zipOpenNewFileInZip64 = (int (*)(bid_zipFile, const char *, const void *, const void *,
        unsigned, const void *, unsigned, const char *, int, int, int))
        dlsym(RTLD_DEFAULT, "zipOpenNewFileInZip64");
    bid_zipWriteInFileInZip = (int (*)(bid_zipFile, const void *, unsigned))
        dlsym(RTLD_DEFAULT, "zipWriteInFileInZip");
    bid_zipCloseFileInZip = (int (*)(bid_zipFile))dlsym(RTLD_DEFAULT, "zipCloseFileInZip");
    bid_zipClose = (int (*)(bid_zipFile, const char *))dlsym(RTLD_DEFAULT, "zipClose");
    loaded = bid_zipOpen64 && bid_zipOpenNewFileInZip64 && bid_zipWriteInFileInZip &&
             bid_zipCloseFileInZip && bid_zipClose;
    if (!loaded) NSLog(@"[BundleID] minizip symbols not found");
    return loaded;
}

#pragma mark - Paths

static NSString *BIDOutputDirectory(void) {
    NSString *documents = [NSSearchPathForDirectoriesInDomains(NSDocumentDirectory,
        NSUserDomainMask, YES) firstObject];
    NSString *directory = [documents stringByAppendingPathComponent:@"BundleID"];
    [[NSFileManager defaultManager] createDirectoryAtPath:directory
                             withIntermediateDirectories:YES attributes:nil error:nil];
    return directory;
}

#pragma mark - Installed apps

// Read straight off the filesystem: LSApplicationProxy answers nil without the
// matching entitlement, even with the sandbox opened.
static NSArray<NSDictionary *> *BIDScanApps(void) {
    NSFileManager *fm = [NSFileManager defaultManager];
    NSMutableArray<NSDictionary *> *apps = [NSMutableArray array];

    void (^addApp)(NSString *) = ^(NSString *appPath) {
        NSDictionary *info = [NSDictionary dictionaryWithContentsOfFile:
            [appPath stringByAppendingPathComponent:@"Info.plist"]];
        if (![info isKindOfClass:[NSDictionary class]]) return;
        NSString *identifier = info[@"CFBundleIdentifier"];
        if (![identifier isKindOfClass:[NSString class]] || identifier.length == 0) return;
        NSString *name = info[@"CFBundleDisplayName"];
        if (![name isKindOfClass:[NSString class]] || name.length == 0) name = info[@"CFBundleName"];
        if (![name isKindOfClass:[NSString class]] || name.length == 0) name = appPath.lastPathComponent;
        NSString *version = info[@"CFBundleShortVersionString"];
        if (![version isKindOfClass:[NSString class]]) version = @"";
        [apps addObject:@{@"name": name, @"id": identifier, @"path": appPath, @"version": version}];
    };

    NSString *containerRoot = @"/var/containers/Bundle/Application";
    for (NSString *uuid in [fm contentsOfDirectoryAtPath:containerRoot error:nil]) {
        NSString *uuidPath = [containerRoot stringByAppendingPathComponent:uuid];
        for (NSString *item in [fm contentsOfDirectoryAtPath:uuidPath error:nil]) {
            if ([item hasSuffix:@".app"]) addApp([uuidPath stringByAppendingPathComponent:item]);
        }
    }
    for (NSString *item in [fm contentsOfDirectoryAtPath:@"/Applications" error:nil]) {
        if ([item hasSuffix:@".app"]) addApp([@"/Applications" stringByAppendingPathComponent:item]);
    }

    return [apps sortedArrayUsingComparator:^NSComparisonResult(NSDictionary *a, NSDictionary *b) {
        return [a[@"name"] localizedStandardCompare:b[@"name"]];
    }];
}

static NSString *BIDDataContainer(NSString *bundleId) {
    NSString *root = @"/var/mobile/Containers/Data/Application";
    for (NSString *uuid in [[NSFileManager defaultManager] contentsOfDirectoryAtPath:root
                                                                               error:nil]) {
        NSString *path = [root stringByAppendingPathComponent:uuid];
        NSDictionary *meta = [NSDictionary dictionaryWithContentsOfFile:
            [path stringByAppendingPathComponent:
                @".com.apple.mobile_container_manager.metadata.plist"]];
        if ([meta[@"MCMMetadataIdentifier"] isEqual:bundleId]) return path;
    }
    return nil;
}

#pragma mark - Identifier rewriting

static BOOL BIDIsValidIdentifier(NSString *identifier) {
    if (![identifier isKindOfClass:[NSString class]] || identifier.length < 3 ||
        identifier.length > 200) return NO;
    NSRegularExpression *pattern = [NSRegularExpression
        regularExpressionWithPattern:@"^[A-Za-z0-9][A-Za-z0-9-]*(\\.[A-Za-z0-9-]+)+$"
                             options:0 error:nil];
    return [pattern numberOfMatchesInString:identifier options:0
                                      range:NSMakeRange(0, identifier.length)] == 1;
}

// True for values that may be bundle identifiers: dotted, no spaces or slashes.
static BOOL BIDLooksLikeIdentifier(id value) {
    if (![value isKindOfClass:[NSString class]]) return NO;
    NSString *string = value;
    if (string.length < 3 || string.length > 255) return NO;
    if ([string rangeOfCharacterFromSet:
            [NSCharacterSet characterSetWithCharactersInString:@" /\\\n\t"]].location != NSNotFound)
        return NO;
    return [string containsString:@"."];
}

static NSString *BIDRemapIdentifier(NSString *value, NSString *oldId, NSString *newId) {
    if ([value isEqualToString:oldId]) return newId;
    NSString *prefix = [oldId stringByAppendingString:@"."];
    if ([value hasPrefix:prefix]) {
        return [newId stringByAppendingString:[value substringFromIndex:prefix.length]];
    }
    return value;
}

// Recursively remaps the old identifier (and every identifier built on top of
// it: extensions, watch app, companion keys) inside a plist tree.
static id BIDRemapValue(id value, NSString *oldId, NSString *newId) {
    if ([value isKindOfClass:[NSString class]]) {
        return BIDLooksLikeIdentifier(value) ? BIDRemapIdentifier(value, oldId, newId) : value;
    }
    if ([value isKindOfClass:[NSDictionary class]]) {
        NSMutableDictionary *out = [NSMutableDictionary dictionary];
        [(NSDictionary *)value enumerateKeysAndObjectsUsingBlock:^(id key, id object, BOOL *stop) {
            out[key] = BIDRemapValue(object, oldId, newId);
        }];
        return out;
    }
    if ([value isKindOfClass:[NSArray class]]) {
        NSMutableArray *out = [NSMutableArray array];
        for (id item in (NSArray *)value) [out addObject:BIDRemapValue(item, oldId, newId)];
        return out;
    }
    return value;
}

// Rewritten plist bytes, or nil when this plist does not carry the identifier
// and can be copied untouched.
static NSData *BIDRewrittenPlistData(NSString *plistPath, NSString *oldId,
                                     NSString *newId, BOOL isMainApp) {
    NSDictionary *info = [NSDictionary dictionaryWithContentsOfFile:plistPath];
    if (![info isKindOfClass:[NSDictionary class]]) return nil;

    NSString *current = info[@"CFBundleIdentifier"];
    NSString *prefix = [oldId stringByAppendingString:@"."];
    BOOL affected = isMainApp ||
        ([current isKindOfClass:[NSString class]] &&
         ([current isEqualToString:oldId] || [current hasPrefix:prefix]));
    if (!affected) return nil;

    NSDictionary *rewritten = BIDRemapValue(info, oldId, newId);
    NSMutableDictionary *out = [rewritten mutableCopy];
    out[@"CFBundleIdentifier"] = isMainApp
        ? newId
        : BIDRemapIdentifier(current, oldId, newId);
    return [NSPropertyListSerialization dataWithPropertyList:out
                                                      format:NSPropertyListBinaryFormat_v1_0
                                                     options:0 error:nil];
}

#pragma mark - Archive writing

static BOOL BIDZipDirEntry(bid_zipFile zip, NSString *entry) {
    NSString *name = [entry hasSuffix:@"/"] ? entry : [entry stringByAppendingString:@"/"];
    if (bid_zipOpenNewFileInZip64(zip, name.UTF8String, NULL, NULL, 0, NULL, 0, NULL, 0, 0, 0) != 0)
        return NO;
    bid_zipCloseFileInZip(zip);
    return YES;
}

static BOOL BIDZipBuffer(bid_zipFile zip, NSString *entry, NSData *data) {
    if (bid_zipOpenNewFileInZip64(zip, entry.UTF8String, NULL, NULL, 0, NULL, 0, NULL, 8, -1, 0) != 0)
        return NO;
    if (data.length && bid_zipWriteInFileInZip(zip, data.bytes, (unsigned)data.length) != 0) {
        bid_zipCloseFileInZip(zip);
        return NO;
    }
    bid_zipCloseFileInZip(zip);
    return YES;
}

static BOOL BIDZipFileEntry(bid_zipFile zip, NSString *entry, NSString *path) {
    struct stat info;
    if (lstat(path.fileSystemRepresentation, &info) != 0) return NO;
    if (S_ISLNK(info.st_mode)) {
        char resolved[PATH_MAX];
        if (!realpath(path.fileSystemRepresentation, resolved)) return NO;
        path = [NSString stringWithUTF8String:resolved];
        if (stat(path.fileSystemRepresentation, &info) != 0) return NO;
    }
    if (!S_ISREG(info.st_mode)) return NO;

    // Already compressed media is stored; small files are deflated.
    BOOL store = info.st_size > (4 * 1024 * 1024);
    int method = store ? 0 : 8;
    if (bid_zipOpenNewFileInZip64(zip, entry.UTF8String, NULL, NULL, 0, NULL, 0, NULL,
                                  method, store ? 0 : -1,
                                  info.st_size > 0xFFFFFFFFULL ? 1 : 0) != 0)
        return NO;

    int fd = open(path.fileSystemRepresentation, O_RDONLY);
    if (fd < 0) { bid_zipCloseFileInZip(zip); return NO; }
    const size_t chunk = 1u << 20;
    void *buffer = malloc(chunk);
    BOOL ok = buffer != NULL;
    while (ok) {
        ssize_t got = read(fd, buffer, chunk);
        if (got < 0) {
            if (errno == EINTR) continue;
            ok = NO;
            break;
        }
        if (got == 0) break;
        if (bid_zipWriteInFileInZip(zip, buffer, (unsigned)got) != 0) { ok = NO; break; }
    }
    free(buffer);
    close(fd);
    bid_zipCloseFileInZip(zip);
    return ok;
}

static BOOL BIDSkipEntry(NSString *relativePath) {
    NSString *name = relativePath.lastPathComponent;
    return [name isEqualToString:@"_CodeSignature"] ||
           [name isEqualToString:@"SC_Info"] ||
           [name isEqualToString:@"embedded.mobileprovision"] ||
           [name isEqualToString:@".DS_Store"];
}

static BOOL BIDIsBundlePath(NSString *path) {
    NSString *extension = path.pathExtension;
    return [extension isEqualToString:@"app"] || [extension isEqualToString:@"appex"] ||
           [extension isEqualToString:@"bundle"];
}

static BOOL BIDArchiveBundle(bid_zipFile zip, NSString *rootPath, NSString *appName,
                             NSString *oldId, NSString *newId,
                             void (^progress)(NSString *), NSUInteger *counter) {
    NSFileManager *fm = [NSFileManager defaultManager];
    NSString *payloadRoot = [NSString stringWithFormat:@"Payload/%@", appName];
    NSMutableArray<NSString *> *pending = [NSMutableArray arrayWithObject:@""];

    while (pending.count) {
        NSString *relative = pending.lastObject;
        [pending removeLastObject];

        NSString *full = relative.length
            ? [rootPath stringByAppendingPathComponent:relative] : rootPath;
        NSString *entry = relative.length
            ? [payloadRoot stringByAppendingPathComponent:relative] : payloadRoot;

        BOOL isDirectory = NO;
        if (![fm fileExistsAtPath:full isDirectory:&isDirectory]) continue;

        if (isDirectory) {
            if (!BIDZipDirEntry(zip, entry)) return NO;
            for (NSString *child in [fm contentsOfDirectoryAtPath:full error:nil]) {
                NSString *childRelative = relative.length
                    ? [relative stringByAppendingPathComponent:child] : child;
                if (BIDSkipEntry(childRelative)) continue;
                [pending addObject:childRelative];
            }
        } else {
            NSString *name = relative.lastPathComponent;
            NSData *rewritten = nil;
            if ([name isEqualToString:@"Info.plist"]) {
                BOOL isMain = [relative isEqualToString:@"Info.plist"];
                BOOL parentIsBundle = BIDIsBundlePath([full stringByDeletingLastPathComponent]);
                if (isMain || parentIsBundle) {
                    rewritten = BIDRewrittenPlistData(full, oldId, newId, isMain);
                }
            }
            BOOL written = rewritten ? BIDZipBuffer(zip, entry, rewritten)
                                     : BIDZipFileEntry(zip, entry, full);
            if (!written) return NO;
        }

        (*counter)++;
        if (progress && (*counter % 200) == 0) {
            progress([NSString stringWithFormat:@"Packing %lu entries…",
                      (unsigned long)*counter]);
        }
    }
    return YES;
}

static NSString *BIDBuildIPA(NSString *appPath, NSString *newId, NSError **error,
                             void (^progress)(NSString *)) {
    NSDictionary *info = [NSDictionary dictionaryWithContentsOfFile:
        [appPath stringByAppendingPathComponent:@"Info.plist"]];
    NSString *oldId = info[@"CFBundleIdentifier"];
    if (![oldId isKindOfClass:[NSString class]] || oldId.length == 0) {
        if (error) *error = [NSError errorWithDomain:@"BundleID" code:1 userInfo:@{
            NSLocalizedDescriptionKey: @"This bundle has no readable CFBundleIdentifier."}];
        return nil;
    }
    if (!BIDLoadMinizip()) {
        if (error) *error = [NSError errorWithDomain:@"BundleID" code:2 userInfo:@{
            NSLocalizedDescriptionKey: @"The zip engine inside Filza is not reachable."}];
        return nil;
    }

    NSString *appName = appPath.lastPathComponent;
    NSCharacterSet *forbidden = [NSCharacterSet characterSetWithCharactersInString:@"/ :"];
    NSString *safeIdentifier = [[newId componentsSeparatedByCharactersInSet:forbidden]
        componentsJoinedByString:@"-"];
    NSString *output = [BIDOutputDirectory() stringByAppendingPathComponent:
        [NSString stringWithFormat:@"%@-%@.ipa", safeIdentifier, appName]];

    progress(@"Opening archive…");
    bid_zipFile zip = bid_zipOpen64(output.fileSystemRepresentation, 0);
    if (!zip) {
        if (error) *error = [NSError errorWithDomain:@"BundleID" code:3 userInfo:@{
            NSLocalizedDescriptionKey: @"Could not create the .ipa (no space or no write access)."}];
        return nil;
    }

    NSUInteger counter = 0;
    BOOL ok = BIDArchiveBundle(zip, appPath, appName, oldId, newId, progress, &counter);
    bid_zipClose(zip, NULL);

    if (!ok) {
        [[NSFileManager defaultManager] removeItemAtPath:output error:nil];
        if (error) *error = [NSError errorWithDomain:@"BundleID" code:4 userInfo:@{
            NSLocalizedDescriptionKey: @"The bundle could not be written completely. "
                                        @"Check the free space and try again."}];
        return nil;
    }
    return output;
}

#pragma mark - Shared UI

static UIViewController *BIDTopViewController(void) {
    UIWindow *window = nil;
    for (UIScene *scene in UIApplication.sharedApplication.connectedScenes) {
        if (![scene isKindOfClass:[UIWindowScene class]]) continue;
        for (UIWindow *candidate in ((UIWindowScene *)scene).windows) {
            if (candidate.isKeyWindow) { window = candidate; break; }
            if (!window) window = candidate;
        }
        if (window.isKeyWindow) break;
    }
    UIViewController *top = window.rootViewController;
    while (top.presentedViewController) top = top.presentedViewController;
    return top;
}

@interface BIDProgressViewController : UIViewController
- (void)setStage:(NSString *)stage;
@end

@implementation BIDProgressViewController {
    UILabel *_stageLabel;
    UIActivityIndicatorView *_spinner;
}

- (void)viewDidLoad {
    [super viewDidLoad];
    self.view.backgroundColor = UIColor.systemBackgroundColor;
    self.modalPresentationStyle = UIModalPresentationFormSheet;

    _spinner = [[UIActivityIndicatorView alloc]
        initWithActivityIndicatorStyle:UIActivityIndicatorViewStyleLarge];
    _spinner.translatesAutoresizingMaskIntoConstraints = NO;
    [_spinner startAnimating];
    [self.view addSubview:_spinner];

    _stageLabel = [UILabel new];
    _stageLabel.translatesAutoresizingMaskIntoConstraints = NO;
    _stageLabel.numberOfLines = 3;
    _stageLabel.textAlignment = NSTextAlignmentCenter;
    _stageLabel.font = [UIFont preferredFontForTextStyle:UIFontTextStyleSubheadline];
    _stageLabel.text = @"Working…";
    [self.view addSubview:_stageLabel];

    [NSLayoutConstraint activateConstraints:@[
        [_spinner.centerXAnchor constraintEqualToAnchor:self.view.centerXAnchor],
        [_spinner.topAnchor constraintEqualToAnchor:self.view.topAnchor constant:44],
        [_stageLabel.topAnchor constraintEqualToAnchor:_spinner.bottomAnchor constant:22],
        [_stageLabel.leadingAnchor constraintEqualToAnchor:self.view.leadingAnchor constant:18],
        [_stageLabel.trailingAnchor constraintEqualToAnchor:self.view.trailingAnchor constant:-18],
        [_stageLabel.bottomAnchor constraintLessThanOrEqualToAnchor:self.view.bottomAnchor
                                                          constant:-18],
    ]];
}

- (void)setStage:(NSString *)stage {
    _stageLabel.text = stage;
}

@end

#pragma mark - App list

@interface BIDAppListViewController : UITableViewController
@property (nonatomic, copy) NSArray<NSDictionary *> *apps;
@end

@implementation BIDAppListViewController

- (instancetype)init {
    if ((self = [super initWithStyle:UITableViewStyleInsetGrouped])) {
        self.title = @"Bundle IDs";
    }
    return self;
}

- (void)viewDidLoad {
    [super viewDidLoad];
    self.navigationItem.leftBarButtonItem = [[UIBarButtonItem alloc]
        initWithBarButtonSystemItem:UIBarButtonSystemItemDone
                             target:self action:@selector(close)];
    self.navigationItem.rightBarButtonItem = [[UIBarButtonItem alloc]
        initWithBarButtonSystemItem:UIBarButtonSystemItemRefresh
                             target:self action:@selector(reload)];
}

- (void)viewWillAppear:(BOOL)animated {
    [super viewWillAppear:animated];
    [self reload];
}

- (void)close {
    [self dismissViewControllerAnimated:YES completion:nil];
}

- (void)reload {
    self.apps = BIDScanApps();
    [self.tableView reloadData];
    if (self.apps.count == 0) {
        [self showMessage:@"No apps readable"
                   detail:@"The sandbox escape is not active, so app bundles cannot be listed. "
                          @"Let Filza finish the escape (or reboot, wait two minutes, open the "
                          @"app again), then refresh."];
    }
}

- (NSInteger)tableView:(UITableView *)tableView numberOfRowsInSection:(NSInteger)section {
    return (NSInteger)self.apps.count;
}

- (UITableViewCell *)tableView:(UITableView *)tableView
         cellForRowAtIndexPath:(NSIndexPath *)indexPath {
    static NSString *const identifier = @"BIDCell";
    UITableViewCell *cell = [tableView dequeueReusableCellWithIdentifier:identifier];
    if (!cell) {
        cell = [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleSubtitle
                                      reuseIdentifier:identifier];
        cell.accessoryType = UITableViewCellAccessoryDisclosureIndicator;
    }
    NSDictionary *app = self.apps[(NSUInteger)indexPath.row];
    cell.textLabel.text = app[@"name"];
    cell.detailTextLabel.text = app[@"id"];
    cell.detailTextLabel.font = [UIFont monospacedSystemFontOfSize:12
                                                            weight:UIFontWeightRegular];
    return cell;
}

- (void)tableView:(UITableView *)tableView didSelectRowAtIndexPath:(NSIndexPath *)indexPath {
    [tableView deselectRowAtIndexPath:indexPath animated:YES];
    NSDictionary *app = self.apps[(NSUInteger)indexPath.row];

    NSMutableString *message = [NSMutableString stringWithFormat:@"Now: %@\n", app[@"id"]];
    if ([app[@"version"] length]) [message appendFormat:@"Version: %@\n", app[@"version"]];
    [message appendFormat:@"\n%@", app[@"path"]];
    NSString *container = BIDDataContainer(app[@"id"]);
    if (container.length) [message appendFormat:@"\n\nData: %@", container];

    UIAlertController *sheet = [UIAlertController alertControllerWithTitle:app[@"name"]
        message:message preferredStyle:UIAlertControllerStyleActionSheet];
    __weak typeof(self) weakSelf = self;
    [sheet addAction:[UIAlertAction actionWithTitle:@"Change bundle ID…"
        style:UIAlertActionStyleDefault handler:^(UIAlertAction *action) {
        [weakSelf promptForNewIdentifier:app];
    }]];
    [sheet addAction:[UIAlertAction actionWithTitle:@"Copy bundle ID"
        style:UIAlertActionStyleDefault handler:^(UIAlertAction *action) {
        UIPasteboard.generalPasteboard.string = app[@"id"];
    }]];
    [sheet addAction:[UIAlertAction actionWithTitle:@"Cancel"
        style:UIAlertActionStyleCancel handler:nil]];
    sheet.popoverPresentationController.sourceView = tableView;
    sheet.popoverPresentationController.sourceRect = [tableView rectForRowAtIndexPath:indexPath];
    [self presentViewController:sheet animated:YES completion:nil];
}

- (void)promptForNewIdentifier:(NSDictionary *)app {
    NSString *oldId = app[@"id"];
    UIAlertController *alert = [UIAlertController alertControllerWithTitle:@"New bundle ID"
        message:@"The app is copied into an .ipa that carries this identifier. "
                @"Sign it again (Sideloadly / ESign) to install it."
        preferredStyle:UIAlertControllerStyleAlert];
    [alert addTextFieldWithConfigurationHandler:^(UITextField *field) {
        field.text = oldId;
        field.clearButtonMode = UITextFieldViewModeWhileEditing;
        field.autocapitalizationType = UITextAutocapitalizationTypeNone;
        field.autocorrectionType = UITextAutocorrectionTypeNo;
        field.spellCheckingType = UITextSpellCheckingTypeNo;
        field.font = [UIFont monospacedSystemFontOfSize:14 weight:UIFontWeightRegular];
    }];
    [alert addAction:[UIAlertAction actionWithTitle:@"Cancel"
        style:UIAlertActionStyleCancel handler:nil]];
    __weak typeof(self) weakSelf = self;
    [alert addAction:[UIAlertAction actionWithTitle:@"Change"
        style:UIAlertActionStyleDefault handler:^(UIAlertAction *action) {
        NSString *newId = [alert.textFields.firstObject.text
            stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
        if (!BIDIsValidIdentifier(newId)) {
            [weakSelf showMessage:@"Not a bundle identifier"
                           detail:@"Use dot separated parts of letters, digits and dashes, "
                                  @"for example com.example.app"];
            return;
        }
        if ([newId isEqualToString:oldId]) {
            [weakSelf showMessage:@"Same identifier"
                           detail:@"The new identifier equals the current one."];
            return;
        }
        [weakSelf buildCloneForApp:app newIdentifier:newId];
    }]];
    [self presentViewController:alert animated:YES completion:nil];
}

- (void)buildCloneForApp:(NSDictionary *)app newIdentifier:(NSString *)newId {
    BIDProgressViewController *progress = [BIDProgressViewController new];
    __weak typeof(self) weakSelf = self;
    [self presentViewController:progress animated:YES completion:^{
        dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
            __block NSError *error = nil;
            NSString *output = BIDBuildIPA(app[@"path"], newId, &error, ^(NSString *stage) {
                dispatch_async(dispatch_get_main_queue(), ^{ [progress setStage:stage]; });
            });
            dispatch_async(dispatch_get_main_queue(), ^{
                [progress dismissViewControllerAnimated:YES completion:^{
                    if (output) [weakSelf showResult:output newIdentifier:newId];
                    else [weakSelf showMessage:@"Could not build the .ipa"
                                        detail:error.localizedDescription ?: @"Unknown error."];
                }];
            });
        });
    }];
}

- (void)showResult:(NSString *)path newIdentifier:(NSString *)newId {
    UIAlertController *alert = [UIAlertController alertControllerWithTitle:@"Done"
        message:[NSString stringWithFormat:
            @"%@\n\nNew ID: %@\n\nSign this .ipa with Sideloadly or ESign to install it. "
            @"The installed app stays untouched.",
            path.lastPathComponent, newId]
        preferredStyle:UIAlertControllerStyleAlert];
    __weak typeof(self) weakSelf = self;
    [alert addAction:[UIAlertAction actionWithTitle:@"Share / Open in…"
        style:UIAlertActionStyleDefault handler:^(UIAlertAction *action) {
        UIActivityViewController *share = [[UIActivityViewController alloc]
            initWithActivityItems:@[[NSURL fileURLWithPath:path]] applicationActivities:nil];
        share.popoverPresentationController.sourceView = weakSelf.view;
        share.popoverPresentationController.sourceRect = weakSelf.view.bounds;
        [weakSelf presentViewController:share animated:YES completion:nil];
    }]];
    [alert addAction:[UIAlertAction actionWithTitle:@"Copy path"
        style:UIAlertActionStyleDefault handler:^(UIAlertAction *action) {
        UIPasteboard.generalPasteboard.string = path;
    }]];
    [alert addAction:[UIAlertAction actionWithTitle:@"OK"
        style:UIAlertActionStyleCancel handler:nil]];
    [self presentViewController:alert animated:YES completion:nil];
}

- (void)showMessage:(NSString *)title detail:(NSString *)detail {
    UIAlertController *alert = [UIAlertController alertControllerWithTitle:title
        message:detail preferredStyle:UIAlertControllerStyleAlert];
    [alert addAction:[UIAlertAction actionWithTitle:@"OK"
        style:UIAlertActionStyleCancel handler:nil]];
    [self presentViewController:alert animated:YES completion:nil];
}

@end

#pragma mark - Entry points

@interface BIDEntry : NSObject
+ (void)open;
+ (void)present;
+ (void)drag:(UIPanGestureRecognizer *)pan;
+ (void)hide:(UILongPressGestureRecognizer *)press;
@end

@implementation BIDEntry
+ (void)open { [BIDEntry present]; }
+ (void)present {
    UIViewController *top = BIDTopViewController();
    if (!top || top.isBeingDismissed) return;
    if ([top isKindOfClass:[UINavigationController class]] &&
        [((UINavigationController *)top).viewControllers.firstObject
            isKindOfClass:[BIDAppListViewController class]]) return;
    UINavigationController *nav = [[UINavigationController alloc]
        initWithRootViewController:[BIDAppListViewController new]];
    nav.modalPresentationStyle = UIModalPresentationFormSheet;
    [top presentViewController:nav animated:YES completion:nil];
}
+ (void)drag:(UIPanGestureRecognizer *)pan {
    UIView *view = pan.view;
    CGPoint translation = [pan translationInView:view.superview];
    view.center = CGPointMake(view.center.x + translation.x, view.center.y + translation.y);
    [pan setTranslation:CGPointZero inView:view.superview];
    if (pan.state == UIGestureRecognizerStateEnded) {
        UIView *host = view.superview;
        CGFloat half = view.bounds.size.width / 2;
        view.center = CGPointMake(MIN(MAX(view.center.x, half + 8),
                                      host.bounds.size.width - half - 8),
                                  MIN(MAX(view.center.y, half + 70),
                                      host.bounds.size.height - half - 40));
    }
}
+ (void)hide:(UILongPressGestureRecognizer *)press {
    if (press.state == UIGestureRecognizerStateBegan) press.view.hidden = YES;
}
@end

static UIButton *gBubble = nil;

static void BIDInstallBubble(void) {
    if (gBubble) { gBubble.hidden = NO; return; }
    UIWindow *window = nil;
    for (UIScene *scene in UIApplication.sharedApplication.connectedScenes) {
        if (![scene isKindOfClass:[UIWindowScene class]]) continue;
        for (UIWindow *candidate in ((UIWindowScene *)scene).windows) {
            if (candidate.isKeyWindow) { window = candidate; break; }
        }
        if (window.isKeyWindow) break;
    }
    UIView *host = window.rootViewController.view;
    if (!host) return;

    UIButton *bubble = [UIButton buttonWithType:UIButtonTypeSystem];
    bubble.frame = CGRectMake(host.bounds.size.width - 64, host.bounds.size.height * 0.42, 46, 46);
    bubble.autoresizingMask = UIViewAutoresizingFlexibleLeftMargin |
                              UIViewAutoresizingFlexibleTopMargin;
    [bubble setTitle:@"ID" forState:UIControlStateNormal];
    [bubble setTitleColor:UIColor.whiteColor forState:UIControlStateNormal];
    bubble.titleLabel.font = [UIFont monospacedSystemFontOfSize:15 weight:UIFontWeightBold];
    bubble.backgroundColor = [UIColor colorWithRed:0.52 green:0.20 blue:0.72 alpha:0.88];
    bubble.layer.cornerRadius = 23;
    bubble.layer.shadowColor = UIColor.blackColor.CGColor;
    bubble.layer.shadowOpacity = 0.35;
    bubble.layer.shadowRadius = 6;
    bubble.layer.shadowOffset = CGSizeMake(0, 2);
    [bubble addTarget:BIDEntry.class action:@selector(open)
     forControlEvents:UIControlEventTouchUpInside];
    [bubble addGestureRecognizer:[[UIPanGestureRecognizer alloc]
        initWithTarget:BIDEntry.class action:@selector(drag:)]];
    [bubble addGestureRecognizer:[[UILongPressGestureRecognizer alloc]
        initWithTarget:BIDEntry.class action:@selector(hide:)]];
    [host addSubview:bubble];
    gBubble = bubble;
    NSLog(@"[BundleID] bubble installed");
}

static void BIDHookFilzaScreens(void) {
    Class apps = NSClassFromString(@"TGApplicationsViewController");
    if (!apps) return;
    SEL selector = NSSelectorFromString(@"viewDidLoad");
    Method inherited = class_getInstanceMethod(apps, selector);
    if (!inherited) return;

    IMP original = method_getImplementation(inherited);
    IMP replacement = imp_implementationWithBlock(^(id controller) {
        ((void (*)(id, SEL))original)(controller, selector);
        UIBarButtonItem *item = [[UIBarButtonItem alloc] initWithTitle:@"Bundle ID"
            style:UIBarButtonItemStylePlain target:BIDEntry.class action:@selector(open)];
        ((UIViewController *)controller).navigationItem.rightBarButtonItem = item;
    });

    // Only patch when the class itself implements the method; otherwise add an
    // override so the superclass implementation is not touched.
    unsigned int count = 0;
    Method *methods = class_copyMethodList(apps, &count);
    BOOL own = NO;
    for (unsigned int i = 0; i < count; i++) {
        if (method_getName(methods[i]) == selector) { own = YES; break; }
    }
    free(methods);

    if (own) method_setImplementation(inherited, replacement);
    else class_addMethod(apps, selector, replacement, method_getTypeEncoding(inherited));
    NSLog(@"[BundleID] hooked TGApplicationsViewController (%@)",
          own ? @"replaced" : @"added");
}

void BIDInstallHooks(void) {
    dispatch_async(dispatch_get_main_queue(), ^{
        @try {
            BIDHookFilzaScreens();
        } @catch (NSException *exception) {
            NSLog(@"[BundleID] screen hook failed: %@", exception);
        }
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(2.5 * NSEC_PER_SEC)),
                       dispatch_get_main_queue(), ^{
            @try {
                BIDInstallBubble();
            } @catch (NSException *exception) {
                NSLog(@"[BundleID] bubble failed: %@", exception);
            }
        });
    });
}
