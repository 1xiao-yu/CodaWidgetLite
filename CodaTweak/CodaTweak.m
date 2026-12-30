//
//  CodaTweak.m (Lite - Widget Background Only)
//
//  Stripped-down CodaTweak retaining ONLY:
//    1. Widget background mode selection (system / dark / light / tint, default: tint)
//    2. Now-Playing metadata & artwork bridge to CodaWidget via App Group
//    3. Play/Pause Darwin notification listener ("coda.widget.toggle")
//    4. Two settings entries:
//       - Top-left red "x插件" button on Coda's Settings navigation bar
//       - Two-finger long press (0.6s) anywhere on the main window
//

#import <UIKit/UIKit.h>
#import <MediaPlayer/MediaPlayer.h>
#import <objc/runtime.h>
#import <objc/message.h>
#import <dlfcn.h>

static NSString * const kPrimaryAppGroup       = @"group.wow.caicai.coda";
static NSString * const kKeyTitle              = @"title";
static NSString * const kKeyArtist             = @"artist";
static NSString * const kKeyAlbum              = @"album";
static NSString * const kKeyIsPlaying          = @"isPlaying";
static NSString * const kKeyUpdatedAt          = @"updatedAt";
static NSString * const kKeyBackgroundMode     = @"widgetBackgroundMode";
static NSString * const kCoverFilename         = @"cover.jpg";
static NSString * const kToggleNotification    = @"coda.widget.toggle";

static __weak id gCapturedPlayer = nil;
static NSString *gLastMediaRemoteResult = @"未发送";
static BOOL gWidgetCenterAvailable = NO;
static NSString *gLastRawTitle = @"";
static NSString *gLastRawArtist = @"";
static NSString *gQueueDiagnostic = @"未发布";
static NSInteger gSyncCount = 0;

// MARK: - App Group Resolution

// Signing tools (LCSign etc.) may rename the App Group when the bundle ID
// changes, so discover every group this process is actually entitled to:
// own entitlements (SecTask), embedded.mobileprovision, group.<bundleID>,
// the original group, and any Info.plist override. Writes go to ALL
// candidates; the widget reads from all candidates. That way both sides
// meet in whichever group the signer really provisioned.
static NSArray<NSString *> *CodaCandidateAppGroups(void) {
    static NSArray<NSString *> *cached = nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        NSMutableOrderedSet<NSString *> *groups = [NSMutableOrderedSet orderedSet];

        // 1. Own entitlements via SecTask (private but present on iOS)
        typedef CFTypeRef (*SecTaskCreateFromSelfFn)(CFAllocatorRef);
        typedef CFTypeRef (*SecTaskCopyValueFn)(CFTypeRef, CFStringRef, CFErrorRef *);
        SecTaskCreateFromSelfFn createFn =
            (SecTaskCreateFromSelfFn)dlsym(RTLD_DEFAULT, "SecTaskCreateFromSelf");
        SecTaskCopyValueFn copyFn =
            (SecTaskCopyValueFn)dlsym(RTLD_DEFAULT, "SecTaskCopyValueForEntitlement");
        if (createFn && copyFn) {
            CFTypeRef task = createFn(kCFAllocatorDefault);
            if (task) {
                CFTypeRef value = copyFn(task,
                    CFSTR("com.apple.security.application-groups"), NULL);
                if (value) {
                    if (CFGetTypeID(value) == CFArrayGetTypeID()) {
                        for (id g in (__bridge NSArray *)value) {
                            if ([g isKindOfClass:[NSString class]]) [groups addObject:g];
                        }
                    }
                    CFRelease(value);
                }
                CFRelease(task);
            }
        }

        // 2. embedded.mobileprovision entitlements
        NSString *provPath = [[NSBundle mainBundle] pathForResource:@"embedded"
                                                             ofType:@"mobileprovision"];
        NSData *provData = provPath ? [NSData dataWithContentsOfFile:provPath] : nil;
        if (provData.length > 0) {
            NSString *text = [[NSString alloc] initWithData:provData
                                                   encoding:NSISOLatin1StringEncoding];
            NSRange start = [text rangeOfString:@"<?xml"];
            NSRange end = [text rangeOfString:@"</plist>"];
            if (start.location != NSNotFound && end.location != NSNotFound &&
                end.location > start.location) {
                NSString *plistText = [text substringWithRange:
                    NSMakeRange(start.location,
                                end.location + end.length - start.location)];
                NSData *plistData = [plistText dataUsingEncoding:NSUTF8StringEncoding];
                id plist = [NSPropertyListSerialization
                    propertyListWithData:plistData
                                 options:NSPropertyListImmutable
                                  format:NULL
                                   error:NULL];
                id entitled = plist[@"Entitlements"][@"com.apple.security.application-groups"];
                if ([entitled isKindOfClass:[NSArray class]]) {
                    for (id g in entitled) {
                        if ([g isKindOfClass:[NSString class]]) [groups addObject:g];
                    }
                }
            }
        }

        // 3. Derived / known candidates
        NSString *bundleID = [NSBundle mainBundle].bundleIdentifier;
        if (bundleID.length > 0) {
            [groups addObject:[@"group." stringByAppendingString:bundleID]];
        }
        [groups addObject:kPrimaryAppGroup];
        NSString *override = [[NSBundle mainBundle]
            objectForInfoDictionaryKey:@"CodaAppGroupIdentifier"];
        if (override.length > 0) [groups addObject:override];

        cached = [groups.array copy];
    });
    return cached;
}

