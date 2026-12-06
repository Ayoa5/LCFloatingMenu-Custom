#import "LCOrbitWheel.h"
#import <QuartzCore/QuartzCore.h>
#import <math.h>

NSString *const LCOrbitWheelHomeIdentity = @"__fm.wheel.home__";
NSString *const LCOrbitWheelPreviousAppIdentity = @"__fm.wheel.prev__";
NSString *const LCOrbitWheelToggleAwakeIdentity = @"__fm.wheel.awake__";

static const CGFloat kWheelDeadZoneRadius = 26.0;
static const CGFloat kWheelHysteresisRad  = 0.052; // ~3 度边界防抖
static const CFTimeInterval kWheelHapticMinInterval = 0.045;

static inline CGFloat WClamp(CGFloat v, CGFloat lo, CGFloat hi) {
    return fmax(lo, fmin(hi, v));
}

/// 构造一段圆角闭合扇环路径（顺时针从 startAngle 到 endAngle）
static UIBezierPath *WCreateAnnularSectorPath(CGPoint center,
                                              CGFloat innerR,
                                              CGFloat outerR,
                                              CGFloat startAngle,
                                              CGFloat endAngle) {
    UIBezierPath *path = [UIBezierPath bezierPath];
    [path addArcWithCenter:center radius:outerR startAngle:startAngle endAngle:endAngle clockwise:YES];
    [path addArcWithCenter:center radius:innerR startAngle:endAngle endAngle:startAngle clockwise:NO];
    [path closePath];
    return path;
}

@implementation LCOrbitWheel {
    BOOL _active;
    BOOL _facingLeft;
    BOOL _darkMode;
    LCOrbitWheelTier _tier;
    NSInteger _hoverIndex;
    CGPoint _center;
    CGFloat _innerRadius;
    CGFloat _radius;
    CGFloat _outerRadius;
    CGFloat _baseAngle;
    CGFloat _halfAngle;
    CGFloat _iconSize;
    CGFloat _homeGap;
    CGFloat _hapticStrength;

    UIColor *_accent;
    UIView *_view;
    UIView *_scrimView;
    UIVisualEffectView *_glassRingView;
    CAShapeLayer *_ringRimLayer;
    CAShapeLayer *_sectorHighlightLayer;
    CAShapeLayer *_homeArcLayer;
    UIView *_centerAnchorDot;

    // 悬浮名称胶囊 HUD
    UIVisualEffectView *_hudPill;
    UILabel *_hudTitleLabel;
    UILabel *_hudSubLabel;

    NSArray<NSDictionary *> *_items;
    NSMutableArray<UIView *> *_iconViews;

    UISelectionFeedbackGenerator *_selectionHaptic;
    UIImpactFeedbackGenerator *_impactHaptic;
    NSInteger _lastHapticIndex;
    CFTimeInterval _lastHapticAt;
}

+ (instancetype)sharedWheel {
    static LCOrbitWheel *instance = nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        instance = [LCOrbitWheel new];
    });
    return instance;
}

- (BOOL)isActive { return _active; }
- (LCOrbitWheelTier)tier { return _tier; }
- (NSInteger)hoverIndex { return _hoverIndex; }

