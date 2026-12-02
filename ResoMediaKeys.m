#import <Foundation/Foundation.h>
#import <UIKit/UIKit.h>
#import <AVFoundation/AVFoundation.h>
#import <MediaPlayer/MediaPlayer.h>
#import <QuartzCore/QuartzCore.h>
#import <CoreGraphics/CoreGraphics.h>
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

static NSString *const kPrefEnabled        = @"reso_mk_enabled_v1";
static NSString *const kPrefFastWheel      = @"reso_mk_fast_wheel_v2";
static NSString *const kPrefFlickConfirm   = @"reso_mk_flick_confirm_v3";
static NSString *const kPrefFlickWindowMs  = @"reso_mk_flick_win_ms_v41";
static NSString *const kPrefTargetVolume   = @"reso_mk_target_vol_v4";
static NSString *const kPrefKeyA           = @"reso_mk_key_a_v1";
static NSString *const kPrefKeyB           = @"reso_mk_key_b_v1";
static NSString *const kPrefKeyC           = @"reso_mk_key_c_v1";

static void *kResoVolumeKVOContext = &kResoVolumeKVOContext;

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
    [wav increaseLengthBy:dataSize];
    return wav;
}

@interface ResoMediaKeysManager : NSObject
@property (nonatomic, weak) UIViewController *receiverVC;
@property (nonatomic, strong) UIButton *floatingButton;
@property (nonatomic, strong) AVAudioPlayer *silentPlayer;
@property (nonatomic, strong) MPVolumeView *hiddenVolumeView;
@property (nonatomic, weak) UISlider *volumeSlider;
@property (nonatomic, strong) NSMutableArray<NSString *> *logs;
@property (nonatomic, assign) BOOL versionCompatible;
@property (nonatomic, assign) BOOL commandsRegistered;
@property (nonatomic, assign) BOOL volumeObserving;
@property (nonatomic, assign) float lastObservedVolume;
@property (nonatomic, assign) NSTimeInterval ignoreVolumeUntil;
@property (nonatomic, assign) int lastWheelDir;
@property (nonatomic, assign) NSTimeInterval lastWheelTime;
@property (nonatomic, assign) NSTimeInterval flickConfirmCooldownUntil;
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
        _lastObservedVolume = -1.0f;
        NSDictionary *info = [NSBundle mainBundle].infoDictionary;
        NSString *shortVer = info[@"CFBundleShortVersionString"] ?: @"";
        NSString *buildVer = info[@"CFBundleVersion"] ?: @"";
        _versionCompatible = ([shortVer isEqualToString:kExpectedShortVersion] &&
                              [buildVer isEqualToString:kExpectedBuildVersion]);

        NSUserDefaults *ud = [NSUserDefaults standardUserDefaults];
        if ([ud objectForKey:kPrefEnabled] == nil) {
            [ud setBool:YES forKey:kPrefEnabled];
        }
        if ([ud objectForKey:kPrefFastWheel] == nil) {
            [ud setBool:YES forKey:kPrefFastWheel];
        }
        if ([ud objectForKey:kPrefFlickConfirm] == nil) {
            [ud setBool:YES forKey:kPrefFlickConfirm];
        }
        if ([ud objectForKey:kPrefFlickWindowMs] == nil) {
            [ud setInteger:1500 forKey:kPrefFlickWindowMs];
        }
        if ([ud objectForKey:kPrefTargetVolume] == nil) {
            [ud setInteger:50 forKey:kPrefTargetVolume];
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
            ? @"RESO v4.1 已加载（1.5秒反向一搓确认）"
            : [NSString stringWithFormat:@"版本不匹配：%@ (%@)，已停用", shortVer, buildVer]];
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
        if (self.isFastWheelEnabled) {
            [self startFastWheelObserver];
        }
        [self appendLog:@"已开启 RESO 耳机接管"];
    } else {
        [self stopFastWheelObserver];
        [self stopMediaSession];
        [self appendLog:@"已关闭 RESO 耳机接管"];
    }
    [self updateFloatingButtonAppearance];
}

- (BOOL)isFastWheelEnabled {
    return [[NSUserDefaults standardUserDefaults] boolForKey:kPrefFastWheel];
}