static NSString *CodaResolveAppGroup(void) {
    NSFileManager *fm = [NSFileManager defaultManager];
    for (NSString *group in CodaCandidateAppGroups()) {
        if ([fm containerURLForSecurityApplicationGroupIdentifier:group] != nil) {
            return group;
        }
    }
    return kPrimaryAppGroup;
}

static NSArray<NSUserDefaults *> *CodaAllWidgetDefaults(void) {
    NSMutableArray<NSUserDefaults *> *list = [NSMutableArray array];
    for (NSString *group in CodaCandidateAppGroups()) {
        NSUserDefaults *d = [[NSUserDefaults alloc] initWithSuiteName:group];
        if (d) [list addObject:d];
    }
    return list;
}

static NSUserDefaults *CodaWidgetDefaults(void) {
    return [[NSUserDefaults alloc] initWithSuiteName:CodaResolveAppGroup()];
}

static NSString *CodaCurrentBackgroundMode(void);
static NSString *CodaGroupDiagnostic(void) {
    NSFileManager *fm = [NSFileManager defaultManager];
    NSMutableString *s = [NSMutableString stringWithFormat:
        @"Bundle ID：%@\n当前共享组：%@\n候选组（✓=容器可达）：",
        [NSBundle mainBundle].bundleIdentifier ?: @"?",
        CodaResolveAppGroup()];
    for (NSString *group in CodaCandidateAppGroups()) {
        BOOL ok = [fm containerURLForSecurityApplicationGroupIdentifier:group] != nil;
        [s appendFormat:@"\n%@ %@", ok ? @"✓" : @"✗", group];
    }
    NSString *lastAction = nil;
    double lastActionAt = 0;
    for (NSUserDefaults *d in CodaAllWidgetDefaults()) {
        double at = [d doubleForKey:@"lastWidgetActionAt"];
        if (at > lastActionAt) {
            lastActionAt = at;
            lastAction = [d stringForKey:@"lastWidgetAction"];
        }
    }
    NSString *when = lastActionAt > 0
        ? [NSDateFormatter localizedStringFromDate:
              [NSDate dateWithTimeIntervalSince1970:lastActionAt]
                                         dateStyle:NSDateFormatterNoStyle
                                         timeStyle:NSDateFormatterMediumStyle]
        : @"无";
    [s appendFormat:@"\n播放器捕获：%@\n最近小组件按键：%@ %@\n媒体控制发送：%@\n刷新通道：%@\n当前背景读回：%@",
        gCapturedPlayer ? @"是" : @"否", lastAction ?: @"无", when,
        gLastMediaRemoteResult,
        gWidgetCenterAvailable ? @"可用" : @"不可用",
        CodaCurrentBackgroundMode()];
    [s appendFormat:@"\n原始标题：%@\n原始歌手：%@\n队列状态：%@\n同步次数：%ld",
        gLastRawTitle, gLastRawArtist, gQueueDiagnostic, (long)gSyncCount];
    for (NSString *group in CodaCandidateAppGroups()) {
        NSUserDefaults *d = [[NSUserDefaults alloc] initWithSuiteName:group];
        NSString *stored = [d stringForKey:kKeyTitle];
        if (stored.length > 0) {
            [s appendFormat:@"\n存:%@=%.0f", stored,
                [d doubleForKey:kKeyUpdatedAt]];
        }
    }
    return s;
}