- (void)beginInView:(UIView *)hostView
             center:(CGPoint)center
              items:(NSArray<NSDictionary *> *)items
            homeGap:(CGFloat)homeGap
           darkMode:(BOOL)darkMode
             accent:(UIColor *)accent
     hapticStrength:(CGFloat)hapticStrength {
    [self cancel];
    if (!hostView || items.count == 0) return;

    CGRect bounds = hostView.bounds;
    if (bounds.size.width < 120 || bounds.size.height < 120) return;

    _active = YES;
    _items = [items copy];
    _homeGap = MAX(0, homeGap);
    _darkMode = darkMode;
    _accent = accent ?: UIColor.systemBlueColor;
    _hapticStrength = WClamp(hapticStrength, 0.0, 1.0);
    _tier = LCOrbitWheelTierCancel;
    _hoverIndex = NSNotFound;
    _lastHapticIndex = NSNotFound;
    _lastHapticAt = 0;

    // 判定贴右边还是贴左边：靠近右边则向左侧展开（facingLeft = YES，中心角 = PI）
    _facingLeft = (center.x > bounds.size.width * 0.5);

    UIEdgeInsets safe = hostView.safeAreaInsets;
    BOOL landscape = (bounds.size.width > bounds.size.height + 1.0);
    CGFloat minSafeY = MAX(landscape ? 24.0 : 52.0, safe.top + (landscape ? 18.0 : 36.0));
    CGFloat maxSafeY = bounds.size.height - MAX(landscape ? 24.0 : 44.0, safe.bottom + (landscape ? 18.0 : 36.0));
    CGFloat clampedY = WClamp(center.y, minSafeY, MAX(minSafeY, maxSafeY));
    // 圆心紧贴物理触发边缘，防止全面屏横屏对称 safeAreaInsets 把转盘圆心往内推偏离微珠
    CGFloat edgeX = _facingLeft ? (bounds.size.width - 8.0) : 8.0;
    _center = CGPointMake(edgeX, clampedY);

    NSUInteger count = _items.count;
    // 根据槽位数动态调节半径与图标尺寸，兼顾单手拇指覆盖半径与清晰度
    _iconSize = (count <= 5) ? 44.0 : (count <= 6 ? 40.0 : 36.0);
    _radius = (count <= 5) ? 106.0 : (count <= 6 ? 114.0 : 122.0);
    // 防止横向空间不足（如分屏或小屏）导致越界
    CGFloat maxHorizontal = bounds.size.width - safe.left - safe.right - 34.0;
    _radius = MIN(_radius, MAX(76.0, maxHorizontal - _iconSize * 0.65));
    _innerRadius = MAX(42.0, _radius - _iconSize * 0.72);
    _outerRadius = _radius + _iconSize * 0.72;

    // 计算扇角范围，并在贴近屏幕顶部或底部时自动偏转中心角，确保 100% 不裁切
    CGFloat idealSpan = MIN((CGFloat)M_PI * 0.84, (CGFloat)M_PI * (0.44 + 0.065 * count));
    _halfAngle = idealSpan * 0.5;
    _baseAngle = _facingLeft ? (CGFloat)M_PI : 0.0;

    CGFloat topSpace = _center.y - (safe.top + 28.0);
    CGFloat botSpace = (bounds.size.height - safe.bottom - 28.0) - _center.y;
    CGFloat needVertical = _outerRadius + 10.0;
    if (topSpace < needVertical || botSpace < needVertical) {
        CGFloat maxUp = acos(WClamp(topSpace / needVertical, -1.0, 1.0));
        CGFloat maxDown = acos(WClamp(botSpace / needVertical, -1.0, 1.0));
        // 上边界允许的最大偏移角 vs 下边界允许的最大偏移角
        CGFloat upAvail = (CGFloat)M_PI_2 - maxUp;
        CGFloat downAvail = (CGFloat)M_PI_2 - maxDown;
        CGFloat totalAvail = MAX(0.7, upAvail + downAvail);
        if (totalAvail < _halfAngle * 2.0) {
            _halfAngle = totalAvail * 0.5;
        }
        // 计算垂直偏移：facingLeft=YES 时，角度 > PI 向上（sin < 0），< PI 向下（sin > 0）
        CGFloat bias = (downAvail - upAvail) * 0.45;
        if (_facingLeft) {
            _baseAngle = (CGFloat)M_PI - bias;
        } else {
            _baseAngle = bias;
        }
    }

    if (_hapticStrength > 0) {
        _selectionHaptic = [UISelectionFeedbackGenerator new];
        [_selectionHaptic prepare];
        _impactHaptic = [[UIImpactFeedbackGenerator alloc] initWithStyle:UIImpactFeedbackStyleMedium];
        [_impactHaptic prepare];
    }

    UIView *container = [[UIView alloc] initWithFrame:bounds];
    container.backgroundColor = UIColor.clearColor;
    container.userInteractionEnabled = NO;
    container.overrideUserInterfaceStyle = _darkMode ? UIUserInterfaceStyleDark : UIUserInterfaceStyleLight;
    [hostView addSubview:container];
    _view = container;

    // 1. 极淡背景压暗遮罩，提升转盘前景对比度
    UIView *scrim = [[UIView alloc] initWithFrame:bounds];
    scrim.backgroundColor = [UIColor.blackColor colorWithAlphaComponent:_darkMode ? 0.20 : 0.10];
    scrim.alpha = 0;
    [container addSubview:scrim];
    _scrimView = scrim;

    // 2. 构建毛玻璃扇环主体 + 描边 + 高亮扇叶 + 环外回桌面引导弧
    [self buildRingInView:container];

    // 3. 构建中心锚点圆与槽位图标
    [self buildCenterDotInView:container];
    [self buildIconsInView:container];

    // 4. 构建悬浮胶囊 HUD 提示
    [self buildHudPillInView:container];

    // 5. 弹性绽放入场动画
    [self animateIn];
    [self fireTierHaptic:0.35];
}

