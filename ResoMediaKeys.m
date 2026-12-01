#import <Foundation/Foundation.h>
#import <UIKit/UIKit.h>
#import <AVFoundation/AVFoundation.h>
#import <MediaPlayer/MediaPlayer.h>
#import <objc/runtime.h>
#import <mach-o/dyld.h>
#import <stdint.h>

// CarWithin 1.0.88 (build 156) verified addresses & enum tags:
//   TDSCarKit.NativeReceiver.press(TDSCarKit.CarPlayControl) -> () : 0x1000b5a50
//   TDSCarKit.CarPlayControl raw tags:
//     0 = home (主页)
//     1 = back (返回)
//     2 = select (选择 / 确认)
//     3 = knobPrevious (上一项 ↑)
//     4 = knobNext (下一项 ↓)
//     8 = siri (Siri)

static const uintptr_t kNativeReceiverPressVMAddr = 0x1000b5a50ULL;
static NSString *const kExpectedShortVersion = @"1.0.88";
static NSString *const kExpectedBuildVersion = @"156";

typedef NS_ENUM(NSInteger, ResoControlAction) {
    ResoControlActionDisabled     = -1,
    ResoControlActionHome         = 0,
    ResoControlActionBack         = 1,
    ResoControlActionSelect       = 2,
    ResoControlActionKnobPrevious = 3,
    ResoControlActionKnobNext     = 4,
};

typedef void (*NativeReceiverPressFn)(uint8_t control,
                                      void * __attribute__((swift_context)) selfPtr)
    __attribute__((swiftcall));

static NSString *const kPrefEnabled  = @"reso_mk_enabled_v1";
static NSString *const kPrefKeyA     = @"reso_mk_key_a_v1";
static NSString *const kPrefKeyB     = @"reso_mk_key_b_v1";
static NSString *const kPrefKeyC     = @"reso_mk_key_c_v1";

static NSString *ResoActionTitle(ResoControlAction action) {
    switch (action) {
        case ResoControlActionSelect:       return @"选择（确认）";
        case ResoControlActionBack:         return @"返回";
        case ResoControlActionHome:         return @"主页";
        case ResoControlActionKnobPrevious: return @"上一项（↑）";
        case ResoControlActionKnobNext:     return @"下一项（↓）";
        case ResoControlActionDisabled:     return @"禁用";
    }
    return @"禁用";
}

static NSData *ResoCreateSilentWAVData(void) {
    // 1 second of 8000 Hz, 16-bit mono PCM silence (~16 KB)
    const uint32_t sampleRate = 8000;
    const uint16_t channels = 1;
    const uint16_t bitsPerSample = 16;
    const uint32_t dataSize = sampleRate * channels * (bitsPerSample / 8);
    const uint32_t riffSize = 36 + dataSize;
    const uint32_t byteRate = sampleRate * channels * (bitsPerSample / 8);
    const uint16_t blockAlign = channels * (bitsPerSample / 8);
    const uint32_t fmtSize = 16;
    const uint16_t audioFormat = 1;

    NSMutableData *wav = [NSMutableData dataWithCapacity:44 + dataSize];
    [wav appendBytes:"RIFF" length:4];
    [wav appendBytes:&riffSize length:4];
    [wav appendBytes:"WAVE" length:4];
    [wav appendBytes:"fmt " length:4];
    [wav appendBytes:&fmtSize length:4];
    [wav appendBytes:&audioFormat length:2];
    [wav appendBytes:&channels length:2];
    [wav appendBytes:&sampleRate length:4];
    [wav appendBytes:&byteRate length:4];
    [wav appendBytes:&blockAlign length:2];
    [wav appendBytes:&bitsPerSample length:2];
    [wav appendBytes:"data" length:4];
    [wav appendBytes:&dataSize length:4];
    [wav increaseLengthBy:dataSize]; // zero-filled silence
    return wav;
}

@interface ResoMediaKeysManager : NSObject
@property (nonatomic, weak) UIViewController *receiverVC;
@property (nonatomic, strong) UIButton *floatingButton;
@property (nonatomic, strong) AVAudioPlayer *silentPlayer;
@property (nonatomic, strong) NSMutableArray<NSString *> *logs;
@property (nonatomic, assign) BOOL versionCompatible;
@property (nonatomic, assign) BOOL commandsRegistered;
@property (nonatomic, assign) NSTimeInterval lastKeyAFireTime;
+ (instancetype)shared;
- (void)attachToReceiverViewController:(UIViewController *)vc;
@end

