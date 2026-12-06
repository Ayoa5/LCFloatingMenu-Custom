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

/// 构造两端带完美相切半圆端帽的圆润弧形胶囊路径（彻底告别尖锐平切角）
/// startAngle < endAngle，沿顺时针方向从 startAngle 扫到 endAngle
static UIBezierPath *WCreateRoundedArcPillPath(CGPoint center,
                                               CGFloat radius,
                                               CGFloat halfThickness,
                                               CGFloat startAngle,
                                               CGFloat endAngle) {
    CGFloat innerR = MAX(4.0, radius - halfThickness);
    CGFloat outerR = radius + halfThickness;

    CGPoint endCapCenter = CGPointMake(center.x + cos(endAngle) * radius,
                                       center.y + sin(endAngle) * radius);
    CGPoint startCapCenter = CGPointMake(center.x + cos(startAngle) * radius,
                                         center.y + sin(startAngle) * radius);

    UIBezierPath *path = [UIBezierPath bezierPath];
    // 外弧：startAngle -> endAngle（顺时针）
    [path addArcWithCenter:center radius:outerR startAngle:startAngle endAngle:endAngle clockwise:YES];
    // 末端半圆端帽：外点(endAngle) -> 内点(endAngle + PI)（顺时针）
    [path addArcWithCenter:endCapCenter radius:halfThickness startAngle:endAngle endAngle:endAngle + (CGFloat)M_PI clockwise:YES];
    // 内弧：endAngle -> startAngle（逆时针）
    [path addArcWithCenter:center radius:innerR startAngle:endAngle endAngle:startAngle clockwise:NO];
    // 始端半圆端帽：内点(startAngle + PI) -> 外点(startAngle)（顺时针）
    [path addArcWithCenter:startCapCenter radius:halfThickness startAngle:startAngle + (CGFloat)M_PI endAngle:startAngle clockwise:YES];
    [path closePath];
    return path;
}