- (CGFloat)angleForIndex:(NSInteger)index {
    NSUInteger count = _items.count;
    if (count <= 1) return _baseAngle;
    CGFloat t = (CGFloat)index / (CGFloat)(count - 1); // 0 -> 1
    // 统一视觉从上到下排列：
    // facingLeft=YES 时，顶部是 _baseAngle + _halfAngle (sin < 0)，底部是 _baseAngle - _halfAngle (sin > 0)
    // facingLeft=NO  时，顶部是 _baseAngle - _halfAngle (sin < 0)，底部是 _baseAngle + _halfAngle (sin > 0)
    CGFloat start = _facingLeft ? (_baseAngle + _halfAngle) : (_baseAngle - _halfAngle);
    CGFloat end   = _facingLeft ? (_baseAngle - _halfAngle) : (_baseAngle + _halfAngle);
    return start + (end - start) * t;
}

- (CGPoint)iconCenterAtIndex:(NSInteger)index radialOffset:(CGFloat)offset {
    CGFloat angle = [self angleForIndex:index];
    CGFloat r = _radius + offset;
    return CGPointMake(_center.x + cos(angle) * r, _center.y + sin(angle) * r);
}

- (void)buildRingInView:(UIView *)container {
    CGFloat padAngle = 0.14; // 两端略微留出舒适留白弧
    CGFloat a1 = _baseAngle - _halfAngle - padAngle;
    CGFloat a2 = _baseAngle + _halfAngle + padAngle;
    UIBezierPath *ringPath = WCreateAnnularSectorPath(_center, _innerRadius, _outerRadius, a1, a2);

    // 原生毛玻璃容器
    UIBlurEffectStyle style = _darkMode ? UIBlurEffectStyleSystemChromeMaterialDark : UIBlurEffectStyleSystemChromeMaterialLight;
    UIVisualEffectView *glass = [[UIVisualEffectView alloc] initWithEffect:[UIBlurEffect effectWithStyle:style]];
    glass.frame = container.bounds;
    glass.overrideUserInterfaceStyle = _darkMode ? UIUserInterfaceStyleDark : UIUserInterfaceStyleLight;

    // 轻微主题色调着染，让毛玻璃更有层次
    UIView *tintView = [[UIView alloc] initWithFrame:glass.bounds];
    tintView.backgroundColor = [_accent colorWithAlphaComponent:_darkMode ? 0.10 : 0.06];
    [glass.contentView addSubview:tintView];

    CAShapeLayer *mask = [CAShapeLayer layer];
    mask.path = ringPath.CGPath;
    glass.layer.mask = mask;
    [container addSubview:glass];
    _glassRingView = glass;

    // 高亮扇叶层（位于毛玻璃之上、图标之下）
    CAShapeLayer *highlight = [CAShapeLayer layer];
    highlight.fillColor = [_accent colorWithAlphaComponent:_darkMode ? 0.34 : 0.22].CGColor;
    highlight.strokeColor = [_accent colorWithAlphaComponent:_darkMode ? 0.72 : 0.50].CGColor;
    highlight.lineWidth = 1.2;
    highlight.opacity = 0;
    [container.layer addSublayer:highlight];
    _sectorHighlightLayer = highlight;

    // 细腻高光外框描边 + 轻投影
    CAShapeLayer *rim = [CAShapeLayer layer];
    rim.path = ringPath.CGPath;
    rim.fillColor = UIColor.clearColor.CGColor;
    rim.strokeColor = [UIColor.whiteColor colorWithAlphaComponent:_darkMode ? 0.28 : 0.58].CGColor;
    rim.lineWidth = 0.85;
    rim.shadowColor = UIColor.blackColor.CGColor;
    rim.shadowOpacity = _darkMode ? 0.40 : 0.16;
    rim.shadowRadius = 14.0;
    rim.shadowOffset = CGSizeMake(0, 4);
    rim.shadowPath = ringPath.CGPath;
    [container.layer addSublayer:rim];
    _ringRimLayer = rim;

    // 环外「滑回桌面」指示虚线弧（仅在 homeGap > 0 时绘制）
    if (_homeGap > 4.0) {
        CGFloat homeR = _outerRadius + _homeGap;
        UIBezierPath *homeArc = [UIBezierPath bezierPathWithArcCenter:_center
                                                               radius:homeR
                                                           startAngle:a1 + 0.08
                                                             endAngle:a2 - 0.08
                                                            clockwise:YES];
        CAShapeLayer *homeLayer = [CAShapeLayer layer];
        homeLayer.path = homeArc.CGPath;
        homeLayer.fillColor = UIColor.clearColor.CGColor;
        homeLayer.strokeColor = [UIColor.whiteColor colorWithAlphaComponent:_darkMode ? 0.25 : 0.35].CGColor;
        homeLayer.lineWidth = 2.0;
        homeLayer.lineCap = kCALineCapRound;
        homeLayer.lineDashPattern = @[@5, @7];
        homeLayer.opacity = 0.0;
        [container.layer addSublayer:homeLayer];
        _homeArcLayer = homeLayer;
    }
}