@implementation ResoMediaKeysManager

+ (instancetype)shared {
    static ResoMediaKeysManager *instance = nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        instance = [[ResoMediaKeysManager alloc] init];
    });
    return instance;
}

- (instancetype)init {
    self = [super init];
    if (self) {
        _logs = [NSMutableArray array];
        NSDictionary *info = [NSBundle mainBundle].infoDictionary;
        NSString *shortVer = info[@"CFBundleShortVersionString"] ?: @"";
        NSString *buildVer = info[@"CFBundleVersion"] ?: @"";
        _versionCompatible = ([shortVer isEqualToString:kExpectedShortVersion] &&
                              [buildVer isEqualToString:kExpectedBuildVersion]);

        NSUserDefaults *ud = [NSUserDefaults standardUserDefaults];
        if ([ud objectForKey:kPrefEnabled] == nil) {
            [ud setBool:YES forKey:kPrefEnabled];
        }
        if ([ud objectForKey:kPrefKeyA] == nil) {
            [ud setInteger:ResoControlActionSelect forKey:kPrefKeyA];
        }
        if ([ud objectForKey:kPrefKeyB] == nil) {
            [ud setInteger:ResoControlActionBack forKey:kPrefKeyB];
        }
        if ([ud objectForKey:kPrefKeyC] == nil) {
            [ud setInteger:ResoControlActionHome forKey:kPrefKeyC];
        }
        [ud synchronize];

        [[NSNotificationCenter defaultCenter] addObserver:self
                                                 selector:@selector(handleAudioInterruption:)
                                                     name:AVAudioSessionInterruptionNotification
                                                   object:nil];
        [[NSNotificationCenter defaultCenter] addObserver:self
                                                 selector:@selector(handleAppDidBecomeActive:)
                                                     name:UIApplicationDidBecomeActiveNotification
                                                   object:nil];

        [self appendLog:_versionCompatible
            ? @"RESO 插件已加载（适配 1.0.88）"
            : [NSString stringWithFormat:@"版本不匹配：%@ (%@)，已停用发送", shortVer, buildVer]];
    }
    return self;
}

#pragma mark - Preferences

- (BOOL)isEnabled {
    return [[NSUserDefaults standardUserDefaults] boolForKey:kPrefEnabled];
}

- (void)setEnabled:(BOOL)enabled {
    [[NSUserDefaults standardUserDefaults] setBool:enabled forKey:kPrefEnabled];
    [[NSUserDefaults standardUserDefaults] synchronize];
    if (enabled) {
        [self startMediaSession];
        [self appendLog:@"已开启 RESO 媒体键接管"];
    } else {
        [self stopMediaSession];
        [self appendLog:@"已关闭 RESO 媒体键接管"];
    }
    [self updateFloatingButtonAppearance];
}

- (ResoControlAction)actionForKey:(NSString *)prefKey defaultAction:(ResoControlAction)def {
    NSUserDefaults *ud = [NSUserDefaults standardUserDefaults];
    if ([ud objectForKey:prefKey] == nil) return def;
    return [ud integerForKey:prefKey];
}

- (void)setAction:(ResoControlAction)action forKey:(NSString *)prefKey label:(NSString *)label {
    [[NSUserDefaults standardUserDefaults] setInteger:action forKey:prefKey];
    [[NSUserDefaults standardUserDefaults] synchronize];
    [self appendLog:[NSString stringWithFormat:@"%@ 已设为：%@", label, ResoActionTitle(action)]];
}

#pragma mark - Logging

- (void)appendLog:(NSString *)message {
    static NSDateFormatter *fmt = nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        fmt = [[NSDateFormatter alloc] init];
        fmt.dateFormat = @"HH:mm:ss";
    });
    NSString *line = [NSString stringWithFormat:@"%@  %@", [fmt stringFromDate:[NSDate date]], message];
    dispatch_async(dispatch_get_main_queue(), ^{
        [self.logs insertObject:line atIndex:0];
        if (self.logs.count > 12) {
            [self.logs removeLastObject];
        }
    });
}

#pragma mark - NativeReceiver.press Bridge

