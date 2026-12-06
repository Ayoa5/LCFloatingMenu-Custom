#import <UIKit/UIKit.h>

NS_ASSUME_NONNULL_BEGIN

/// 内置特殊转盘槽位标识
extern NSString *const LCOrbitWheelHomeIdentity;
extern NSString *const LCOrbitWheelPreviousAppIdentity;
extern NSString *const LCOrbitWheelToggleAwakeIdentity;

typedef NS_ENUM(NSInteger, LCOrbitWheelTier) {
    LCOrbitWheelTierCancel = 0, // 中心死区：松手取消
    LCOrbitWheelTierItem   = 1, // 扇环图标区：松手执行/切换对应槽位
    LCOrbitWheelTierHome   = 2, // 环外拉出区：松手快速返回主页
};

/// 转盘选择结果
typedef struct {
    LCOrbitWheelTier tier;
    NSInteger index; // 当 tier == LCOrbitWheelTierItem 时有效，否则为 NSNotFound
} LCOrbitWheelSelection;

/// 毛玻璃扇环转盘组件：
/// - 原生毛玻璃（UIVisualEffectView + 精密环形扇区遮罩 + 细高光内描边）
/// - 实时磁吸高亮扇叶 + 选中项弹性放大与外移
/// - 悬浮胶囊 HUD 实时显示当前瞄准的应用/动作名称
/// - 上下安全区与灵动岛自动避让（不会裁出屏幕外）
/// - 中心死区 + 滞后角防抖 + 精细触觉反馈节流
@interface LCOrbitWheel : NSObject

+ (instancetype)sharedWheel;

@property (nonatomic, assign, readonly, getter=isActive) BOOL active;
@property (nonatomic, assign, readonly) LCOrbitWheelTier tier;
@property (nonatomic, assign, readonly) NSInteger hoverIndex;

/// 启动转盘
/// @param hostView 承载视图（overlayView）
/// @param center   触发起点（通常是微珠中心）
/// @param items    槽位数据数组（每项含 title / identity / iconView 或 iconImage / subtitle / symbol）
/// @param homeGap  超出外环多少 pt 触发快速回桌面（<=0 则禁用环外拉回桌面）
/// @param darkMode 是否深色外观
/// @param accent   当前主题强调色
/// @param hapticStrength 触觉强度 (0.0 ~ 1.0)
- (void)beginInView:(UIView *)hostView
             center:(CGPoint)center
              items:(NSArray<NSDictionary *> *)items
            homeGap:(CGFloat)homeGap
           darkMode:(BOOL)darkMode
             accent:(UIColor *)accent
     hapticStrength:(CGFloat)hapticStrength;

/// 手指移动时更新命中状态
- (void)updatePoint:(CGPoint)point;

/// 结束手势并返回最终命中结果，同时播放收起动画
- (LCOrbitWheelSelection)finishAndTeardown;

/// 强制取消并立刻清理视图
- (void)cancel;

@end

NS_ASSUME_NONNULL_END