- (void)buildCenterDotInView:(UIView *)container {
    UIView *dot = [[UIView alloc] initWithFrame:CGRectMake(0, 0, 14, 14)];
    dot.center = _center;
    dot.layer.cornerRadius = 7;
    dot.backgroundColor = [_accent colorWithAlphaComponent:0.85];
    dot.layer.borderWidth = 2.0;
    dot.layer.borderColor = [UIColor.whiteColor colorWithAlphaComponent:0.9].CGColor;
    dot.layer.shadowColor = _accent.CGColor;
    dot.layer.shadowOpacity = 0.5;
    dot.layer.shadowRadius = 6;
    dot.layer.shadowOffset = CGSizeZero;
    [container addSubview:dot];
    _centerAnchorDot = dot;
}

- (void)buildIconsInView:(UIView *)container {
    _iconViews = [NSMutableArray arrayWithCapacity:_items.count];
    for (NSUInteger i = 0; i < _items.count; i++) {
        NSDictionary *item = _items[i];
        UIView *slot = [[UIView alloc] initWithFrame:CGRectMake(0, 0, _iconSize, _iconSize)];
        slot.center = _center;
        slot.alpha = 0;
        slot.layer.cornerRadius = _iconSize * 0.26;
        slot.layer.cornerCurve = kCACornerCurveContinuous;
        slot.layer.shadowColor = UIColor.blackColor.CGColor;
        slot.layer.shadowOpacity = _darkMode ? 0.35 : 0.16;
        slot.layer.shadowRadius = 5.0;
        slot.layer.shadowOffset = CGSizeMake(0, 2);

        UIView *customIcon = item[@"iconView"];
        if ([customIcon isKindOfClass:UIView.class]) {
            customIcon.frame = slot.bounds;
            customIcon.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
            customIcon.userInteractionEnabled = NO;
            [slot addSubview:customIcon];
        } else {
            // 特殊动作槽位（回主页 / 切回上个 App / 常亮开关等）
            NSString *symbol = item[@"symbol"] ?: @"app.fill";
            UIColor *tint = item[@"badgeColor"] ?: _accent;
            UIView *bg = [[UIView alloc] initWithFrame:slot.bounds];
            bg.backgroundColor = [tint colorWithAlphaComponent:_darkMode ? 0.88 : 0.92];
            bg.layer.cornerRadius = slot.layer.cornerRadius;
            bg.layer.cornerCurve = kCACornerCurveContinuous;
            bg.layer.borderWidth = 0.8;
            bg.layer.borderColor = [UIColor.whiteColor colorWithAlphaComponent:0.45].CGColor;
            [slot addSubview:bg];

            UIImageSymbolConfiguration *cfg = [UIImageSymbolConfiguration configurationWithPointSize:_iconSize * 0.44
                                                                                              weight:UIImageSymbolWeightSemibold];
            UIImageView *iv = [[UIImageView alloc] initWithImage:[UIImage systemImageNamed:symbol withConfiguration:cfg]];
            iv.frame = CGRectInset(bg.bounds, _iconSize * 0.20, _iconSize * 0.20);
            iv.contentMode = UIViewContentModeScaleAspectFit;
            iv.tintColor = UIColor.whiteColor;
            [bg addSubview:iv];
        }

        // 若该槽位携带小角标（例如“切回上个 App”显示上个 App 的小标识或“运行中”绿点）
        if ([item[@"running"] boolValue]) {
            UIView *dot = [[UIView alloc] initWithFrame:CGRectMake(_iconSize - 9, 2, 7, 7)];
            dot.backgroundColor = [UIColor colorWithRed:0.20 green:0.84 blue:0.42 alpha:1.0];
            dot.layer.cornerRadius = 3.5;
            dot.layer.borderWidth = 1.2;
            dot.layer.borderColor = UIColor.whiteColor.CGColor;
            [slot addSubview:dot];
        }

        [container addSubview:slot];
        [_iconViews addObject:slot];
    }
}

