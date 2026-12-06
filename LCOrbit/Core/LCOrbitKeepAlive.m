#import "LCOrbitKeepAlive.h"
#import "LCOrbitStorage.h"
#import "LCOrbitLog.h"
#import <UIKit/UIKit.h>
#import <AVFoundation/AVFoundation.h>

NSNotificationName const LCOrbitKeepAliveStateChangedNotification = @"LCOrbitKeepAliveStateChangedNotification";

static NSString *const KAKeepAliveEnabledKey = @"keepAliveEnabled";
static NSString *const KAKeepAliveMinutesKey = @"keepAliveMinutes";
static NSString *const KAKeepAliveWatchdogKey = @"keepAliveWatchdog";

static NSInteger const KAConsecutiveReviveLimit = 4;

static NSString *KAPrefKey(NSString *key) {
    return [LCOrbitStorage key:key forModule:@"LCFloatingMenu"];
}

static BOOL KABoolPref(NSString *key, BOOL def) {
    id v = [[LCOrbitStorage preferences] objectForKey:KAPrefKey(key)];
    return v ? [v boolValue] : def;
}

static NSInteger KAIntPref(NSString *key, NSInteger def) {
    id v = [[LCOrbitStorage preferences] objectForKey:KAPrefKey(key)];
    return [v isKindOfClass:NSNumber.class] ? [v integerValue] : def;
}

/// 在内存中构造 1 秒 8000Hz 8-bit 单声道无声 PCM WAV（0x80 为 8-bit PCM 零电平，绝无直流爆音）
static NSData *KACreateSilentWavData(void) {
    static NSData *cached = nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        const uint32_t sampleRate = 8000;
        const uint16_t numChannels = 1;
        const uint16_t bitsPerSample = 8;
        const uint32_t dataSize = sampleRate * numChannels * (bitsPerSample / 8);
        const uint32_t chunkSize = 36 + dataSize;
        const uint16_t audioFormat = 1; // PCM
        const uint32_t byteRate = sampleRate * numChannels * (bitsPerSample / 8);
        const uint16_t blockAlign = numChannels * (bitsPerSample / 8);

        NSMutableData *wav = [NSMutableData dataWithCapacity:44 + dataSize];
        [wav appendBytes:"RIFF" length:4];
        uint32_t leChunk = CFSwapInt32HostToLittle(chunkSize);
        [wav appendBytes:&leChunk length:4];
        [wav appendBytes:"WAVEfmt " length:8];
        uint32_t leSubchunk1 = CFSwapInt32HostToLittle(16);
        [wav appendBytes:&leSubchunk1 length:4];
        uint16_t leFormat = CFSwapInt16HostToLittle(audioFormat);
        [wav appendBytes:&leFormat length:2];
        uint16_t leChannels = CFSwapInt16HostToLittle(numChannels);
        [wav appendBytes:&leChannels length:2];
        uint32_t leSampleRate = CFSwapInt32HostToLittle(sampleRate);
        [wav appendBytes:&leSampleRate length:4];
        uint32_t leByteRate = CFSwapInt32HostToLittle(byteRate);
        [wav appendBytes:&leByteRate length:4];
        uint16_t leBlockAlign = CFSwapInt16HostToLittle(blockAlign);
        [wav appendBytes:&leBlockAlign length:2];
        uint16_t leBits = CFSwapInt16HostToLittle(bitsPerSample);
        [wav appendBytes:&leBits length:2];
        [wav appendBytes:"data" length:4];
        uint32_t leDataSize = CFSwapInt32HostToLittle(dataSize);
        [wav appendBytes:&leDataSize length:4];

        // 8-bit unsigned PCM 的绝对静音中点是 0x80（128），填 0x00 会产生直流跳变爆音
        void *silence = malloc(dataSize);
        if (silence) {
            memset(silence, 0x80, dataSize);
            [wav appendBytes:silence length:dataSize];
            free(silence);
        }
        cached = [wav copy];
    });
    return cached;
}