- (void)sendControlAction:(ResoControlAction)action source:(NSString *)source {
    if (action == ResoControlActionDisabled) {
        [self appendLog:[NSString stringWithFormat:@"%@（已禁用）", source]];
        return;
    }
    if (!self.versionCompatible) {
        [self appendLog:@"版本不匹配，无法发送"];
        return;
    }
    UIViewController *vc = self.receiverVC;
    if (!vc) {
        [self appendLog:[NSString stringWithFormat:@"%@：未找到主界面实例", source]];
        return;
    }
    Ivar ivar = class_getInstanceVariable([vc class], "receiver");
    if (!ivar) {
        [self appendLog:[NSString stringWithFormat:@"%@：未找到 receiver 字段", source]];
        return;
    }
    ptrdiff_t offset = ivar_getOffset(ivar);
    void *receiverPtr = *(void * const *)((const uint8_t *)(__bridge void *)vc + offset);
    if (!receiverPtr) {
        [self appendLog:[NSString stringWithFormat:@"%@：receiver 为空", source]];
        return;
    }

    intptr_t slide = _dyld_get_image_vmaddr_slide(0);
    NativeReceiverPressFn pressFn = (NativeReceiverPressFn)(slide + kNativeReceiverPressVMAddr);
    pressFn((uint8_t)action, receiverPtr);

    [self appendLog:[NSString stringWithFormat:@"%@ → %@", source, ResoActionTitle(action)]];
}

#pragma mark - Media Session & MPRemoteCommandCenter

- (void)registerRemoteCommandsIfNeeded {
    if (self.commandsRegistered) return;
    self.commandsRegistered = YES;

    MPRemoteCommandCenter *cc = [MPRemoteCommandCenter sharedCommandCenter];
    __weak typeof(self) weakSelf = self;

    // A 键（RESO 开机键单击：播放 / 暂停）
    void (^handleKeyA)(NSString *) = ^(NSString *tag) {
        __strong typeof(weakSelf) self = weakSelf;
        if (!self || !self.isEnabled) return;
        NSTimeInterval now = CACurrentMediaTime();
        if (now - self.lastKeyAFireTime < 0.18) return; // 防抖，避免 play/toggle 重复触发
        self.lastKeyAFireTime = now;
        ResoControlAction act = [self actionForKey:kPrefKeyA defaultAction:ResoControlActionSelect];
        [self sendControlAction:act source:[NSString stringWithFormat:@"A键(%@)", tag]];
        [self ensureSilentPlaybackRunning];
    };

    cc.togglePlayPauseCommand.enabled = YES;
    [cc.togglePlayPauseCommand addTargetWithHandler:^MPRemoteCommandHandlerStatus(MPRemoteCommandEvent *event) {
        handleKeyA(@"播放/暂停");
        return MPRemoteCommandHandlerStatusSuccess;
    }];

    cc.playCommand.enabled = YES;
    [cc.playCommand addTargetWithHandler:^MPRemoteCommandHandlerStatus(MPRemoteCommandEvent *event) {
        handleKeyA(@"播放");
        return MPRemoteCommandHandlerStatusSuccess;
    }];

    cc.pauseCommand.enabled = YES;
    [cc.pauseCommand addTargetWithHandler:^MPRemoteCommandHandlerStatus(MPRemoteCommandEvent *event) {
        handleKeyA(@"暂停");
        return MPRemoteCommandHandlerStatusSuccess;
    }];

    // B 键（RESO 上方键单击：上一曲）
    cc.previousTrackCommand.enabled = YES;
    [cc.previousTrackCommand addTargetWithHandler:^MPRemoteCommandHandlerStatus(MPRemoteCommandEvent *event) {
        __strong typeof(weakSelf) self = weakSelf;
        if (!self || !self.isEnabled) return MPRemoteCommandHandlerStatusCommandFailed;
        ResoControlAction act = [self actionForKey:kPrefKeyB defaultAction:ResoControlActionBack];
        [self sendControlAction:act source:@"B键(上一曲)"];
        [self ensureSilentPlaybackRunning];
        return MPRemoteCommandHandlerStatusSuccess;
    }];

    // C 键（RESO 下方键单击：下一曲）
    cc.nextTrackCommand.enabled = YES;
    [cc.nextTrackCommand addTargetWithHandler:^MPRemoteCommandHandlerStatus(MPRemoteCommandEvent *event) {
        __strong typeof(weakSelf) self = weakSelf;
        if (!self || !self.isEnabled) return MPRemoteCommandHandlerStatusCommandFailed;
        ResoControlAction act = [self actionForKey:kPrefKeyC defaultAction:ResoControlActionHome];
        [self sendControlAction:act source:@"C键(下一曲)"];
        [self ensureSilentPlaybackRunning];
        return MPRemoteCommandHandlerStatusSuccess;
    }];
}