- (void)buildHudPillInView:(UIView *)container {
    UIBlurEffectStyle style = _darkMode ? UIBlurEffectStyleSystemThickMaterialDark : UIBlurEffectStyleSystemThickMaterialLight;
    UIVisualEffectView *pill = [[UIVisualEffectView alloc] initWithEffect:[UIBlurEffect effectWithStyle:style]];
    pill.frame = CGRectMake(0, 0, 152, 42);
    pill.layer.cornerRadius = 21.0;
    pill.layer.cornerCurve = kCACornerCurveContinuous;
    pill.clipsToBounds = YES;
    pill.layer.borderWidth = 0.75;
    pill.layer.borderColor = [UIColor.whiteColor colorWithAlphaComponent:_darkMode ? 0.24 : 0.55].CGColor;
    pill.alpha = 0;

    UILabel *title = [[UILabel alloc] initWithFrame:CGRectMake(12, 5, 128, 18)];
    title.font = [UIFont systemFontOfSize:13 weight:UIFontWeightSemibold];
    title.textColor = _darkMode ? UIColor.whiteColor : UIColor.labelColor;
    title.textAlignment = NSTextAlignmentCenter;
    title.lineBreakMode = NSLineBreakByTruncatingTail;
    title.text = @"拖动选择";
    [pill.contentView addSubview:title];
    _hudTitleLabel = title;

    UILabel *sub = [[UILabel alloc] initWithFrame:CGRectMake(12, 23, 128, 14)];
    sub.font = [UIFont systemFontOfSize:10.5 weight:UIFontWeightMedium];
    sub.textColor = _darkMode ? [UIColor.whiteColor colorWithAlphaComponent:0.65]
                              : [UIColor.blackColor colorWithAlphaComponent:0.55];
    sub.textAlignment = NSTextAlignmentCenter;
    sub.text = @"松手取消";
    [pill.contentView addSubview:sub];
    _hudSubLabel = sub;

    // 放在转盘上方或下方安全位置，避免被手指遮挡
    CGRect bounds = container.bounds;
    UIEdgeInsets safe = container.safeAreaInsets;
    CGFloat hudX = _facingLeft ? MAX(safe.left + 86.0, _center.x - _radius * 0.88)
                               : MIN(bounds.size.width - safe.right - 86.0, _center.x + _radius * 0.88);
    CGFloat preferTopY = _center.y - _outerRadius - 34.0;
    CGFloat hudY = (preferTopY > safe.top + 32.0) ? preferTopY : MIN(bounds.size.height - safe.bottom - 34.0, _center.y + _outerRadius + 34.0);
    pill.center = CGPointMake(WClamp(hudX, safe.left + 82.0, bounds.size.width - safe.right - 82.0), hudY);
    [container addSubview:pill];
    _hudPill = pill;
}