@implementation LCOrbitKeepAlive {
    AVAudioPlayer *_player;
    dispatch_source_t _watchdog;
    NSDate *_startedAt;
    NSUInteger _tickCount;
    NSInteger _reviveFailures;
    BOOL _observersInstalled;
    BOOL _inBackground;
    BOOL _interrupted;
    UIBackgroundTaskIdentifier _bgTask;
}

+ (instancetype)shared {
    static LCOrbitKeepAlive *instance = nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        instance = [LCOrbitKeepAlive new];
    });
    return instance;
}

- (instancetype)init {
    if ((self = [super init])) {
        _bgTask = UIBackgroundTaskInvalid;
    }
    return self;
}

- (BOOL)enabled {
    return KABoolPref(KAKeepAliveEnabledKey, NO);
}

- (NSInteger)limitMinutes {
    NSInteger m = KAIntPref(KAKeepAliveMinutesKey, 30);
    if (m < 0) return 0;
    if (m > 180) return 180;
    return m;
}

- (BOOL)watchdogEnabled {
    return KABoolPref(KAKeepAliveWatchdogKey, YES);
}

- (BOOL)running {
    return _player != nil && _player.isPlaying;
}

- (NSTimeInterval)elapsed {
    if (!_startedAt) return 0;
    return MAX(0, -[ _startedAt timeIntervalSinceNow]);
}

- (NSTimeInterval)remainingSeconds {
    NSInteger limit = [self limitMinutes];
    if (limit <= 0 || !_startedAt) return -1;
    NSTimeInterval rem = (NSTimeInterval)limit * 60.0 - [self elapsed];
    return MAX(0, rem);
}

- (NSString *)statusBadgeText {
    if (![self enabled]) return nil;
    NSInteger limit = [self limitMinutes];
    if ([self running]) {
        NSTimeInterval rem = [self remainingSeconds];
        if (rem >= 0) {
            NSInteger mins = (NSInteger)ceil(rem / 60.0);
            return [NSString stringWithFormat:@"保活中 %ldm", (long)MAX(1, mins)];
        }
        return @"保活中";
    }
    if (limit <= 0) return @"保活待命 · 不限时";
    return [NSString stringWithFormat:@"保活待命 %ldm", (long)limit];
}

- (void)notifyStateChanged {
    dispatch_async(dispatch_get_main_queue(), ^{
        [NSNotificationCenter.defaultCenter postNotificationName:LCOrbitKeepAliveStateChangedNotification object:self];
    });
}

- (void)installObservers {
    if (_observersInstalled) return;
    _observersInstalled = YES;
    NSNotificationCenter *nc = NSNotificationCenter.defaultCenter;
    [nc addObserver:self selector:@selector(didEnterBackground:) name:UIApplicationDidEnterBackgroundNotification object:nil];
    [nc addObserver:self selector:@selector(willEnterForeground:) name:UIApplicationWillEnterForegroundNotification object:nil];
    [nc addObserver:self selector:@selector(willEnterForeground:) name:UIApplicationDidBecomeActiveNotification object:nil];
    [nc addObserver:self selector:@selector(audioInterrupted:) name:AVAudioSessionInterruptionNotification object:nil];
    [nc addObserver:self selector:@selector(audioRouteChanged:) name:AVAudioSessionRouteChangeNotification object:nil];
    [nc addObserver:self selector:@selector(mediaServicesReset:) name:AVAudioSessionMediaServicesWereResetNotification object:nil];
}

- (void)refreshConfiguration {
    if (![self enabled]) {
        [self stop];
    } else if (_inBackground && ![self running] && !_interrupted) {
        [self startPlayback];
    }
    [self notifyStateChanged];
}

- (void)endBackgroundTransitionTask {
    if (_bgTask != UIBackgroundTaskInvalid) {
        UIBackgroundTaskIdentifier task = _bgTask;
        _bgTask = UIBackgroundTaskInvalid;
        [UIApplication.sharedApplication endBackgroundTask:task];
    }
}