- (void)startMediaSession {
    [self registerRemoteCommandsIfNeeded];
    MPRemoteCommandCenter *cc = [MPRemoteCommandCenter sharedCommandCenter];
    cc.togglePlayPauseCommand.enabled = YES;
    cc.playCommand.enabled = YES;
    cc.pauseCommand.enabled = YES;
    cc.previousTrackCommand.enabled = YES;
    cc.nextTrackCommand.enabled = YES;

    [self ensureSilentPlaybackRunning];

    [MPNowPlayingInfoCenter defaultCenter].nowPlayingInfo = @{
        MPMediaItemPropertyTitle: @"CarWithin · RESO 耳机控制",
        MPMediaItemPropertyArtist: @"滚轮上下 · A确认 · B返回 · C主页",
        MPNowPlayingInfoPropertyPlaybackRate: @(1.0),
    };
}

- (void)stopMediaSession {
    if (self.silentPlayer.isPlaying) {
        [self.silentPlayer stop];
    }
    MPRemoteCommandCenter *cc = [MPRemoteCommandCenter sharedCommandCenter];
    cc.togglePlayPauseCommand.enabled = NO;
    cc.playCommand.enabled = NO;
    cc.pauseCommand.enabled = NO;
    cc.previousTrackCommand.enabled = NO;
    cc.nextTrackCommand.enabled = NO;
    [MPNowPlayingInfoCenter defaultCenter].nowPlayingInfo = nil;
}

- (void)ensureSilentPlaybackRunning {
    if (!self.isEnabled) return;
    AVAudioSession *session = [AVAudioSession sharedInstance];
    NSError *err = nil;
    // 不加 MixWithOthers，才能让 iOS 把蓝牙耳机的 A/B/C 媒体键稳定路由给 CarWithin
    [session setCategory:AVAudioSessionCategoryPlayback
                    mode:AVAudioSessionModeDefault
                 options:AVAudioSessionCategoryOptionAllowBluetoothA2DP
                   error:&err];
    [session setActive:YES error:&err];

    if (!self.silentPlayer) {
        NSData *wav = ResoCreateSilentWAVData();
        self.silentPlayer = [[AVAudioPlayer alloc] initWithData:wav error:&err];
        self.silentPlayer.numberOfLoops = -1;
        self.silentPlayer.volume = 0.01f;
        [self.silentPlayer prepareToPlay];
    }
    if (!self.silentPlayer.isPlaying) {
        [self.silentPlayer play];
    }
}

- (void)handleAudioInterruption:(NSNotification *)note {
    NSNumber *typeNum = note.userInfo[AVAudioSessionInterruptionTypeKey];
    if (typeNum.unsignedIntegerValue == AVAudioSessionInterruptionTypeEnded && self.isEnabled) {
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.3 * NSEC_PER_SEC)),
                       dispatch_get_main_queue(), ^{
            [self ensureSilentPlaybackRunning];
        });
    }
}

- (void)handleAppDidBecomeActive:(NSNotification *)note {
    if (self.isEnabled) {
        [self ensureSilentPlaybackRunning];
    }
}

#pragma mark - UI Attachment & Settings Sheet