- (void)animateIn {
    BOOL reduceMotion = UIAccessibilityIsReduceMotionEnabled();
    _glassRingView.alpha = 0;
    _ringRimLayer.opacity = 0;
    _hudPill.transform = CGAffineTransformMakeScale(0.88, 0.88);

    if (reduceMotion) {
        _scrimView.alpha = 1;
        _glassRingView.alpha = 1;
        _ringRimLayer.opacity = 1;
        _homeArcLayer.opacity = 0.55;
        _hudPill.alpha = 1;
        _hudPill.transform = CGAffineTransformIdentity;
        for (NSUInteger i = 0; i < _iconViews.count; i++) {
            _iconViews[i].center = [self iconCenterAtIndex:(NSInteger)i radialOffset:0];
            _iconViews[i].alpha = 1;
        }
        return;
    }

    [UIView animateWithDuration:0.20 delay:0 options:UIViewAnimationOptionCurveEaseOut animations:^{
        self->_scrimView.alpha = 1.0;
        self->_glassRingView.alpha = 1.0;
        self->_ringRimLayer.opacity = 1.0;
        self->_homeArcLayer.opacity = 0.45;
        self->_hudPill.alpha = 1.0;
        self->_hudPill.transform = CGAffineTransformIdentity;
    } completion:nil];

    for (NSUInteger i = 0; i < _iconViews.count; i++) {
        UIView *slot = _iconViews[i];
        CGPoint dest = [self iconCenterAtIndex:(NSInteger)i radialOffset:0];
        slot.transform = CGAffineTransformMakeScale(0.45, 0.45);
        [UIView animateWithDuration:0.32
                              delay:0.016 * i
             usingSpringWithDamping:0.72
              initialSpringVelocity:0.65
                            options:UIViewAnimationOptionAllowUserInteraction
                         animations:^{
            slot.center = dest;
            slot.alpha = 1.0;
            slot.transform = CGAffineTransformIdentity;
        } completion:nil];
    }
}

- (void)updatePoint:(CGPoint)point {
    if (!_active || !_view) return;

    CGFloat dx = point.x - _center.x;
    CGFloat dy = point.y - _center.y;
    CGFloat dist = hypot(dx, dy);

    LCOrbitWheelTier nextTier = LCOrbitWheelTierCancel;
    NSInteger nextIndex = NSNotFound;

    if (dist < kWheelDeadZoneRadius) {
        nextTier = LCOrbitWheelTierCancel;
        nextIndex = NSNotFound;
    } else if (_homeGap > 4.0 && dist >= (_outerRadius + _homeGap)) {
        nextTier = LCOrbitWheelTierHome;
        nextIndex = NSNotFound;
    } else {
        nextTier = LCOrbitWheelTierItem;
        // 计算当前角度并找出最接近的槽位（带滞后角防抖）
        CGFloat rawAngle = atan2(dy, dx);
        if (_facingLeft && rawAngle < 0) {
            rawAngle += (CGFloat)(2.0 * M_PI);
        }
        NSInteger best = 0;
        CGFloat bestDiff = CGFLOAT_MAX;
        for (NSUInteger i = 0; i < _items.count; i++) {
            CGFloat a = [self angleForIndex:(NSInteger)i];
            CGFloat d = fabs(atan2(sin(rawAngle - a), cos(rawAngle - a)));
            if (d < bestDiff) {
                bestDiff = d;
                best = (NSInteger)i;
            }
        }
        // 滞后防抖：若之前已选中相邻项，需要越过边界至少 kWheelHysteresisRad 才切换
        if (_tier == LCOrbitWheelTierItem && _hoverIndex != NSNotFound &&
            _hoverIndex < (NSInteger)_items.count && best != _hoverIndex) {
            CGFloat oldA = [self angleForIndex:_hoverIndex];
            CGFloat oldDiff = fabs(atan2(sin(rawAngle - oldA), cos(rawAngle - oldA)));
            if (oldDiff - bestDiff < kWheelHysteresisRad) {
                best = _hoverIndex;
            }
        }
        nextIndex = best;
    }

    BOOL changed = (nextTier != _tier) || (nextIndex != _hoverIndex);
    _tier = nextTier;
    _hoverIndex = nextIndex;
    if (changed) {
        [self reflectSelectionState];
    }
}