static NSString *CodaCurrentBackgroundMode(void) {
    for (NSUserDefaults *defaults in CodaAllWidgetDefaults()) {
        NSString *mode = [defaults stringForKey:kKeyBackgroundMode];
        if ([mode isEqualToString:@"system"] ||
            [mode isEqualToString:@"dark"] ||
            [mode isEqualToString:@"light"] ||
            [mode isEqualToString:@"tint"]) {
            return mode;
        }
    }
    return @"tint"; // Default: 融色模式
}

// MARK: - Widget Timeline Reload Helper

static void CodaReloadWidgetTimelines(void) {
    // WidgetKit is only weak-linked and may not be loaded in the host app;
    // load it explicitly or NSClassFromString returns nil and the widget
    // only refreshes on its own schedule (track/background changes lag).
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        dlopen("/System/Library/Frameworks/WidgetKit.framework/WidgetKit", RTLD_NOW);
    });
    // WidgetCenter is a Swift class; its runtime name is mangled.
    Class widgetCenterClass =
        NSClassFromString(@"_TtC9WidgetKit12WidgetCenter");
    if (!widgetCenterClass) {
        widgetCenterClass = NSClassFromString(@"WidgetCenter");
    }
    gWidgetCenterAvailable = widgetCenterClass != nil;
    if (!widgetCenterClass) return;
    SEL sharedSel = NSSelectorFromString(@"sharedCenter");
    if ([widgetCenterClass respondsToSelector:sharedSel]) {
        id center = ((id (*)(id, SEL))objc_msgSend)(widgetCenterClass, sharedSel);
        if (!center) return;
        SEL reloadKindSel = NSSelectorFromString(@"reloadTimelinesOfKind:");
        if ([center respondsToSelector:reloadKindSel]) {
            ((void (*)(id, SEL, id))objc_msgSend)(center, reloadKindSel,
                                                   @"CodaPlayerWidget");
        }
    }
}

// MARK: - Now Playing Info Sync Hook

static void (*orig_setNowPlayingInfo)(id, SEL, NSDictionary *);
static NSString *gLastCoverKey = nil;

// Read Coda's playback queue (player-state.json) and publish the
// previous/next 10 tracks so the widget can predict a track change
// instantly instead of waiting for the next sync.
static void CodaPublishQueueWindow(NSString *currentTitle, NSString *currentArtist) {
    @try {
        NSURL *support = [[NSFileManager defaultManager]
            URLsForDirectory:NSApplicationSupportDirectory
                   inDomains:NSUserDomainMask].firstObject;
        NSURL *file = [[support URLByAppendingPathComponent:@"Coda"]
            URLByAppendingPathComponent:@"player-state.json"];
        NSData *data = [NSData dataWithContentsOfURL:file];
        if (!data) return;
        NSDictionary *root = [NSJSONSerialization JSONObjectWithData:data
                                                             options:0 error:nil];
        NSArray *tracks = root[@"session"][@"tracks"];
        if (![tracks isKindOfClass:[NSArray class]] || tracks.count == 0) {
            gQueueDiagnostic = @"队列为空";
            return;
        }

        NSInteger index = -1;
        for (NSInteger i = 0; i < (NSInteger)tracks.count; i++) {
            NSDictionary *track = tracks[i];
            NSString *name = track[@"name"] ?: @"";
            NSMutableArray *names = [NSMutableArray array];
            for (NSDictionary *ar in track[@"ar"] ?: @[]) {
                if (ar[@"name"]) [names addObject:ar[@"name"]];
            }
            NSString *artist = [names componentsJoinedByString:@"/"];
            if ([name isEqualToString:currentTitle] &&
                ([artist isEqualToString:currentArtist] ||
                 [currentArtist containsString:artist] ||
                 [artist containsString:currentArtist])) {
                index = i;
                break;
            }
        }
        if (index < 0) {
            gQueueDiagnostic = [NSString stringWithFormat:
                @"队列%lu首，未匹配当前歌", (unsigned long)tracks.count];
            return;
        }
        gQueueDiagnostic = [NSString stringWithFormat:
            @"队列%lu首，当前第%ld首", (unsigned long)tracks.count, (long)index + 1];

        NSMutableArray *prev = [NSMutableArray array];
        NSMutableArray *next = [NSMutableArray array];
        for (NSInteger i = index - 1; i >= 0 && prev.count < 10; i--) {
            NSDictionary *track = tracks[i];
            NSMutableArray *names = [NSMutableArray array];
            for (NSDictionary *ar in track[@"ar"] ?: @[]) {
                if (ar[@"name"]) [names addObject:ar[@"name"]];
            }
            [prev addObject:@{@"title": track[@"name"] ?: @"",
                              @"artist": [names componentsJoinedByString:@"/"]}];
        }
        for (NSInteger i = index + 1;
             i < (NSInteger)tracks.count && next.count < 10; i++) {
            NSDictionary *track = tracks[i];
            NSMutableArray *names = [NSMutableArray array];
            for (NSDictionary *ar in track[@"ar"] ?: @[]) {
                if (ar[@"name"]) [names addObject:ar[@"name"]];
            }
            [next addObject:@{@"title": track[@"name"] ?: @"",
                              @"artist": [names componentsJoinedByString:@"/"]}];
        }
        NSDictionary *window = @{@"prev": prev, @"next": next,
                                 @"current": currentTitle ?: @"",
                                 @"publishedAt": @([[NSDate date] timeIntervalSince1970])};
        NSData *json = [NSJSONSerialization dataWithJSONObject:window
                                                       options:0 error:nil];
        NSString *jsonString = [[NSString alloc] initWithData:json
                                                     encoding:NSUTF8StringEncoding];
        for (NSUserDefaults *defaults in CodaAllWidgetDefaults()) {
            [defaults setObject:jsonString forKey:@"queueWindow"];
        }
    } @catch (__unused NSException *e) {
    }
}