- (void)didEnterBackground:(NSNotification *)note {
    (void)note;
    _inBackground = YES;
    _interrupted = NO;
    _reviveFailures = 0;
    if (![self enabled]) return;

    // 申请短暂后台过渡任务，确保音频会话与播放器在系统冻结进程前启动完成
    [self endBackgroundTransitionTask];
    __weak typeof(self) weakSelf = self;
    _bgTask = [UIApplication.sharedApplication beginBackgroundTaskWithName:@"LCOrbit.KeepAlive" expirationHandler:^{
        [weakSelf endBackgroundTransitionTask];
    }];

    [self startPlayback];
    [self endBackgroundTransitionTask];
}

- (void)willEnterForeground:(NSNotification *)note {
    (void)note;
    _inBackground = NO;
    _interrupted = NO;
    _reviveFailures = 0;
    [self endBackgroundTransitionTask];
    if (_player || _watchdog || _startedAt) {
        [self stop];
    }
}

- (void)audioInterrupted:(NSNotification *)note {
    NSDictionary *info = note.userInfo;
    NSUInteger type = [info[AVAudioSessionInterruptionTypeKey] unsignedIntegerValue];
    dispatch_async(dispatch_get_main_queue(), ^{
        if (type == AVAudioSessionInterruptionTypeBegan) {
            self->_interrupted = YES;
            [self->_player pause];
            [self notifyStateChanged];
        } else if (type == AVAudioSessionInterruptionTypeEnded) {
            self->_interrupted = NO;
            if (self->_inBackground && [self enabled]) {
                NSInteger limit = [self limitMinutes];
                if (limit > 0 && [self elapsed] >= (NSTimeInterval)limit * 60.0) {
                    [self stop];
                    return;
                }
                [self startPlayback];
            }
        }
    });
}

- (void)audioRouteChanged:(NSNotification *)note {
    NSUInteger reason = [note.userInfo[AVAudioSessionRouteChangeReasonKey] unsignedIntegerValue];
    if (reason != AVAudioSessionRouteChangeReasonOldDeviceUnavailable) return;
    dispatch_async(dispatch_get_main_queue(), ^{
        if (self->_inBackground && [self enabled] && !self->_interrupted && ![self running]) {
            [LCOrbitLog appendEvent:@"keepalive-revive" details:@"route-changed" kind:@"runtime"];
            [self startPlayback];
        }
    });
}

- (void)mediaServicesReset:(NSNotification *)note {
    (void)note;
    dispatch_async(dispatch_get_main_queue(), ^{
        self->_player = nil;
        if (self->_inBackground && [self enabled] && !self->_interrupted) {
            [LCOrbitLog appendEvent:@"keepalive-revive" details:@"media-services-reset" kind:@"runtime"];
            [self startPlayback];
        }
    });
}

- (void)startPlayback {
    if (![self enabled] || !_inBackground) return;

    AVAudioSession *session = AVAudioSession.sharedInstance;
    NSError *sessionError = nil;
    // 严格仅使用 MixWithOthers，禁止 DuckOthers，绝不打断或压低用户的音乐/视频/播客
    BOOL catOK = [session setCategory:AVAudioSessionCategoryPlayback
                          withOptions:AVAudioSessionCategoryOptionMixWithOthers
                                error:&sessionError];
    if (!catOK) {
        [LCOrbitLog appendEvent:@"keepalive-session-failed"
                        details:sessionError.localizedDescription ?: @"category-error"
                           kind:@"runtime"];
        return;
    }

    NSError *activeError = nil;
    if (![session setActive:YES error:&activeError]) {
        [LCOrbitLog appendEvent:@"keepalive-session-failed"
                        details:activeError.localizedDescription ?: @"activate-error"
                           kind:@"runtime"];
        return;
    }

    if (!_player) {
        NSError *playerError = nil;
        AVAudioPlayer *player = [[AVAudioPlayer alloc] initWithData:KACreateSilentWavData() error:&playerError];
        if (!player || playerError) {
            [LCOrbitLog appendEvent:@"keepalive-player-failed"
                            details:playerError.localizedDescription ?: @"init-failed"
                               kind:@"runtime"];
            return;
        }
        player.numberOfLoops = -1;
        player.volume = 0.0001f; // 非 0 防止极端 iOS 版本优化掉静音流，同时物理不可听见
        [player prepareToPlay];
        _player = player;
    }

    if (![_player play]) {
        [LCOrbitLog appendEvent:@"keepalive-player-failed" details:@"play-returned-no" kind:@"runtime"];
        return;
    }

    if (!_startedAt) {
        _startedAt = [NSDate date];
        _tickCount = 0;
        [LCOrbitLog appendEvent:@"keepalive-start"
                        details:[NSString stringWithFormat:@"limit=%ldm watchdog=%d",
                                 (long)[self limitMinutes], (int)[self watchdogEnabled]]
                           kind:@"runtime"];
    }
    _reviveFailures = 0;
    [self armWatchdog];
    [self notifyStateChanged];
}