- (void)attachToReceiverViewController:(UIViewController *)vc {
    self.receiverVC = vc;
    if (self.isEnabled) {
        [self startMediaSession];
    }
    if (!self.floatingButton) {
        UIButton *btn = [UIButton buttonWithType:UIButtonTypeSystem];
        btn.titleLabel.font = [UIFont systemFontOfSize:13 weight:UIFontWeightSemibold];
        btn.layer.cornerRadius = 16;
        btn.layer.borderWidth = 1.0;
        btn.layer.borderColor = [UIColor colorWithWhite:1.0 alpha:0.25].CGColor;
        btn.contentEdgeInsets = UIEdgeInsetsMake(6, 12, 6, 12);
        [btn addTarget:self action:@selector(showSettingsMenu) forControlEvents:UIControlEventTouchUpInside];

        UIPanGestureRecognizer *pan = [[UIPanGestureRecognizer alloc] initWithTarget:self action:@selector(handlePan:)];
        [btn addGestureRecognizer:pan];

        self.floatingButton = btn;
        [self updateFloatingButtonAppearance];
    }
    if (self.floatingButton.superview != vc.view) {
        [vc.view addSubview:self.floatingButton];
        [self.floatingButton sizeToFit];
        CGFloat safeTop = vc.view.safeAreaInsets.top;
        if (safeTop < 20) safeTop = 54;
        CGFloat x = vc.view.bounds.size.width - self.floatingButton.bounds.size.width - 14;
        self.floatingButton.frame = CGRectMake(MAX(14, x), safeTop + 6,
                                               self.floatingButton.bounds.size.width, 32);
    }
    [vc.view bringSubviewToFront:self.floatingButton];
}

- (void)updateFloatingButtonAppearance {
    dispatch_async(dispatch_get_main_queue(), ^{
        BOOL on = self.isEnabled;
        [self.floatingButton setTitle:(on ? @"🎧 RESO 开" : @"🎧 RESO 关")
                             forState:UIControlStateNormal];
        [self.floatingButton setTitleColor:[UIColor whiteColor] forState:UIControlStateNormal];
        self.floatingButton.backgroundColor = on
            ? [UIColor colorWithRed:0.08 green:0.55 blue:0.35 alpha:0.88]
            : [UIColor colorWithWhite:0.22 alpha:0.82];
        [self.floatingButton sizeToFit];
        CGRect f = self.floatingButton.frame;
        f.size.height = 32;
        self.floatingButton.frame = f;
    });
}

- (void)handlePan:(UIPanGestureRecognizer *)pan {
    UIView *v = pan.view;
    UIView *superview = v.superview;
    if (!superview) return;
    CGPoint t = [pan translationInView:superview];
    CGPoint c = CGPointMake(v.center.x + t.x, v.center.y + t.y);
    c.x = MAX(v.bounds.size.width / 2 + 8, MIN(superview.bounds.size.width - v.bounds.size.width / 2 - 8, c.x));
    c.y = MAX(superview.safeAreaInsets.top + 20, MIN(superview.bounds.size.height - superview.safeAreaInsets.bottom - 20, c.y));
    v.center = c;
    [pan setTranslation:CGPointZero inView:superview];
}