static void CodaSyncNowPlayingInfo(NSDictionary *info) {
    if (!info) return;
    static dispatch_queue_t syncQueue;
    static dispatch_once_t syncOnce;
    dispatch_once(&syncOnce, ^{
        syncQueue = dispatch_queue_create("coda.widget.sync", DISPATCH_QUEUE_SERIAL);
    });
    dispatch_async(syncQueue, ^{
        NSString *title  = info[MPMediaItemPropertyTitle] ?: @"";
        NSString *artist = info[MPMediaItemPropertyArtist] ?: @"";
        NSString *album  = info[MPMediaItemPropertyAlbumTitle] ?: @"";
        NSNumber *rate   = info[MPNowPlayingInfoPropertyPlaybackRate];
        BOOL isPlaying   = rate ? (rate.doubleValue > 0.01) : NO;

        gLastRawTitle = title;
        gLastRawArtist = artist;
        // Coda puts the current lyric line in title and "song · artist"
        // in artist. Show song + artist only, like the original widget.
        NSRange sep = [artist rangeOfString:@" · "];
        if (sep.location != NSNotFound) {
            title = [artist substringToIndex:sep.location];
            artist = [artist substringFromIndex:sep.location + sep.length];
        }

        // Dedupe: lyric lines change every few seconds; syncing/reloading
        // for each one exhausts the widget refresh budget and delays
        // real track changes. Only sync when song/artist/state changes.
        static NSString *lastSyncKey = nil;
        NSString *syncKey = [NSString stringWithFormat:@"%@|%@|%d",
                             title, artist, isPlaying];
        NSString *coverKeyEarly = [NSString stringWithFormat:@"%@|%@|%@",
                                   title, artist, album];
        BOOL coverPending = info[MPMediaItemPropertyArtwork] != nil &&
            ![coverKeyEarly isEqualToString:gLastCoverKey];
        // Self-heal: if what the widget would read differs from the
        // current song, never let dedupe block the correcting sync.
        BOOL storedDiffers = NO;
        for (NSUserDefaults *defaults in CodaAllWidgetDefaults()) {
            NSString *stored = [defaults stringForKey:kKeyTitle];
            if (stored.length > 0 && ![stored isEqualToString:title]) {
                storedDiffers = YES;
                break;
            }
        }
        static NSString *lastHealKey = nil;
        BOOL heal = storedDiffers && ![syncKey isEqualToString:lastHealKey];
        if (heal) lastHealKey = syncKey;
        if ([syncKey isEqualToString:lastSyncKey] && !coverPending &&
            !heal) return;
        lastSyncKey = syncKey;
        gSyncCount++;
        double updatedAt = [[NSDate date] timeIntervalSince1970];

        // Write to every candidate group; the widget reads from all of them.
        for (NSUserDefaults *defaults in CodaAllWidgetDefaults()) {
            [defaults setObject:title forKey:kKeyTitle];
            [defaults setObject:artist forKey:kKeyArtist];
            [defaults setObject:album forKey:kKeyAlbum];
            [defaults setBool:isPlaying forKey:kKeyIsPlaying];
            [defaults setDouble:updatedAt forKey:kKeyUpdatedAt];
            [defaults synchronize];
        }

        CodaPublishQueueWindow(title, artist);
        dispatch_async(dispatch_get_main_queue(), ^{
            CodaReloadWidgetTimelines();
        });

        // Persist compressed cover image only when the track changes
        NSString *coverKey = [NSString stringWithFormat:@"%@|%@|%@", title, artist, album];
        MPMediaItemArtwork *artwork = info[MPMediaItemPropertyArtwork];
        if (artwork && ![coverKey isEqualToString:gLastCoverKey]) {
            UIImage *img = [artwork imageWithSize:CGSizeMake(160, 160)];
            NSData *jpegData = img ? UIImageJPEGRepresentation(img, 0.85) : nil;
            if (jpegData) {
                BOOL wrote = NO;
                for (NSString *group in CodaCandidateAppGroups()) {
                    NSURL *containerURL = [[NSFileManager defaultManager]
                        containerURLForSecurityApplicationGroupIdentifier:group];
                    if (containerURL) {
                        NSURL *coverURL = [containerURL
                            URLByAppendingPathComponent:kCoverFilename];
                        if ([jpegData writeToURL:coverURL atomically:YES]) wrote = YES;
                    }
                }
                if (wrote) gLastCoverKey = coverKey;
            }
        }
        dispatch_async(dispatch_get_main_queue(), ^{
            CodaReloadWidgetTimelines();
        });
    });
}