- (void)setFastWheelEnabled:(BOOL)enabled {
    [[NSUserDefaults standardUserDefaults] setBool:enabled forKey:kPrefFastWheel];
    [[NSUserDefaults standardUserDefaults] synchronize];
    if (enabled && self.isEnabled) {
        [self startFastWheelObserver];
        [self appendLog:@"已开启极速滚轮（瞬时回弹）"];
    } else {
        [self stopFastWheelObserver];
        [self appendLog:@"已关闭极速滚轮（滚轮恢复调音量）"];
    }
}

- (BOOL)isFlickConfirmEnabled {
    return [[NSUserDefaults standardUserDefaults] boolForKey:kPrefFlickConfirm];
}

- (void)setFlickConfirmEnabled:(BOOL)enabled {
    [[NSUserDefaults standardUserDefaults] setBool:enabled forKey:kPrefFlickConfirm];
    [[NSUserDefaults standardUserDefaults] synchronize];
    [self appendLog:enabled ? @"已开启反向一搓确认" : @"已关闭反向一搓确认"];
}

- (NSInteger)flickWindowMs {
    NSInteger ms = [[NSUserDefaults standardUserDefaults] integerForKey:kPrefFlickWindowMs];
    if (ms < 500 || ms > 3000) return 1500;
    return ms;
}

- (void)setFlickWindowMs:(NSInteger)ms {
    [[NSUserDefaults standardUserDefaults] setInteger:ms forKey:kPrefFlickWindowMs];
    [[NSUserDefaults standardUserDefaults] synchronize];
    [self appendLog:[NSString stringWithFormat:@"一搓确认窗口已设为 %.1f 秒", ms / 1000.0]];
}

- (NSInteger)targetVolumePercent {
    NSInteger v = [[NSUserDefaults standardUserDefaults] integerForKey:kPrefTargetVolume];
    if (v < 20 || v > 80) return 50;
    return v;
}

- (void)setTargetVolumePercent:(NSInteger)percent {
    if (percent < 20) percent = 20;
    if (percent > 80) percent = 80;
    [[NSUserDefaults standardUserDefaults] setInteger:percent forKey:kPrefTargetVolume];
    [[NSUserDefaults standardUserDefaults] synchronize];
    [self appendLog:[NSString stringWithFormat:@"目标音量已设为 %ld%%", (long)percent]];
    [self snapBackToTargetVolume];
}

- (ResoControlAction)actionForKey:(NSString *)prefKey defaultAction:(ResoControlAction)def {
    NSUserDefaults *ud = [NSUserDefaults standardUserDefaults];
    if ([ud objectForKey:prefKey] == nil) return def;
    return [ud integerForKey:prefKey];
}

- (void)setAction:(ResoControlAction)action forKey:(NSString *)prefKey label:(NSString *)label {
    [[NSUserDefaults standardUserDefaults] setInteger:action forKey:prefKey];
    [[NSUserDefaults standardUserDefaults] synchronize];
    [self appendLog:[NSString stringWithFormat:@"%@ → %@", label, ResoActionTitle(action)]];
}

#pragma mark - Logging

- (void)appendLog:(NSString *)message {
    static NSDateFormatter *fmt = nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        fmt = [[NSDateFormatter alloc] init];
        fmt.dateFormat = @"HH:mm:ss.S";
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
    void (^work)(void) = ^{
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
            [self appendLog:[NSString stringWithFormat:@"%@：未找到主界面", source]];
            return;
        }
        Ivar ivar = class_getInstanceVariable([vc class], "receiver");
        if (!ivar) {
            [self appendLog:[NSString stringWithFormat:@"%@：未找到 receiver", source]];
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

        if (source.length > 0) {
            [self appendLog:[NSString stringWithFormat:@"%@ → %@", source, ResoActionTitle(action)]];
        }
    };

    if ([NSThread isMainThread]) {
        work();
    } else {
        dispatch_async(dispatch_get_main_queue(), work);
    }
}

#pragma mark - Fast Scroll Wheel (Instant Snap-Back + 200ms Short Cooldown + Flick-Back Confirm)

- (UISlider *)findSliderInView:(UIView *)view {
    for (UIView *sub in view.subviews) {
        if ([sub isKindOfClass:[UISlider class]]) {
            return (UISlider *)sub;
        }
        UISlider *nested = [self findSliderInView:sub];
        if (nested) return nested;
    }
    return nil;
}