- (void)reflectSelectionState {
    // 1. 更新高亮扇叶
    if (_tier == LCOrbitWheelTierItem && _hoverIndex != NSNotFound && _hoverIndex < (NSInteger)_items.count) {
        CGFloat step = (_items.count > 1) ? ((_halfAngle * 2.0) / (CGFloat)(_items.count - 1)) : 0.42;
        CGFloat halfSlice = MIN(0.32, step * 0.48);
        CGFloat a = [self angleForIndex:_hoverIndex];
        UIBezierPath *slice = WCreateAnnularSectorPath(_center, _innerRadius + 2.0, _outerRadius - 2.0, a - halfSlice, a + halfSlice);
        [CATransaction begin];
        [CATransaction setDisableActions:YES];
        _sectorHighlightLayer.path = slice.CGPath;
        _sectorHighlightLayer.opacity = 1.0;
        [CATransaction commit];
    } else {
        _sectorHighlightLayer.opacity = 0.0;
    }

    // 2. 更新环外回桌面虚线弧状态
    if (_homeArcLayer) {
        BOOL homeActive = (_tier == LCOrbitWheelTierHome);
        _homeArcLayer.strokeColor = homeActive
            ? _accent.CGColor
            : [UIColor.whiteColor colorWithAlphaComponent:_darkMode ? 0.25 : 0.35].CGColor;
        _homeArcLayer.lineWidth = homeActive ? 3.5 : 2.0;
        _homeArcLayer.opacity = homeActive ? 0.95 : 0.45;
    }

    // 3. 更新图标磁吸放大 / 退让动效
    BOOL reduceMotion = UIAccessibilityIsReduceMotionEnabled();
    void (^applyIcons)(void) = ^{
        for (NSUInteger i = 0; i < self->_iconViews.count; i++) {
            UIView *slot = self->_iconViews[i];
            BOOL selected = (self->_tier == LCOrbitWheelTierItem && (NSInteger)i == self->_hoverIndex);
            CGFloat offset = selected ? 6.0 : 0.0;
            slot.center = [self iconCenterAtIndex:(NSInteger)i radialOffset:offset];
            if (selected) {
                slot.transform = CGAffineTransformMakeScale(1.22, 1.22);
                slot.alpha = 1.0;
                slot.layer.shadowOpacity = self->_darkMode ? 0.55 : 0.28;
                slot.layer.shadowRadius = 9.0;
            } else {
                CGFloat dimScale = (self->_tier == LCOrbitWheelTierItem) ? 0.93 : 1.0;
                slot.transform = CGAffineTransformMakeScale(dimScale, dimScale);
                slot.alpha = (self->_tier == LCOrbitWheelTierHome) ? 0.55 : ((self->_tier == LCOrbitWheelTierItem) ? 0.78 : 0.95);
                slot.layer.shadowOpacity = self->_darkMode ? 0.32 : 0.14;
                slot.layer.shadowRadius = 5.0;
            }
        }
    };
    if (reduceMotion) {
        applyIcons();
    } else {
        [UIView animateWithDuration:0.20
                              delay:0
             usingSpringWithDamping:0.74
              initialSpringVelocity:0.6
                            options:UIViewAnimationOptionBeginFromCurrentState | UIViewAnimationOptionAllowUserInteraction
                         animations:applyIcons
                         completion:nil];
    }

    // 4. 更新悬浮胶囊 HUD 文案与强调边框
    if (_tier == LCOrbitWheelTierHome) {
        _hudTitleLabel.text = @"返回主页";
        _hudSubLabel.text = @"松手立即返回 LiveContainer";
        _hudPill.layer.borderColor = [_accent colorWithAlphaComponent:0.85].CGColor;
        [self fireTierHaptic:0.65];
    } else if (_tier == LCOrbitWheelTierItem && _hoverIndex != NSNotFound && _hoverIndex < (NSInteger)_items.count) {
        NSDictionary *item = _items[_hoverIndex];
        _hudTitleLabel.text = item[@"title"] ?: @"应用";
        _hudSubLabel.text = item[@"subtitle"] ?: @"松手打开";
        _hudPill.layer.borderColor = [_accent colorWithAlphaComponent:0.65].CGColor;
        [self fireHoverHapticForIndex:_hoverIndex];
    } else {
        _hudTitleLabel.text = @"拖动选择";
        _hudSubLabel.text = _homeGap > 4.0 ? @"松手取消 · 拖出外环回主页" : @"松手取消";
        _hudPill.layer.borderColor = [UIColor.whiteColor colorWithAlphaComponent:_darkMode ? 0.24 : 0.55].CGColor;
    }
}

