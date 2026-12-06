#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

/// 后台保活运行状态变更通知（始终在主线程派发）
extern NSNotificationName const LCOrbitKeepAliveStateChangedNotification;

/// 后台静音保活引擎：
/// - 仅在进入后台且用户开启保活时激活 AVAudioSession 并播放内存全零静音 WAV；
/// - 严格使用 MixWithOthers，绝不打断或压低用户正在播放的音乐/播客/视频；
/// - 回到前台立即停播并释放音频会话；
/// - 自动处理来电中断、耳机拔出路由变更与媒体服务重置，并内置超时自动释放与失败熔断。
@interface LCOrbitKeepAlive : NSObject

+ (instancetype)shared;

/// 安装生命周期与音频会话监听（幂等，可在任意时机调用）
- (void)installObservers;

/// 配置发生变化时调用（例如开关关闭或缩短保活时长）
- (void)refreshConfiguration;

/// 是否开启后台保活
- (BOOL)enabled;

/// 保活上限时长（分钟，0 表示不限时）
- (NSInteger)limitMinutes;

/// 是否开启看门狗自动续播
- (BOOL)watchdogEnabled;

/// 当前是否正在后台执行保活
- (BOOL)running;

/// 本次保活已持续秒数
- (NSTimeInterval)elapsed;

/// 距离自动停止的剩余秒数（未运行或无上限时返回 -1）
- (NSTimeInterval)remainingSeconds;

/// 供菜单顶栏展示的简洁状态文案（未启用返回 nil）
- (nullable NSString *)statusBadgeText;

/// 立即停止保活并释放音频会话
- (void)stop;

@end

NS_ASSUME_NONNULL_END