static void coda_hook_setNowPlayingInfo(id self, SEL _cmd, NSDictionary *info) {
    if (orig_setNowPlayingInfo) {
        orig_setNowPlayingInfo(self, _cmd, info);
    }
    CodaSyncNowPlayingInfo(info);
}

// MARK: - Darwin Toggle Listener

// Capture Coda's AVPlayer instance by hooking play/pause, then toggle it
// directly. (MPRemoteCommandCenter has no public "invoke" API; the private
// selector approach did not work on device.)
static void (*orig_avplayer_play)(id, SEL);
static void (*orig_avplayer_pause)(id, SEL);

static void coda_hook_avplayer_play(id self, SEL _cmd) {
    gCapturedPlayer = self;
    if (orig_avplayer_play) orig_avplayer_play(self, _cmd);
}

static void coda_hook_avplayer_pause(id self, SEL _cmd) {
    gCapturedPlayer = self;
    if (orig_avplayer_pause) orig_avplayer_pause(self, _cmd);
}

static void CodaInstallPlayerHooks(void) {
    dlopen("/System/Library/Frameworks/AVFoundation.framework/AVFoundation", RTLD_NOW);
    Class playerClass = NSClassFromString(@"AVPlayer");
    if (!playerClass) return;
    Method play = class_getInstanceMethod(playerClass, @selector(play));
    if (play) {
        orig_avplayer_play = (void (*)(id, SEL))method_getImplementation(play);
        method_setImplementation(play, (IMP)coda_hook_avplayer_play);
    }
    Method pause = class_getInstanceMethod(playerClass, @selector(pause));
    if (pause) {
        orig_avplayer_pause = (void (*)(id, SEL))method_getImplementation(pause);
        method_setImplementation(pause, (IMP)coda_hook_avplayer_pause);
    }
}

// Send a MediaRemote command to the now-playing app (Coda itself).
// MRCommand: Play=0 Pause=1 TogglePlayPause=2 Stop=3 NextTrack=4 PreviousTrack=5
static BOOL CodaSendMediaRemoteCommand(int command) {
    typedef Boolean (*MRMediaRemoteSendCommandFn)(int, CFDictionaryRef);
    static MRMediaRemoteSendCommandFn sendFn = NULL;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        void *handle = dlopen(
            "/System/Library/PrivateFrameworks/MediaRemote.framework/MediaRemote",
            RTLD_NOW);
        if (handle) {
            sendFn = (MRMediaRemoteSendCommandFn)dlsym(
                handle, "MRMediaRemoteSendCommand");
        }
    });
    if (!sendFn) {
        gLastMediaRemoteResult = @"通道不可用";
        return NO;
    }
    BOOL ok = sendFn(command, NULL) ? YES : NO;
    gLastMediaRemoteResult = ok ? @"已发送" : @"发送被拒";
    return ok;
}