- (void)fireHoverHapticForIndex:(NSInteger)index {
    if (_hapticStrength <= 0) return;
    CFTimeInterval now = CACurrentMediaTime();
    if (index == _lastHapticIndex && (now - _lastHapticAt) < 0.15) return;
    if ((now - _lastHapticAt) < kWheelHapticMinInterval) return;
    _lastHapticIndex = index;
    _lastHapticAt = now;
    [_selectionHaptic selectionChanged];
    [_selectionHaptic prepare];
}

- (void)fireTierHaptic:(CGFloat)intensity {
    if (_hapticStrength <= 0) return;
    CFTimeInterval now = CACurrentMediaTime();
    if ((now - _lastHapticAt) < kWheelHapticMinInterval) return;
    _lastHapticAt = now;
    CGFloat scaled = WClamp(intensity * _hapticStrength / 0.5, 0.0, 1.0);
    if (@available(iOS 13.0, *)) {
        [_impactHaptic impactOccurredWithIntensity:scaled];
    } else {
        [_impactHaptic impactOccurred];
    }
    [_impactHaptic prepare];
}

- (LCOrbitWheelSelection)finishAndTeardown {
    LCOrbitWheelSelection result = { _tier, _hoverIndex };
    if (!_active) return result;
    _active = NO;

    UIView *closingView = _view;
    UIView *selectedSlot = (result.tier == LCOrbitWheelTierItem && result.index != NSNotFound && result.index < (NSInteger)_iconViews.count)
        ? _iconViews[result.index] : nil;

    if (result.tier != LCOrbitWheelTierCancel) {
        [self fireTierHaptic:0.55];
    }

    [self clearReferencesKeepingView:YES];

    if (!closingView) return result;
    if (UIAccessibilityIsReduceMotionEnabled()) {
        [closingView removeFromSuperview];
        return result;
    }

    [UIView animateWithDuration:0.18 delay:0 options:UIViewAnimationOptionCurveEaseIn animations:^{
        closingView.alpha = 0.0;
        if (selectedSlot) {
            selectedSlot.transform = CGAffineTransformMakeScale(1.36, 1.36);
        }
    } completion:^(BOOL finished) {
        (void)finished;
        [closingView removeFromSuperview];
    }];
    return result;
}

- (void)cancel {
    _active = NO;
    _tier = LCOrbitWheelTierCancel;
    _hoverIndex = NSNotFound;
    [self clearReferencesKeepingView:NO];
}

- (void)clearReferencesKeepingView:(BOOL)keepView {
    if (!keepView) {
        [_view removeFromSuperview];
    }
    _view = nil;
    _scrimView = nil;
    _glassRingView = nil;
    _ringRimLayer = nil;
    _sectorHighlightLayer = nil;
    _homeArcLayer = nil;
    _centerAnchorDot = nil;
    _hudPill = nil;
    _hudTitleLabel = nil;
    _hudSubLabel = nil;
    _items = nil;
    _iconViews = nil;
    _selectionHaptic = nil;
    _impactHaptic = nil;
}

@end