- (void)ensureVolumeSliderAttached {
    UIViewController *vc = self.receiverVC;
    if (!vc) return;
    if (!self.hiddenVolumeView) {
        MPVolumeView *vv = [[MPVolumeView alloc] initWithFrame:CGRectMake(-1000, -1000, 100, 30)];
        vv.alpha = 0.001;
        vv.userInteractionEnabled = NO;
        self.hiddenVolumeView = vv;
    }
    if (self.hiddenVolumeView.superview != vc.view) {
        [vc.view addSubview:self.hiddenVolumeView];
    }
    if (!self.volumeSlider) {
        self.volumeSlider = [self findSliderInView:self.hiddenVolumeView];
    }
}

- (void)snapBackToTargetVolume {
    float target = (float)[self targetVolumePercent] / 100.0f;
    dispatch_async(dispatch_get_main_queue(), ^{
        [self ensureVolumeSliderAttached];
        if (!self.volumeSlider) return;
        // 瞬时把音量弹回预设舒适值，仅屏蔽 200ms 防止自身回写被误判（比原版 1000ms 快 5 倍）
        self.ignoreVolumeUntil = CACurrentMediaTime() + 0.20;
        self.lastObservedVolume = target;
        self.volumeSlider.value = target;
        [self.volumeSlider sendActionsForControlEvents:UIControlEventValueChanged];
    });
}

- (void)startFastWheelObserver {
    if (self.volumeObserving) return;
    AVAudioSession *session = [AVAudioSession sharedInstance];
    self.lastObservedVolume = session.outputVolume;
    [session addObserver:self
              forKeyPath:@"outputVolume"
                 options:NSKeyValueObservingOptionNew | NSKeyValueObservingOptionOld
                 context:kResoVolumeKVOContext];
    self.volumeObserving = YES;
    [self appendLog:[NSString stringWithFormat:@"极速滚轮已激活（锁定目标 %ld%%）", (long)[self targetVolumePercent]]];
    [self ensureVolumeSliderAttached];
    // 延迟一点点等 MPVolumeView 子视图就绪后把音量归位到目标值
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.3 * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
        if (self.isEnabled && self.isFastWheelEnabled) {
            [self snapBackToTargetVolume];
        }
    });
}

- (void)stopFastWheelObserver {
    if (!self.volumeObserving) return;
    @try {
        [[AVAudioSession sharedInstance] removeObserver:self
                                             forKeyPath:@"outputVolume"
                                                context:kResoVolumeKVOContext];
    } @catch (__unused NSException *e) {
    }
    self.volumeObserving = NO;
}

- (void)observeValueForKeyPath:(NSString *)keyPath
                      ofObject:(id)object
                        change:(NSDictionary<NSKeyValueChangeKey,id> *)change
                       context:(void *)context {
    if (context != kResoVolumeKVOContext) {
        [super observeValueForKeyPath:keyPath ofObject:object change:change context:context];
        return;
    }
    if (!self.isEnabled || !self.isFastWheelEnabled) return;

    float newVol = [change[NSKeyValueChangeNewKey] floatValue];
    NSTimeInterval now = CACurrentMediaTime();
    if (now < self.ignoreVolumeUntil) {
        self.lastObservedVolume = newVol;
        return;
    }

    float target = (float)[self targetVolumePercent] / 100.0f;
    float baseVol = (self.lastObservedVolume >= 0.0f) ? self.lastObservedVolume : target;
    float delta = newVol - baseVol;
    if (fabsf(delta) < 0.005f) {
        return;
    }
    self.lastObservedVolume = newVol;

    int dir = (delta > 0.0f) ? 1 : -1;

    // 反向一搓确认：RESO 滚轮发包间隔约 0.8~1.1 秒，默认窗口 1.5 秒（可调）
    double flickWinSec = (double)[self flickWindowMs] / 1000.0;
    if (self.isFlickConfirmEnabled &&
        now >= self.flickConfirmCooldownUntil &&
        self.lastWheelDir != 0 &&
        dir == -self.lastWheelDir &&
        (now - self.lastWheelTime) <= flickWinSec) {

        int gapMs = (int)((now - self.lastWheelTime) * 1000.0);
        self.lastWheelDir = 0;
        self.lastWheelTime = 0;
        self.flickConfirmCooldownUntil = now + 0.50;

        // 1. 拉回原焦点
        ResoControlAction restoreAction = (dir > 0) ? ResoControlActionKnobPrevious : ResoControlActionKnobNext;
        [self sendControlAction:restoreAction source:@""];

        // 2. 80ms 后执行确认
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.08 * NSEC_PER_SEC)),
                       dispatch_get_main_queue(), ^{
            [self sendControlAction:ResoControlActionSelect
                             source:[NSString stringWithFormat:@"滚轮一搓(%dms)", gapMs]];
        });

        // 3. 瞬时弹回目标音量，保证听歌音量恒定
        [self snapBackToTargetVolume];
        return;
    }

    // 普通单向滚动：0ms 立刻触发 + 瞬时弹回目标音量（200ms 短冷却）
    self.lastWheelDir = dir;
    self.lastWheelTime = now;
    if (dir > 0) {
        [self sendControlAction:ResoControlActionKnobPrevious source:@"滚轮▲"];
    } else {
        [self sendControlAction:ResoControlActionKnobNext source:@"滚轮▼"];
    }
    [self snapBackToTargetVolume];
}