- (void)showSettingsMenu {
    UIViewController *vc = self.receiverVC;
    if (!vc) return;

    ResoControlAction actA = [self actionForKey:kPrefKeyA defaultAction:ResoControlActionSelect];
    ResoControlAction actB = [self actionForKey:kPrefKeyB defaultAction:ResoControlActionBack];
    ResoControlAction actC = [self actionForKey:kPrefKeyC defaultAction:ResoControlActionHome];

    NSString *logText = self.logs.count > 0
        ? [[self.logs subarrayWithRange:NSMakeRange(0, MIN((NSUInteger)6, self.logs.count))] componentsJoinedByString:@"\n"]
        : @"暂无按键记录";

    NSString *msg = [NSString stringWithFormat:
                     @"滚轮 E：由原版「车把按键」控制上下\n"
                     @"A 键（播放/暂停）→ %@\n"
                     @"B 键（上一曲）→ %@\n"
                     @"C 键（下一曲）→ %@\n\n"
                     @"最近记录：\n%@",
                     ResoActionTitle(actA), ResoActionTitle(actB), ResoActionTitle(actC), logText];

    UIAlertController *sheet = [UIAlertController alertControllerWithTitle:@"RESO Pro 耳机按键"
                                                                   message:msg
                                                            preferredStyle:UIAlertControllerStyleActionSheet];
    sheet.popoverPresentationController.sourceView = self.floatingButton;
    sheet.popoverPresentationController.sourceRect = self.floatingButton.bounds;

    BOOL on = self.isEnabled;
    [sheet addAction:[UIAlertAction actionWithTitle:(on ? @"关闭 RESO 媒体键接管（恢复切歌）" : @"开启 RESO 媒体键接管")
                                              style:(on ? UIAlertActionStyleDestructive : UIAlertActionStyleDefault)
                                            handler:^(UIAlertAction *action) {
        [self setEnabled:!on];
    }]];

    [sheet addAction:[UIAlertAction actionWithTitle:[NSString stringWithFormat:@"设置 A 键（当前：%@）", ResoActionTitle(actA)]
                                              style:UIAlertActionStyleDefault
                                            handler:^(UIAlertAction *action) {
        [self presentActionPickerForPrefKey:kPrefKeyA label:@"A 键（播放/暂停）"];
    }]];

    [sheet addAction:[UIAlertAction actionWithTitle:[NSString stringWithFormat:@"设置 B 键（当前：%@）", ResoActionTitle(actB)]
                                              style:UIAlertActionStyleDefault
                                            handler:^(UIAlertAction *action) {
        [self presentActionPickerForPrefKey:kPrefKeyB label:@"B 键（上一曲）"];
    }]];

    [sheet addAction:[UIAlertAction actionWithTitle:[NSString stringWithFormat:@"设置 C 键（当前：%@）", ResoActionTitle(actC)]
                                              style:UIAlertActionStyleDefault
                                            handler:^(UIAlertAction *action) {
        [self presentActionPickerForPrefKey:kPrefKeyC label:@"C 键（下一曲）"];
    }]];

    [sheet addAction:[UIAlertAction actionWithTitle:@"测试发送「选择（确认）」"
                                              style:UIAlertActionStyleDefault
                                            handler:^(UIAlertAction *action) {
        [self sendControlAction:ResoControlActionSelect source:@"手动测试"];
    }]];

    [sheet addAction:[UIAlertAction actionWithTitle:@"取消" style:UIAlertActionStyleCancel handler:nil]];
    [vc presentViewController:sheet animated:YES completion:nil];
}

- (void)presentActionPickerForPrefKey:(NSString *)prefKey label:(NSString *)label {
    UIViewController *vc = self.receiverVC;
    if (!vc) return;

    UIAlertController *picker = [UIAlertController alertControllerWithTitle:label
                                                                    message:@"选择要发送给 CarPlay 的操作"
                                                             preferredStyle:UIAlertControllerStyleActionSheet];
    picker.popoverPresentationController.sourceView = self.floatingButton;
    picker.popoverPresentationController.sourceRect = self.floatingButton.bounds;

    NSArray<NSNumber *> *choices = @[
        @(ResoControlActionSelect),
        @(ResoControlActionBack),
        @(ResoControlActionHome),
        @(ResoControlActionKnobPrevious),
        @(ResoControlActionKnobNext),
        @(ResoControlActionDisabled),
    ];

    for (NSNumber *num in choices) {
        ResoControlAction act = num.integerValue;
        [picker addAction:[UIAlertAction actionWithTitle:ResoActionTitle(act)
                                                   style:UIAlertActionStyleDefault
                                                 handler:^(UIAlertAction *action) {
            [self setAction:act forKey:prefKey label:label];
        }]];
    }
    [picker addAction:[UIAlertAction actionWithTitle:@"取消" style:UIAlertActionStyleCancel handler:nil]];
    [vc presentViewController:picker animated:YES completion:nil];
}

@end

#pragma mark - Swizzle ReceiverViewController.viewDidAppear:

static void (*orig_viewDidAppear)(id, SEL, BOOL) = NULL;

static void hooked_viewDidAppear(id self, SEL _cmd, BOOL animated) {
    if (orig_viewDidAppear) {
        orig_viewDidAppear(self, _cmd, animated);
    }
    [[ResoMediaKeysManager shared] attachToReceiverViewController:(UIViewController *)self];
}

__attribute__((constructor))
static void ResoMediaKeysInit(void) {
    dispatch_async(dispatch_get_main_queue(), ^{
        Class cls = NSClassFromString(@"_TtC9TDSCarKit22ReceiverViewController");
        if (!cls) return;
        SEL sel = @selector(viewDidAppear:);
        Method m = class_getInstanceMethod(cls, sel);
        if (!m) return;
        orig_viewDidAppear = (void (*)(id, SEL, BOOL))method_getImplementation(m);
        method_setImplementation(m, (IMP)hooked_viewDidAppear);
    });
}