@implementation LCOrbitWheel {
    BOOL _active;
    BOOL _facingLeft;
    BOOL _darkMode;
    BOOL _landscape;
    LCOrbitWheelTier _tier;
    NSInteger _hoverIndex;
    CGPoint _center;
    CGFloat _innerRadius;
    CGFloat _radius;
    CGFloat _outerRadius;
    CGFloat _halfThickness;
    CGFloat _baseAngle;
    CGFloat _halfAngle;
    CGFloat _iconSize;
    CGFloat _homeGap;
    CGFloat _hapticStrength;

    UIColor *_accent;
    UIView *_view;
    UIView *_scrimView;
    UIView *_ringShadowHost;
    UIVisualEffectView *_glassRingView;
    CAShapeLayer *_ringRimLayer;
    UIView *_hoverHaloView;
    CAShapeLayer *_homeArcLayer;

    // 悬浮名称胶囊 HUD（外层投影 + 内层毛玻璃自适应宽度）
    UIView *_hudShadowHost;
    UIVisualEffectView *_hudPill;
    UIView *_hudAccentDot;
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

    _landscape = (bounds.size.width > bounds.size.height + 1.0);
    _facingLeft = (center.x > bounds.size.width * 0.5);

    UIEdgeInsets safe = hostView.safeAreaInsets;
    NSUInteger count = _items.count;

    // 横竖屏差异化尺寸：横屏垂向空间紧凑，适当收拢半径与图标，确保 100% 落入安全区不裁切
    CGFloat availH = MAX(180.0, bounds.size.height - safe.top - safe.bottom - (_landscape ? 24.0 : 48.0));
    if (_landscape) {
        _iconSize = (count <= 5) ? 40.0 : (count <= 6 ? 36.0 : 34.0);
        CGFloat wantR = (count <= 5) ? 98.0 : (count <= 6 ? 104.0 : 110.0);
        _radius = MIN(wantR, MAX(74.0, availH * 0.34));
    } else {
        _iconSize = (count <= 5) ? 44.0 : (count <= 6 ? 40.0 : 36.0);
        _radius = (count <= 5) ? 108.0 : (count <= 6 ? 116.0 : 124.0);
    }
    CGFloat maxHorizontal = bounds.size.width - safe.left - safe.right - 36.0;
    _radius = MIN(_radius, MAX(72.0, maxHorizontal - _iconSize * 0.70));

    _halfThickness = _iconSize * 0.68; // 图标外留出一圈舒适匀称的玻璃呼吸感边距
    _innerRadius = MAX(38.0, _radius - _halfThickness);
    _outerRadius = _radius + _halfThickness;

    // 限制最大半角，保证两端半圆端帽自然内收在屏幕内部，绝不顶到物理边缘外
    CGFloat maxHalf = _landscape ? ((CGFloat)M_PI * 0.33) : ((CGFloat)M_PI * 0.37);
    CGFloat stepAngle = (_iconSize + 10.0) / MAX(60.0, _radius);
    CGFloat idealHalf = (count > 1) ? (stepAngle * (CGFloat)(count - 1) * 0.5) : 0.22;
    _halfAngle = MIN(maxHalf, MAX(0.32, idealHalf));

    // 圆心紧贴物理触发边，垂向安全限幅确保顶部与底部半圆端帽全部在屏幕内
    CGFloat capReachY = sin(_halfAngle) * _radius + _halfThickness + 10.0;
    CGFloat minCenterY = safe.top + (_landscape ? 10.0 : 20.0) + capReachY;
    CGFloat maxCenterY = bounds.size.height - safe.bottom - (_landscape ? 10.0 : 20.0) - capReachY;
    CGFloat clampedY = (maxCenterY < minCenterY)
        ? (bounds.size.height * 0.5)
        : WClamp(center.y, minCenterY, maxCenterY);
    // 圆心落在物理边缘（不再向内缩 59pt），C 形弧形胶囊正好围绕手指从边缘展开
    CGFloat edgeX = _facingLeft ? (bounds.size.width - 2.0) : 2.0;
    _center = CGPointMake(edgeX, clampedY);
    _baseAngle = _facingLeft ? (CGFloat)M_PI : 0.0;

    // 如果极端小屏下垂直空间仍偏紧，自动微调中心偏转角防止端帽出界
    CGFloat topSpace = _center.y - (safe.top + 12.0);
    CGFloat botSpace = (bounds.size.height - safe.bottom - 12.0) - _center.y;
    if (topSpace < capReachY || botSpace < capReachY) {
        CGFloat usableHalf = MIN(topSpace, botSpace) - _halfThickness - 4.0;
        if (usableHalf > 20.0 && usableHalf < _radius) {
            CGFloat safeHalfAngle = asin(WClamp(usableHalf / _radius, 0.2, 0.96));
            _halfAngle = MIN(_halfAngle, safeHalfAngle);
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

    // 1. 柔和压暗遮罩，凸显前景液态玻璃转盘
    UIView *scrim = [[UIView alloc] initWithFrame:bounds];
    scrim.backgroundColor = [UIColor.blackColor colorWithAlphaComponent:_darkMode ? 0.22 : 0.12];
    scrim.alpha = 0;
    [container addSubview:scrim];
    _scrimView = scrim;

    // 2. 构建圆润弧形玻璃胶囊 + 高光描边 + 柔和选中光斑 + 克制的外环返回引导弧
    [self buildRingInView:container];

    // 3. 构建槽位图标（移除多余压在微珠上的中心圆点）
    [self buildIconsInView:container];

    // 4. 构建自适应悬浮胶囊 HUD
    [self buildHudPillInView:container];

    // 5. 弹性绽放入场动画
    [self animateIn];
    [self fireTierHaptic:0.35];
}

- (CGFloat)angleForIndex:(NSInteger)index {
    NSUInteger count = _items.count;
    if (count <= 1) return _baseAngle;
    CGFloat t = (CGFloat)index / (CGFloat)(count - 1);
    // 统一从上到下排列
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
    // 端帽本身已向两端延伸 _halfThickness，因此起止角直接对齐首尾槽位中心即可形成圆润饱满的胶囊！
    CGFloat a1 = _baseAngle - _halfAngle;
    CGFloat a2 = _baseAngle + _halfAngle;
    UIBezierPath *pillPath = WCreateRoundedArcPillPath(_center, _radius, _halfThickness, a1, a2);

    // 外层投影宿主（避免被 mask 裁掉投影）
    UIView *shadowHost = [[UIView alloc] initWithFrame:container.bounds];
    shadowHost.backgroundColor = UIColor.clearColor;
    shadowHost.layer.shadowColor = UIColor.blackColor.CGColor;
    shadowHost.layer.shadowOpacity = _darkMode ? 0.42 : 0.22;
    shadowHost.layer.shadowRadius = 16.0;
    shadowHost.layer.shadowOffset = CGSizeMake(0, 6);
    shadowHost.layer.shadowPath = pillPath.CGPath;
    [container addSubview:shadowHost];
    _ringShadowHost = shadowHost;

    // 原生毛玻璃弧形胶囊
    UIBlurEffectStyle style = _darkMode ? UIBlurEffectStyleSystemChromeMaterialDark : UIBlurEffectStyleSystemThinMaterialLight;
    UIVisualEffectView *glass = [[UIVisualEffectView alloc] initWithEffect:[UIBlurEffect effectWithStyle:style]];
    glass.frame = shadowHost.bounds;
    glass.overrideUserInterfaceStyle = _darkMode ? UIUserInterfaceStyleDark : UIUserInterfaceStyleLight;

    UIView *tintView = [[UIView alloc] initWithFrame:glass.bounds];
    tintView.backgroundColor = _darkMode
        ? [UIColor.blackColor colorWithAlphaComponent:0.18]
        : [UIColor.whiteColor colorWithAlphaComponent:0.18];
    [glass.contentView addSubview:tintView];

    CAShapeLayer *mask = [CAShapeLayer layer];
    mask.path = pillPath.CGPath;
    glass.layer.mask = mask;
    [shadowHost addSubview:glass];
    _glassRingView = glass;

    // 柔和圆角高亮光斑（命中槽位时平滑滑动到对应图标背后）
    CGFloat haloSize = _iconSize + 14.0;
    UIView *halo = [[UIView alloc] initWithFrame:CGRectMake(0, 0, haloSize, haloSize)];
    halo.layer.cornerRadius = haloSize * 0.30;
    halo.layer.cornerCurve = kCACornerCurveContinuous;
    halo.backgroundColor = [_accent colorWithAlphaComponent:_darkMode ? 0.34 : 0.22];
    halo.layer.borderWidth = 1.0;
    halo.layer.borderColor = [_accent colorWithAlphaComponent:_darkMode ? 0.68 : 0.45].CGColor;
    halo.alpha = 0;
    [container addSubview:halo];
    _hoverHaloView = halo;

    // 极细玻璃高光内描边
    CAShapeLayer *rim = [CAShapeLayer layer];
    rim.path = pillPath.CGPath;
    rim.fillColor = UIColor.clearColor.CGColor;
    rim.strokeColor = [UIColor.whiteColor colorWithAlphaComponent:_darkMode ? 0.26 : 0.65].CGColor;
    rim.lineWidth = 0.85;
    [container.layer addSublayer:rim];
    _ringRimLayer = rim;

    // 环外「滑回主页」克制引导弧：角度略收于胶囊之内，确保 100% 不冲出屏幕顶边/底边
    if (_homeGap > 4.0) {
        CGFloat homeR = _outerRadius + _homeGap;
        CGFloat arcHalf = _halfAngle * 0.86;
        // 进一步限制外环弧线不越过屏幕顶部/底部安全边界
        CGFloat maxArcSinTop = (_center.y - container.safeAreaInsets.top - 10.0) / homeR;
        CGFloat maxArcSinBot = (container.bounds.size.height - container.safeAreaInsets.bottom - 10.0 - _center.y) / homeR;
        CGFloat maxArcSin = WClamp(MIN(maxArcSinTop, maxArcSinBot), 0.15, 0.95);
        arcHalf = MIN(arcHalf, asin(maxArcSin));

        UIBezierPath *homeArc = [UIBezierPath bezierPathWithArcCenter:_center
                                                               radius:homeR
                                                           startAngle:_baseAngle - arcHalf
                                                             endAngle:_baseAngle + arcHalf
                                                            clockwise:YES];
        CAShapeLayer *homeLayer = [CAShapeLayer layer];
        homeLayer.path = homeArc.CGPath;
        homeLayer.fillColor = UIColor.clearColor.CGColor;
        homeLayer.strokeColor = [UIColor.whiteColor colorWithAlphaComponent:0.38].CGColor;
        homeLayer.lineWidth = 1.5;
        homeLayer.lineCap = kCALineCapRound;
        homeLayer.lineDashPattern = @[@4, @6];
        homeLayer.opacity = 0.0;
        [container.layer addSublayer:homeLayer];
        _homeArcLayer = homeLayer;
    }
}

- (void)buildIconsInView:(UIView *)container {
    _iconViews = [NSMutableArray arrayWithCapacity:_items.count];
    for (NSUInteger i = 0; i < _items.count; i++) {
        NSDictionary *item = _items[i];
        UIView *slot = [[UIView alloc] initWithFrame:CGRectMake(0, 0, _iconSize, _iconSize)];
        slot.center = _center;
        slot.alpha = 0;
        slot.layer.cornerRadius = _iconSize * 0.25;
        slot.layer.cornerCurve = kCACornerCurveContinuous;
        slot.layer.shadowColor = UIColor.blackColor.CGColor;
        slot.layer.shadowOpacity = _darkMode ? 0.34 : 0.18;
        slot.layer.shadowRadius = 5.0;
        slot.layer.shadowOffset = CGSizeMake(0, 2);

        UIView *customIcon = item[@"iconView"];
        if ([customIcon isKindOfClass:UIView.class]) {
            customIcon.frame = slot.bounds;
            customIcon.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
            customIcon.userInteractionEnabled = NO;
            customIcon.layer.cornerRadius = slot.layer.cornerRadius;
            customIcon.layer.cornerCurve = kCACornerCurveContinuous;
            customIcon.clipsToBounds = YES;
            // 极淡边界描边，让纯白或浅灰图标在毛玻璃上也清晰有轮廓
            customIcon.layer.borderWidth = 0.5;
            customIcon.layer.borderColor = (_darkMode ? [UIColor.whiteColor colorWithAlphaComponent:0.18]
                                                      : [UIColor.blackColor colorWithAlphaComponent:0.08]).CGColor;
            [slot addSubview:customIcon];
        } else {
            NSString *symbol = item[@"symbol"] ?: @"app.fill";
            UIColor *tint = item[@"badgeColor"] ?: _accent;
            UIView *bg = [[UIView alloc] initWithFrame:slot.bounds];
            bg.backgroundColor = [tint colorWithAlphaComponent:_darkMode ? 0.90 : 0.94];
            bg.layer.cornerRadius = slot.layer.cornerRadius;
            bg.layer.cornerCurve = kCACornerCurveContinuous;
            bg.layer.borderWidth = 0.75;
            bg.layer.borderColor = [UIColor.whiteColor colorWithAlphaComponent:0.42].CGColor;
            [slot addSubview:bg];

            UIImageSymbolConfiguration *cfg = [UIImageSymbolConfiguration configurationWithPointSize:_iconSize * 0.44
                                                                                              weight:UIImageSymbolWeightSemibold];
            UIImageView *iv = [[UIImageView alloc] initWithImage:[UIImage systemImageNamed:symbol withConfiguration:cfg]];
            iv.frame = CGRectInset(bg.bounds, _iconSize * 0.20, _iconSize * 0.20);
            iv.contentMode = UIViewContentModeScaleAspectFit;
            iv.tintColor = UIColor.whiteColor;
            [bg addSubview:iv];
        }

        // 「切回上个 App」专属右下角精致蓝色回返角标
        if ([item[@"isPrevApp"] boolValue]) {
            CGFloat bSide = 16.0;
            UIView *badge = [[UIView alloc] initWithFrame:CGRectMake(_iconSize - bSide + 2, _iconSize - bSide + 2, bSide, bSide)];
            badge.backgroundColor = [UIColor colorWithRed:0.14 green:0.52 blue:0.98 alpha:1.0];
            badge.layer.cornerRadius = bSide * 0.5;
            badge.layer.borderWidth = 1.4;
            badge.layer.borderColor = UIColor.whiteColor.CGColor;
            UIImageSymbolConfiguration *bCfg = [UIImageSymbolConfiguration configurationWithPointSize:8.5 weight:UIImageSymbolWeightBold];
            UIImageView *bIv = [[UIImageView alloc] initWithImage:[UIImage systemImageNamed:@"arrow.uturn.backward" withConfiguration:bCfg]];
            bIv.frame = CGRectInset(badge.bounds, 3, 3);
            bIv.contentMode = UIViewContentModeScaleAspectFit;
            bIv.tintColor = UIColor.whiteColor;
            [badge addSubview:bIv];
            [slot addSubview:badge];
        } else if ([item[@"running"] boolValue]) {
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
    UIView *shadowHost = [[UIView alloc] initWithFrame:CGRectMake(0, 0, 146, 42)];
    shadowHost.backgroundColor = UIColor.clearColor;
    shadowHost.layer.shadowColor = UIColor.blackColor.CGColor;
    shadowHost.layer.shadowOpacity = _darkMode ? 0.36 : 0.16;
    shadowHost.layer.shadowRadius = 12.0;
    shadowHost.layer.shadowOffset = CGSizeMake(0, 4);
    shadowHost.alpha = 0;

    UIBlurEffectStyle style = _darkMode ? UIBlurEffectStyleSystemChromeMaterialDark : UIBlurEffectStyleSystemThickMaterialLight;
    UIVisualEffectView *pill = [[UIVisualEffectView alloc] initWithEffect:[UIBlurEffect effectWithStyle:style]];
    pill.frame = shadowHost.bounds;
    pill.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    pill.layer.cornerRadius = 21.0;
    pill.layer.cornerCurve = kCACornerCurveContinuous;
    pill.clipsToBounds = YES;
    pill.layer.borderWidth = 0.65;
    pill.layer.borderColor = [UIColor.whiteColor colorWithAlphaComponent:_darkMode ? 0.22 : 0.65].CGColor;
    [shadowHost addSubview:pill];

    UIView *dot = [[UIView alloc] initWithFrame:CGRectMake(14, 17, 7, 7)];
    dot.layer.cornerRadius = 3.5;
    dot.backgroundColor = _accent;
    [pill.contentView addSubview:dot];
    _hudAccentDot = dot;

    UILabel *title = [[UILabel alloc] initWithFrame:CGRectMake(26, 5, 108, 18)];
    title.font = [UIFont systemFontOfSize:13 weight:UIFontWeightSemibold];
    title.textColor = _darkMode ? UIColor.whiteColor : UIColor.labelColor;
    title.textAlignment = NSTextAlignmentLeft;
    title.lineBreakMode = NSLineBreakByTruncatingTail;
    title.text = @"滑动选择";
    [pill.contentView addSubview:title];
    _hudTitleLabel = title;

    UILabel *sub = [[UILabel alloc] initWithFrame:CGRectMake(26, 23, 108, 14)];
    sub.font = [UIFont systemFontOfSize:10.5 weight:UIFontWeightMedium];
    sub.textColor = _darkMode ? [UIColor.whiteColor colorWithAlphaComponent:0.65]
                              : [UIColor.blackColor colorWithAlphaComponent:0.55];
    sub.textAlignment = NSTextAlignmentLeft;
    sub.text = @"松手取消";
    [pill.contentView addSubview:sub];
    _hudSubLabel = sub;

    [container addSubview:shadowHost];
    _hudShadowHost = shadowHost;
    _hudPill = pill;
    [self layoutHudPillWithTitle:@"滑动选择" subtitle:@"松手取消" accentColor:[_accent colorWithAlphaComponent:0.7]];
}

- (void)layoutHudPillWithTitle:(NSString *)title subtitle:(NSString *)subtitle accentColor:(UIColor *)dotColor {
    if (!_hudShadowHost || !_view) return;
    _hudTitleLabel.text = title;
    _hudSubLabel.text = subtitle;
    _hudAccentDot.backgroundColor = dotColor ?: _accent;

    CGFloat w1 = [title sizeWithAttributes:@{NSFontAttributeName: _hudTitleLabel.font}].width;
    CGFloat w2 = [subtitle sizeWithAttributes:@{NSFontAttributeName: _hudSubLabel.font}].width;
    CGFloat pillW = WClamp(ceil(MAX(w1, w2)) + 42.0, 118.0, 188.0);
    CGFloat pillH = 42.0;

    CGRect bounds = _view.bounds;
    UIEdgeInsets safe = _view.safeAreaInsets;

    // 横屏放到转盘正内侧，彻底避开视频底部字幕/进度条和顶部时间栏；竖屏优先放转盘上方或下方
    CGFloat hudX, hudY;
    if (_landscape) {
        CGFloat inward = _outerRadius + (_homeGap > 4.0 ? MIN(_homeGap, 32.0) : 12.0) + pillW * 0.5 + 14.0;
        hudX = _facingLeft ? (_center.x - inward) : (_center.x + inward);
        hudX = WClamp(hudX, safe.left + pillW * 0.5 + 12.0, bounds.size.width - safe.right - pillW * 0.5 - 12.0);
        hudY = WClamp(_center.y, safe.top + 36.0, bounds.size.height - safe.bottom - 36.0);
    } else {
        hudX = _facingLeft ? MAX(safe.left + pillW * 0.5 + 12.0, _center.x - _radius * 0.85)
                           : MIN(bounds.size.width - safe.right - pillW * 0.5 - 12.0, _center.x + _radius * 0.85);
        hudX = WClamp(hudX, safe.left + pillW * 0.5 + 12.0, bounds.size.width - safe.right - pillW * 0.5 - 12.0);
        CGFloat topCandidate = _center.y - sin(_halfAngle) * _radius - _halfThickness - 34.0;
        hudY = (topCandidate > safe.top + 28.0)
            ? topCandidate
            : MIN(bounds.size.height - safe.bottom - 30.0, _center.y + sin(_halfAngle) * _radius + _halfThickness + 34.0);
    }

    _hudShadowHost.bounds = CGRectMake(0, 0, pillW, pillH);
    _hudShadowHost.center = CGPointMake(hudX, hudY);
    _hudTitleLabel.frame = CGRectMake(26, 5, pillW - 38, 18);
    _hudSubLabel.frame = CGRectMake(26, 23, pillW - 38, 14);
}

- (void)animateIn {
    BOOL reduceMotion = UIAccessibilityIsReduceMotionEnabled();
    _ringShadowHost.alpha = 0;
    _ringRimLayer.opacity = 0;
    _hudShadowHost.transform = CGAffineTransformMakeScale(0.90, 0.90);

    if (reduceMotion) {
        _scrimView.alpha = 1;
        _ringShadowHost.alpha = 1;
        _ringRimLayer.opacity = 1;
        _homeArcLayer.opacity = 0.16;
        _hudShadowHost.alpha = 1;
        _hudShadowHost.transform = CGAffineTransformIdentity;
        for (NSUInteger i = 0; i < _iconViews.count; i++) {
            _iconViews[i].center = [self iconCenterAtIndex:(NSInteger)i radialOffset:0];
            _iconViews[i].alpha = 1;
        }
        return;
    }

    [UIView animateWithDuration:0.20 delay:0 options:UIViewAnimationOptionCurveEaseOut animations:^{
        self->_scrimView.alpha = 1.0;
        self->_ringShadowHost.alpha = 1.0;
        self->_ringRimLayer.opacity = 1.0;
        self->_homeArcLayer.opacity = 0.16;
        self->_hudShadowHost.alpha = 1.0;
        self->_hudShadowHost.transform = CGAffineTransformIdentity;
    } completion:nil];

    for (NSUInteger i = 0; i < _iconViews.count; i++) {
        UIView *slot = _iconViews[i];
        CGPoint dest = [self iconCenterAtIndex:(NSInteger)i radialOffset:0];
        slot.transform = CGAffineTransformMakeScale(0.45, 0.45);
        [UIView animateWithDuration:0.32
                              delay:0.014 * i
             usingSpringWithDamping:0.74
              initialSpringVelocity:0.60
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

    // 外环引导弧按接近程度渐显：未接近外环时几乎隐形，向外拉近时平滑浮现
    if (_homeArcLayer) {
        if (nextTier == LCOrbitWheelTierHome) {
            _homeArcLayer.strokeColor = _accent.CGColor;
            _homeArcLayer.lineWidth = 2.6;
            _homeArcLayer.lineDashPattern = nil; // 触发后变为优雅实光弧
            _homeArcLayer.opacity = 0.88;
        } else {
            CGFloat approach = WClamp((dist - _outerRadius) / MAX(12.0, _homeGap), 0.0, 1.0);
            _homeArcLayer.strokeColor = [UIColor.whiteColor colorWithAlphaComponent:0.45].CGColor;
            _homeArcLayer.lineWidth = 1.5;
            _homeArcLayer.lineDashPattern = @[@4, @6];
            _homeArcLayer.opacity = 0.14 + approach * 0.45;
        }
    }

    BOOL changed = (nextTier != _tier) || (nextIndex != _hoverIndex);
    _tier = nextTier;
    _hoverIndex = nextIndex;
    if (changed) {
        [self reflectSelectionState];
    }
}

- (void)reflectSelectionState {
    BOOL reduceMotion = UIAccessibilityIsReduceMotionEnabled();
    BOOL hasItem = (_tier == LCOrbitWheelTierItem && _hoverIndex != NSNotFound && _hoverIndex < (NSInteger)_items.count);
    CGPoint targetHaloCenter = hasItem ? [self iconCenterAtIndex:_hoverIndex radialOffset:5.0] : _center;

    void (^applyVisuals)(void) = ^{
        self->_hoverHaloView.alpha = hasItem ? 1.0 : 0.0;
        if (hasItem) {
            self->_hoverHaloView.center = targetHaloCenter;
            self->_hoverHaloView.transform = CGAffineTransformMakeScale(1.12, 1.12);
        } else {
            self->_hoverHaloView.transform = CGAffineTransformMakeScale(0.85, 0.85);
        }

        for (NSUInteger i = 0; i < self->_iconViews.count; i++) {
            UIView *slot = self->_iconViews[i];
            BOOL selected = (hasItem && (NSInteger)i == self->_hoverIndex);
            CGFloat offset = selected ? 5.0 : 0.0;
            slot.center = [self iconCenterAtIndex:(NSInteger)i radialOffset:offset];
            if (selected) {
                slot.transform = CGAffineTransformMakeScale(1.20, 1.20);
                slot.alpha = 1.0;
                slot.layer.shadowOpacity = self->_darkMode ? 0.50 : 0.26;
                slot.layer.shadowRadius = 9.0;
            } else {
                CGFloat dimScale = hasItem ? 0.94 : 1.0;
                slot.transform = CGAffineTransformMakeScale(dimScale, dimScale);
                slot.alpha = (self->_tier == LCOrbitWheelTierHome) ? 0.68 : (hasItem ? 0.82 : 0.98);
                slot.layer.shadowOpacity = self->_darkMode ? 0.30 : 0.16;
                slot.layer.shadowRadius = 5.0;
            }
        }
    };

    if (reduceMotion) {
        applyVisuals();
    } else {
        [UIView animateWithDuration:0.20
                              delay:0
             usingSpringWithDamping:0.74
              initialSpringVelocity:0.60
                            options:UIViewAnimationOptionBeginFromCurrentState | UIViewAnimationOptionAllowUserInteraction
                         animations:applyVisuals
                         completion:nil];
    }

    if (_tier == LCOrbitWheelTierHome) {
        [self layoutHudPillWithTitle:@"返回主页" subtitle:@"松手返回 LC" accentColor:_accent];
        [self fireTierHaptic:0.62];
    } else if (hasItem) {
        NSDictionary *item = _items[_hoverIndex];
        NSString *t = item[@"title"] ?: @"应用";
        NSString *sub = item[@"subtitle"] ?: @"松手打开";
        UIColor *dotColor = [item[@"running"] boolValue]
            ? [UIColor colorWithRed:0.20 green:0.84 blue:0.42 alpha:1.0]
            : (item[@"badgeColor"] ?: _accent);
        [self layoutHudPillWithTitle:t subtitle:sub accentColor:dotColor];
        [self fireHoverHapticForIndex:_hoverIndex];
    } else {
        NSString *hint = _homeGap > 4.0 ? @"松手取消 · 外拉回主页" : @"松手取消";
        [self layoutHudPillWithTitle:@"滑动选择" subtitle:hint accentColor:[_accent colorWithAlphaComponent:0.65]];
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
            selectedSlot.transform = CGAffineTransformMakeScale(1.32, 1.32);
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
    _ringShadowHost = nil;
    _glassRingView = nil;
    _ringRimLayer = nil;
    _hoverHaloView = nil;
    _homeArcLayer = nil;
    _hudShadowHost = nil;
    _hudPill = nil;
    _hudAccentDot = nil;
    _hudTitleLabel = nil;
    _hudSubLabel = nil;
    _items = nil;
    _iconViews = nil;
    _selectionHaptic = nil;
    _impactHaptic = nil;
}

@end