static void CodaTogglePlaybackCallback(CFNotificationCenterRef center,
                                       void *observer,
                                       CFStringRef name,
                                       const void *object,
                                       CFDictionaryRef userInfo) {
    // Command already sent by the widget intent via MediaRemote.
    gLastMediaRemoteResult = @"小组件直发";
}

static void CodaNextTrackCallback(CFNotificationCenterRef center,
                                  void *observer,
                                  CFStringRef name,
                                  const void *object,
                                  CFDictionaryRef userInfo) {
    gLastMediaRemoteResult = @"小组件直发";
}

static void CodaPreviousTrackCallback(CFNotificationCenterRef center,
                                      void *observer,
                                      CFStringRef name,
                                      const void *object,
                                      CFDictionaryRef userInfo) {
    gLastMediaRemoteResult = @"小组件直发";
}

// MARK: - Minimal Settings Panel (Widget Background Only)

@interface CodaLiteSettingsViewController : UITableViewController
@end

@implementation CodaLiteSettingsViewController {
    NSArray<NSDictionary *> *_modes;
}

- (void)viewDidLoad {
    [super viewDidLoad];
    self.title = @"小组件背景";
    self.navigationItem.rightBarButtonItem =
        [[UIBarButtonItem alloc] initWithBarButtonSystemItem:UIBarButtonSystemItemDone
                                                      target:self
                                                      action:@selector(closeSelf)];

    _modes = @[
        @{@"key": @"system", @"title": @"跟随系统", @"detail": @"随 iOS 深色/浅色外观自动切换"},
        @{@"key": @"dark",   @"title": @"深色模式", @"detail": @"固定使用深灰背景与白色文字"},
        @{@"key": @"light",  @"title": @"浅色模式", @"detail": @"固定使用浅灰背景与深色文字"},
        @{@"key": @"tint",   @"title": @"融色模式", @"detail": @"提取封面主色生成柔和渐变背景（默认）"},
    ];
    [self.tableView registerClass:[UITableViewCell class] forCellReuseIdentifier:@"ModeCell"];
}

- (void)closeSelf {
    [self dismissViewControllerAnimated:YES completion:nil];
}

- (NSInteger)tableView:(UITableView *)tableView numberOfRowsInSection:(NSInteger)section {
    return (NSInteger)_modes.count;
}

- (NSString *)tableView:(UITableView *)tableView titleForHeaderInSection:(NSInteger)section {
    return @"小组件背景模式";
}

- (NSString *)tableView:(UITableView *)tableView titleForFooterInSection:(NSInteger)section {
    return [@"修改后立即刷新桌面小组件。\n\n" stringByAppendingString:CodaGroupDiagnostic()];
}

- (UITableViewCell *)tableView:(UITableView *)tableView cellForRowAtIndexPath:(NSIndexPath *)indexPath {
    UITableViewCell *cell = [tableView dequeueReusableCellWithIdentifier:@"ModeCell"];
    if (!cell) {
        cell = [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleSubtitle reuseIdentifier:@"ModeCell"];
    }
    NSDictionary *item = _modes[indexPath.row];
    cell.textLabel.text = item[@"title"];
    cell.detailTextLabel.text = item[@"detail"];
    cell.detailTextLabel.textColor = [UIColor secondaryLabelColor];
    BOOL selected = [item[@"key"] isEqualToString:CodaCurrentBackgroundMode()];
    cell.accessoryType = selected ? UITableViewCellAccessoryCheckmark : UITableViewCellAccessoryNone;
    return cell;
}

- (void)tableView:(UITableView *)tableView didSelectRowAtIndexPath:(NSIndexPath *)indexPath {
    [tableView deselectRowAtIndexPath:indexPath animated:YES];
    NSString *key = _modes[indexPath.row][@"key"];
    for (NSUserDefaults *defaults in CodaAllWidgetDefaults()) {
        [defaults setObject:key forKey:kKeyBackgroundMode];
        [defaults setDouble:[[NSDate date] timeIntervalSince1970] forKey:kKeyUpdatedAt];
        [defaults synchronize];
    }
    CodaReloadWidgetTimelines();
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.8 * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{ CodaReloadWidgetTimelines(); });
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(2.0 * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{ CodaReloadWidgetTimelines(); });
    [tableView reloadData];
}