#pragma mark - Media Session & MPRemoteCommandCenter

- (void)registerRemoteCommandsIfNeeded {
    if (self.commandsRegistered) return;
    self.commandsRegistered = YES;

    MPRemoteCommandCenter *cc = [MPRemoteCommandCenter sharedCommandCenter];
    __weak typeof(self) weakSelf = self;

    void (^handleKeyA)(NSString *) = ^(NSString *tag) {
        __strong typeof(weakSelf) self = weakSelf;
        if (!self || !self.isEnabled) return;
        NSTimeInterval now = CACurrentMediaTime();
        if (now - self.lastKeyAFireTime < 0.18) return;
        self.lastKeyAFireTime = now;
        ResoControlAction act = [self actionForKey:kPrefKeyA defaultAction:ResoControlActionSelect];
        [self sendControlAction:act source:[NSString stringWithFormat:@"A键(%@)", tag]];
        [self ensureSilentPlaybackRunningIfNoMusic];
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

    cc.previousTrackCommand.enabled = YES;
    [cc.previousTrackCommand addTargetWithHandler:^MPRemoteCommandHandlerStatus(MPRemoteCommandEvent *event) {
        __strong typeof(weakSelf) self = weakSelf;
        if (!self || !self.isEnabled) return MPRemoteCommandHandlerStatusCommandFailed;
        ResoControlAction act = [self actionForKey:kPrefKeyB defaultAction:ResoControlActionBack];
        [self sendControlAction:act source:@"B键(上一曲)"];
        [self ensureSilentPlaybackRunningIfNoMusic];
        return MPRemoteCommandHandlerStatusSuccess;
    }];

    cc.nextTrackCommand.enabled = YES;
    [cc.nextTrackCommand addTargetWithHandler:^MPRemoteCommandHandlerStatus(MPRemoteCommandEvent *event) {
        __strong typeof(weakSelf) self = weakSelf;
        if (!self || !self.isEnabled) return MPRemoteCommandHandlerStatusCommandFailed;
        ResoControlAction act = [self actionForKey:kPrefKeyC defaultAction:ResoControlActionHome];
        [self sendControlAction:act source:@"C键(下一曲)"];
        [self ensureSilentPlaybackRunningIfNoMusic];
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

    [self ensureSilentPlaybackRunningIfNoMusic];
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

- (void)ensureSilentPlaybackRunningIfNoMusic {
    if (!self.isEnabled) return;
    AVAudioSession *session = [AVAudioSession sharedInstance];
    // 如果 QQ音乐 / 网易云正在播歌，不抢焦点、不打断音乐
    if (session.otherAudioPlaying) {
        return;
    }

    NSError *err = nil;
    [session setCategory:AVAudioSessionCategoryPlayback
                    mode:AVAudioSessionModeDefault
                 options:0
                   error:&err];
    err = nil;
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
    [MPNowPlayingInfoCenter defaultCenter].nowPlayingInfo = @{
        MPMediaItemPropertyTitle: @"CarWithin · RESO 耳机控制",
        MPMediaItemPropertyArtist: @"滚轮上下 · 来回一搓确认",
        MPNowPlayingInfoPropertyPlaybackRate: @(1.0),
    };
}

- (void)handleAudioInterruption:(NSNotification *)note {
    NSNumber *typeNum = note.userInfo[AVAudioSessionInterruptionTypeKey];
    if (typeNum.unsignedIntegerValue == AVAudioSessionInterruptionTypeEnded && self.isEnabled) {
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.4 * NSEC_PER_SEC)),
                       dispatch_get_main_queue(), ^{
            [self ensureSilentPlaybackRunningIfNoMusic];
        });
    }
}

- (void)handleAppDidBecomeActive:(NSNotification *)note {
    if (self.isEnabled) {
        [self ensureSilentPlaybackRunningIfNoMusic];
    }
}

#pragma mark - UI Attachment & Settings Sheet

- (void)attachToReceiverViewController:(UIViewController *)vc {
    self.receiverVC = vc;
    if (self.isEnabled) {
        [self startMediaSession];
        if (self.isFastWheelEnabled) {
            [self startFastWheelObserver];
        }
    }
    if (!self.floatingButton) {
        UIButton *btn = [UIButton buttonWithType:UIButtonTypeSystem];
        btn.titleLabel.font = [UIFont systemFontOfSize:13 weight:UIFontWeightSemibold];
        btn.layer.cornerRadius = 16;
        btn.layer.borderWidth = 1.0;
        btn.layer.borderColor = [UIColor colorWithWhite:1.0 alpha:0.25].CGColor;
        btn.contentEdgeInsets = UIEdgeInsetsMake(6, 10, 6, 10);
        [btn addTarget:self action:@selector(showSettingsMenu) forControlEvents:UIControlEventTouchUpInside];

        UIPanGestureRecognizer *pan = [[UIPanGestureRecognizer alloc] initWithTarget:self action:@selector(handlePan:)];
        [btn addGestureRecognizer:pan];

        self.floatingButton = btn;
    }
    if (self.floatingButton.superview != vc.view) {
        [vc.view addSubview:self.floatingButton];
        [self updateFloatingButtonAppearanceAndPosition:YES];
    } else {
        [self updateFloatingButtonAppearance];
    }
    [vc.view bringSubviewToFront:self.floatingButton];
}

- (void)updateFloatingButtonAppearance {
    [self updateFloatingButtonAppearanceAndPosition:NO];
}

- (void)updateFloatingButtonAppearanceAndPosition:(BOOL)reposition {
    dispatch_async(dispatch_get_main_queue(), ^{
        BOOL on = self.isEnabled;
        [self.floatingButton setTitle:(on ? @"🎧 RESO 开" : @"🎧 RESO 关")
                             forState:UIControlStateNormal];
        [self.floatingButton setTitleColor:[UIColor whiteColor] forState:UIControlStateNormal];
        self.floatingButton.backgroundColor = on
            ? [UIColor colorWithRed:0.08 green:0.55 blue:0.35 alpha:0.90]
            : [UIColor colorWithWhite:0.22 alpha:0.84];
        [self.floatingButton sizeToFit];

        UIView *superview = self.floatingButton.superview;
        CGRect f = self.floatingButton.frame;
        f.size.width += 4;
        f.size.height = 32;
        if (superview) {
            CGFloat maxX = superview.bounds.size.width - f.size.width - 14;
            if (reposition) {
                CGFloat safeTop = superview.safeAreaInsets.top;
                if (safeTop < 20) safeTop = 54;
                f.origin.x = MAX(14, maxX);
                f.origin.y = safeTop + 44;
            } else if (f.origin.x > maxX) {
                f.origin.x = MAX(14, maxX);
            }
        }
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
    BOOL fastOn = self.isFastWheelEnabled;
    BOOL flickOn = self.isFlickConfirmEnabled;
    NSInteger targetVol = [self targetVolumePercent];

    NSString *logText = self.logs.count > 0
        ? [[self.logs subarrayWithRange:NSMakeRange(0, MIN((NSUInteger)6, self.logs.count))] componentsJoinedByString:@"\n"]
        : @"暂无按键记录";

    NSString *msg = [NSString stringWithFormat:
                     @"极速滚轮：%@（恒定音量 %ld%%）\n"
                     @"反向一搓确认：%@（%.1f秒内上→下/下→上即确认）\n"
                     @"未听歌时：A→%@ · B→%@ · C→%@\n\n"
                     @"最近记录：\n%@",
                     fastOn ? @"开" : @"关", (long)targetVol,
                     flickOn ? @"开" : @"关", [self flickWindowMs] / 1000.0,
                     ResoActionTitle(actA), ResoActionTitle(actB), ResoActionTitle(actC), logText];

    UIAlertController *sheet = [UIAlertController alertControllerWithTitle:@"RESO Pro 耳机按键 v4.1"
                                                                   message:msg
                                                            preferredStyle:UIAlertControllerStyleActionSheet];
    sheet.popoverPresentationController.sourceView = self.floatingButton;
    sheet.popoverPresentationController.sourceRect = self.floatingButton.bounds;

    BOOL on = self.isEnabled;
    [sheet addAction:[UIAlertAction actionWithTitle:(on ? @"关闭 RESO 耳机接管" : @"开启 RESO 耳机接管")
                                              style:(on ? UIAlertActionStyleDestructive : UIAlertActionStyleDefault)
                                            handler:^(UIAlertAction *action) {
        [self setEnabled:!on];
    }]];

    [sheet addAction:[UIAlertAction actionWithTitle:[NSString stringWithFormat:@"设置恒定音量（当前：%ld%%）", (long)targetVol]
                                              style:UIAlertActionStyleDefault
                                            handler:^(UIAlertAction *action) {
        [self presentVolumePicker];
    }]];

    [sheet addAction:[UIAlertAction actionWithTitle:(fastOn ? @"关闭极速滚轮（恢复滚轮调音量）" : @"开启极速滚轮（恒定音量）")
                                              style:UIAlertActionStyleDefault
                                            handler:^(UIAlertAction *action) {
        [self setFastWheelEnabled:!fastOn];
    }]];

    [sheet addAction:[UIAlertAction actionWithTitle:(flickOn ? @"关闭反向一搓确认" : @"开启反向一搓确认")
                                              style:UIAlertActionStyleDefault
                                            handler:^(UIAlertAction *action) {
        [self setFlickConfirmEnabled:!flickOn];
    }]];

    [sheet addAction:[UIAlertAction actionWithTitle:[NSString stringWithFormat:@"设置一搓确认窗口（当前：%.1f秒）", [self flickWindowMs] / 1000.0]
                                              style:UIAlertActionStyleDefault
                                            handler:^(UIAlertAction *action) {
        [self presentFlickWindowPicker];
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

    [sheet addAction:[UIAlertAction actionWithTitle:@"取消" style:UIAlertActionStyleCancel handler:nil]];
    [vc presentViewController:sheet animated:YES completion:nil];
}

- (void)presentFlickWindowPicker {
    UIViewController *vc = self.receiverVC;
    if (!vc) return;
    UIAlertController *picker = [UIAlertController alertControllerWithTitle:@"反向一搓确认时间窗口"
                                                                    message:@"两次反方向滚轮间隔小于此时间即触发确认"
                                                             preferredStyle:UIAlertControllerStyleActionSheet];
    picker.popoverPresentationController.sourceView = self.floatingButton;
    picker.popoverPresentationController.sourceRect = self.floatingButton.bounds;
    for (NSNumber *ms in @[@1000, @1500, @2000, @2500]) {
        [picker addAction:[UIAlertAction actionWithTitle:[NSString stringWithFormat:@"%.1f 秒", ms.integerValue / 1000.0]
                                                   style:UIAlertActionStyleDefault
                                                 handler:^(UIAlertAction *action) {
            [self setFlickWindowMs:ms.integerValue];
        }]];
    }
    [picker addAction:[UIAlertAction actionWithTitle:@"取消" style:UIAlertActionStyleCancel handler:nil]];
    [vc presentViewController:picker animated:YES completion:nil];
}

- (void)presentVolumePicker {
    UIViewController *vc = self.receiverVC;
    if (!vc) return;
    UIAlertController *picker = [UIAlertController alertControllerWithTitle:@"选择骑行恒定音量"
                                                                    message:@"拨滚轮后音量会瞬间弹回此值，避免听歌忽大忽小"
                                                             preferredStyle:UIAlertControllerStyleActionSheet];
    picker.popoverPresentationController.sourceView = self.floatingButton;
    picker.popoverPresentationController.sourceRect = self.floatingButton.bounds;
    for (NSNumber *pct in @[@30, @40, @50, @60, @70, @80]) {
        [picker addAction:[UIAlertAction actionWithTitle:[NSString stringWithFormat:@"%ld%%", (long)pct.integerValue]
                                                   style:UIAlertActionStyleDefault
                                                 handler:^(UIAlertAction *action) {
            [self setTargetVolumePercent:pct.integerValue];
        }]];
    }
    [picker addAction:[UIAlertAction actionWithTitle:@"取消" style:UIAlertActionStyleCancel handler:nil]];
    [vc presentViewController:picker animated:YES completion:nil];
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