- (void)armWatchdog {
    if (_watchdog) {
        dispatch_source_cancel(_watchdog);
        _watchdog = nil;
    }
    if (![self enabled] || !_inBackground) return;
    // 只有需要超时检查或看门狗续播时才挂定时器，每 15 秒省电唤醒一次（leeway 2 秒对齐）
    if ([self limitMinutes] <= 0 && ![self watchdogEnabled]) return;

    dispatch_source_t timer = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, dispatch_get_main_queue());
    dispatch_source_set_timer(timer,
                              dispatch_time(DISPATCH_TIME_NOW, (int64_t)(15 * NSEC_PER_SEC)),
                              (uint64_t)(15 * NSEC_PER_SEC),
                              (uint64_t)(2 * NSEC_PER_SEC));
    __weak typeof(self) weakSelf = self;
    dispatch_source_set_event_handler(timer, ^{
        [weakSelf tick];
    });
    _watchdog = timer;
    dispatch_resume(timer);
}

- (void)tick {
    _tickCount++;
    if (!_inBackground || ![self enabled]) {
        [self stop];
        return;
    }

    NSInteger limit = [self limitMinutes];
    if (limit > 0 && [self elapsed] >= (NSTimeInterval)limit * 60.0) {
        [LCOrbitLog appendEvent:@"keepalive-limit"
                        details:[NSString stringWithFormat:@"elapsed=%.0fs limit=%ldm", [self elapsed], (long)limit]
                           kind:@"runtime"];
        [self stop];
        return;
    }

    if ([self watchdogEnabled] && !_interrupted && ![self running]) {
        _reviveFailures++;
        if (_reviveFailures > KAConsecutiveReviveLimit) {
            [LCOrbitLog appendEvent:@"keepalive-stop" details:@"watchdog-circuit-breaker" kind:@"runtime"];
            [self stop];
            return;
        }
        [LCOrbitLog appendEvent:@"keepalive-revive"
                        details:[NSString stringWithFormat:@"attempt=%ld", (long)_reviveFailures]
                           kind:@"runtime"];
        [self startPlayback];
    }
}

- (void)stop {
    BOOL wasActive = (_player != nil || _startedAt != nil || _watchdog != nil);
    NSTimeInterval duration = [self elapsed];

    if (_watchdog) {
        dispatch_source_cancel(_watchdog);
        _watchdog = nil;
    }
    if (_player) {
        [_player stop];
        _player = nil;
    }
    _startedAt = nil;
    _tickCount = 0;

    if (wasActive) {
        // 温柔归还音频会话，通知之前可能活跃的系统音乐继续正常播放
        NSError *deactivateError = nil;
        [AVAudioSession.sharedInstance setActive:NO
                                     withOptions:AVAudioSessionSetActiveOptionNotifyOthersOnDeactivation
                                           error:&deactivateError];
        [LCOrbitLog appendEvent:@"keepalive-stop"
                        details:[NSString stringWithFormat:@"elapsed=%.0fs", duration]
                           kind:@"runtime"];
        [self notifyStateChanged];
    }
}

@end