@end

// MARK: - Presentation & Settings Entries

static UIViewController *CodaTopViewController(void) {
    UIWindowScene *activeScene = nil;
    for (UIScene *scene in [UIApplication sharedApplication].connectedScenes) {
        if ([scene isKindOfClass:[UIWindowScene class]] &&
            scene.activationState == UISceneActivationStateForegroundActive) {
            activeScene = (UIWindowScene *)scene;
            break;
        }
    }
    UIWindow *window = activeScene.windows.firstObject;
    UIViewController *vc = window.rootViewController;
    while (vc.presentedViewController) {
        vc = vc.presentedViewController;
    }
    return vc;
}

static void CodaPresentLiteSettings(void) {
    UIViewController *top = CodaTopViewController();
    if (!top || [top isKindOfClass:[CodaLiteSettingsViewController class]]) return;
    if ([top isKindOfClass:[UINavigationController class]] &&
        [((UINavigationController *)top).topViewController isKindOfClass:[CodaLiteSettingsViewController class]]) {
        return;
    }

    CodaLiteSettingsViewController *settingsVC = [[CodaLiteSettingsViewController alloc] initWithStyle:UITableViewStyleInsetGrouped];
    UINavigationController *nav = [[UINavigationController alloc] initWithRootViewController:settingsVC];
    nav.modalPresentationStyle = UIModalPresentationFormSheet;
    [top presentViewController:nav animated:YES completion:nil];
}

@interface CodaLiteEntryHandler : NSObject
+ (instancetype)shared;
- (void)handleTwoFingerLongPress:(UILongPressGestureRecognizer *)gr;
- (void)handleSettingsButtonTap:(id)sender;
@end

@implementation CodaLiteEntryHandler

+ (instancetype)shared {
    static CodaLiteEntryHandler *inst;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        inst = [[CodaLiteEntryHandler alloc] init];
    });
    return inst;
}

- (void)handleTwoFingerLongPress:(UILongPressGestureRecognizer *)gr {
    if (gr.state == UIGestureRecognizerStateBegan) {
        CodaPresentLiteSettings();
    }
}

- (void)handleSettingsButtonTap:(id)sender {
    CodaPresentLiteSettings();
}

@end

// Inject top-left red "x插件" button into Coda's Settings navigation bar
static void CodaAttachSettingsButtonIfNeeded(UIViewController *vc) {
    if (!vc.navigationItem) return;
    NSString *title = vc.navigationItem.title ?: vc.title;
    BOOL isSettings = [title isEqualToString:@"设置"] || [title.lowercaseString isEqualToString:@"settings"];
    if (!isSettings) return;
    if (vc.navigationItem.leftBarButtonItem.tag == 0xC0DA) return;

    UIBarButtonItem *btn = [[UIBarButtonItem alloc]
        initWithTitle:@"x插件"
                style:UIBarButtonItemStylePlain
               target:[CodaLiteEntryHandler shared]
               action:@selector(handleSettingsButtonTap:)];
    btn.tintColor = [UIColor systemRedColor];
    btn.tag = 0xC0DA;
    vc.navigationItem.leftBarButtonItem = btn;
}

static void (*orig_viewDidAppear)(id, SEL, BOOL);
static void coda_hook_viewDidAppear(UIViewController *self, SEL _cmd, BOOL animated) {
    if (orig_viewDidAppear) {
        orig_viewDidAppear(self, _cmd, animated);
    }
    CodaAttachSettingsButtonIfNeeded(self);
}

static void CodaInstallTwoFingerGesture(void) {
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(1.0 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        for (UIScene *scene in [UIApplication sharedApplication].connectedScenes) {
            if (![scene isKindOfClass:[UIWindowScene class]]) continue;
            for (UIWindow *window in ((UIWindowScene *)scene).windows) {
                BOOL alreadyInstalled = NO;
                for (UIGestureRecognizer *gr in window.gestureRecognizers) {
                    if ([gr isKindOfClass:[UILongPressGestureRecognizer class]] &&
                        ((UILongPressGestureRecognizer *)gr).numberOfTouchesRequired == 2 &&
                        [gr.name isEqualToString:@"CodaLiteTwoFingerLP"]) {
                        alreadyInstalled = YES;
                        break;
                    }
                }
                if (alreadyInstalled) continue;
                UILongPressGestureRecognizer *lp = [[UILongPressGestureRecognizer alloc]
                    initWithTarget:[CodaLiteEntryHandler shared]
                            action:@selector(handleTwoFingerLongPress:)];
                lp.numberOfTouchesRequired = 2;
                lp.minimumPressDuration = 0.6;
                lp.name = @"CodaLiteTwoFingerLP";
                lp.cancelsTouchesInView = NO;
                [window addGestureRecognizer:lp];
            }
        }
    });
}

// Poll now-playing info so track changes sync even if Coda does not call
// setNowPlayingInfo: again while playing.
static void CodaStartNowPlayingPoll(void) {
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
            NSString *lastKey = nil;
            while (YES) {
                @autoreleasepool {
                    NSDictionary *info =
                        [MPNowPlayingInfoCenter defaultCenter].nowPlayingInfo;
                    if (info) {
                        NSString *key = [NSString stringWithFormat:@"%@|%@|%@",
                            info[MPMediaItemPropertyTitle] ?: @"",
                            info[MPMediaItemPropertyArtist] ?: @"",
                            info[MPNowPlayingInfoPropertyPlaybackRate] ?: @0];
                        if (![key isEqualToString:lastKey]) {
                            lastKey = key;
                            CodaSyncNowPlayingInfo(info);
                        }
                    }
                }
                [NSThread sleepForTimeInterval:0.5];
            }
        });
    });
}

// MARK: - Constructor

__attribute__((constructor))
static void CodaTweakLiteInit(void) {
    // Only run inside official Coda host binary
    NSString *execName = [[NSProcessInfo processInfo] processName];
    if (![execName isEqualToString:@"CodaIOS"]) return;

    // 1. Hook MPNowPlayingInfoCenter setNowPlayingInfo:
    Method mInfo = class_getInstanceMethod([MPNowPlayingInfoCenter class], @selector(setNowPlayingInfo:));
    if (mInfo) {
        orig_setNowPlayingInfo = (void (*)(id, SEL, NSDictionary *))method_getImplementation(mInfo);
        method_setImplementation(mInfo, (IMP)coda_hook_setNowPlayingInfo);
    }

    // 2. Hook UIViewController viewDidAppear: to attach "x插件" button on Settings
    Method mAppear = class_getInstanceMethod([UIViewController class], @selector(viewDidAppear:));
    if (mAppear) {
        orig_viewDidAppear = (void (*)(id, SEL, BOOL))method_getImplementation(mAppear);
        method_setImplementation(mAppear, (IMP)coda_hook_viewDidAppear);
    }

    // 2.5 Capture AVPlayer for widget play/pause toggle
    CodaInstallPlayerHooks();

    // 3. Listen for Play/Pause Darwin notification from CodaWidget
    CFNotificationCenterAddObserver(
        CFNotificationCenterGetDarwinNotifyCenter(),
        NULL,
        CodaTogglePlaybackCallback,
        (__bridge CFStringRef)kToggleNotification,
        NULL,
        CFNotificationSuspensionBehaviorDeliverImmediately
    );
    CFNotificationCenterAddObserver(
        CFNotificationCenterGetDarwinNotifyCenter(),
        NULL,
        CodaNextTrackCallback,
        CFSTR("coda.widget.next"),
        NULL,
        CFNotificationSuspensionBehaviorDeliverImmediately
    );
    CFNotificationCenterAddObserver(
        CFNotificationCenterGetDarwinNotifyCenter(),
        NULL,
        CodaPreviousTrackCallback,
        CFSTR("coda.widget.prev"),
        NULL,
        CFNotificationSuspensionBehaviorDeliverImmediately
    );

    CodaStartNowPlayingPoll();

    // 4. Register two-finger long press gesture after window is ready
    [[NSNotificationCenter defaultCenter] addObserverForName:UIApplicationDidBecomeActiveNotification
                                                      object:nil
                                                       queue:[NSOperationQueue mainQueue]
                                                  usingBlock:^(NSNotification * _Nonnull note) {
        CodaInstallTwoFingerGesture();
    }];
}
