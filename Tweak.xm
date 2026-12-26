#import <UIKit/UIKit.h>
#import <Foundation/Foundation.h>
#import <IOKit/hid/IOHIDEvent.h>
#import <IOKit/hid/IOHIDEventSystemClient.h>
#import <mach/mach_time.h>

#pragma mark - ===== 触摸注入（非越狱主路径） =====

static IOHIDEventRef createTouchEvent(CGPoint pt, BOOL down) {
    uint64_t time = mach_absolute_time();

    IOHIDEventRef hand = IOHIDEventCreateDigitizerEvent(
        kCFAllocatorDefault, time,
        kIOHIDDigitizerTransducerTypeHand,
        0, 1, 0, 0,
        (IOFixed)pt.x, (IOFixed)pt.y, 0, 0, 0,
        1, 1, 0);
    IOHIDEventSetIntegerValue(hand, kIOHIDEventFieldDigitizerIsDisplayIntegrated, 1);

    IOHIDEventRef finger = IOHIDEventCreateDigitizerFingerEvent(
        kCFAllocatorDefault, time,
        0, 2, 1,
        (IOFixed)pt.x, (IOFixed)pt.y, 0,
        0,
        1,
        down ? true : false,
        false);
    IOHIDEventSetIntegerValue(finger, kIOHIDEventFieldDigitizerIsDisplayIntegrated, 1);

    IOHIDEventAppendEvent(hand, finger, 0);
    CFRelease(finger);
    return hand;
}

static BOOL injectTouch_enqueue(CGPoint pt, BOOL down) {
    UIApplication *app = [UIApplication sharedApplication];
    if (!app) return NO;

    SEL sel = NSSelectorFromString(@"_enqueueHIDEvent:");
    if (![app respondsToSelector:sel]) return NO;

    IOHIDEventRef ev = createTouchEvent(pt, down);
    if (!ev) return NO;

    #pragma clang diagnostic push
    #pragma clang diagnostic ignored "-Warc-performSelector-leaks"
    [app performSelector:sel withObject:(__bridge id)ev];
    #pragma clang diagnostic pop

    CFRelease(ev);
    return YES;
}

static BOOL injectTouch_dispatch(CGPoint pt, BOOL down) {
    static IOHIDEventSystemClientRef client = NULL;
    if (!client) client = IOHIDEventSystemClientCreate(kCFAllocatorDefault);
    if (!client) return NO;

    IOHIDEventRef ev = createTouchEvent(pt, down);
    if (!ev) return NO;

    IOHIDEventSystemClientDispatchEvent(client, ev);
    CFRelease(ev);
    return YES;
}

static void injectTouch(CGPoint pt, BOOL down) {
    static int mode = 0;
    if (mode == 0) {
        if (injectTouch_enqueue(pt, down)) mode = 1;
        else if (injectTouch_dispatch(pt, down)) mode = 2;
    } else if (mode == 1) {
        if (!injectTouch_enqueue(pt, down)) injectTouch_dispatch(pt, down);
    } else {
        injectTouch_dispatch(pt, down);
    }
}

#pragma mark - ===== 配置 =====

static NSString *const kKeyMaster = @"joystick_master";
static NSString *const kKeyTPS    = @"joystick_tps";
static NSString *const kKeyX      = @"joystick_x";
static NSString *const kKeyY      = @"joystick_y";
static NSString *const kKeyDist   = @"joystick_dist";
static NSString *const kKeyBtnX   = @"joystick_btnx";
static NSString *const kKeyBtnY   = @"joystick_btny";
static NSString *const kKeyVis    = @"joystick_visible";

@interface JoystickConfig : NSObject
@property (nonatomic, assign) BOOL   masterEnabled;
@property (nonatomic, assign) float  tapsPerSecond;
@property (nonatomic, assign) float  joystickX;
@property (nonatomic, assign) float  joystickY;
@property (nonatomic, assign) float  pullDistance;
@property (nonatomic, assign) float  buttonX;
@property (nonatomic, assign) float  buttonY;
@property (nonatomic, assign) BOOL   panelVisible;
+ (instancetype)shared;
- (void)save;
- (void)resetDefaults;
@end

@implementation JoystickConfig
+ (instancetype)shared {
    static JoystickConfig *ins; static dispatch_once_t t;
    dispatch_once(&t, ^{ ins = [self new]; });
    return ins;
}
- (instancetype)init {
    if (self = [super init]) {
        [self resetDefaults];
        NSUserDefaults *d = [NSUserDefaults standardUserDefaults];
        if ([d objectForKey:kKeyTPS]) {
            self.masterEnabled = [d boolForKey:kKeyMaster];
            self.tapsPerSecond = [d floatForKey:kKeyTPS];
            self.joystickX     = [d floatForKey:kKeyX];
            self.joystickY     = [d floatForKey:kKeyY];
            self.pullDistance  = [d floatForKey:kKeyDist];
            self.buttonX       = [d floatForKey:kKeyBtnX];
            self.buttonY       = [d floatForKey:kKeyBtnY];
            self.panelVisible  = [d boolForKey:kKeyVis];
        }
    }
    return self;
}
- (void)resetDefaults {
    self.masterEnabled = NO;
    self.tapsPerSecond = 4.0f;
    self.joystickX     = 150;
    self.joystickY     = 400;
    self.pullDistance  = 100;
    self.buttonX       = 80;
    self.buttonY       = 200;
    self.panelVisible  = YES;
}
- (void)save {
    NSUserDefaults *d = [NSUserDefaults standardUserDefaults];
    [d setBool:self.masterEnabled forKey:kKeyMaster];
    [d setFloat:self.tapsPerSecond forKey:kKeyTPS];
    [d setFloat:self.joystickX     forKey:kKeyX];
    [d setFloat:self.joystickY     forKey:kKeyY];
    [d setFloat:self.pullDistance  forKey:kKeyDist];
    [d setFloat:self.buttonX       forKey:kKeyBtnX];
    [d setFloat:self.buttonY       forKey:kKeyBtnY];
    [d setBool:self.panelVisible   forKey:kKeyVis];
    [d synchronize];
}
@end

#pragma mark - ===== 主控 =====

@interface JoystickManager : NSObject
@property (nonatomic, strong) UIWindow *panelWindow;
@property (nonatomic, strong) UIWindow *buttonWindow;
@property (nonatomic, strong) UIButton *startStopButton;
@property (nonatomic, assign) BOOL running;
@property (nonatomic, assign) NSInteger stepIndex;
- (void)setup;
@end

@implementation JoystickManager
+ (instancetype)shared {
    static JoystickManager *ins; static dispatch_once_t t;
    dispatch_once(&t, ^{ ins = [self new]; });
    return ins;
}

- (void)setup {
    [self buildWindows];
    [self buildPanel];
    [self buildStartStopButton];
    [self setupVolumeListener];
    [self refreshPanelVisibility];
}

- (void)buildWindows {
    CGRect scr = [UIScreen mainScreen].bounds;

    self.panelWindow = [[UIWindow alloc] initWithFrame:scr];
    self.panelWindow.windowLevel = UIWindowLevelAlert + 100;
    self.panelWindow.backgroundColor = UIColor.clearColor;
    self.panelWindow.rootViewController = [UIViewController new];
    self.panelWindow.hidden = NO;

    self.buttonWindow = [[UIWindow alloc] initWithFrame:scr];
    self.buttonWindow.windowLevel = UIWindowLevelAlert + 200;
    self.buttonWindow.backgroundColor = UIColor.clearColor;
    self.buttonWindow.rootViewController = [UIViewController new];
    self.buttonWindow.hidden = NO;
}

- (void)buildPanel {
    JoystickConfig *cfg = [JoystickConfig shared];
    CGFloat w = 320, h = 470;
    UIView *panel = [[UIView alloc] initWithFrame:CGRectMake(0, 0, w, h)];
    panel.center = CGPointMake(self.panelWindow.bounds.size.width / 2,
                               self.panelWindow.bounds.size.height / 2);
    panel.backgroundColor = [UIColor colorWithWhite:0.1 alpha:0.92];
    panel.layer.cornerRadius = 12;
    panel.tag = 1001;
    [self.panelWindow.rootViewController.view addSubview:panel];

    UILabel *title = [[UILabel alloc] initWithFrame:CGRectMake(0, 10, w, 30)];
    title.text = @"摇杆自动控制";
    title.textColor = UIColor.whiteColor;
    title.textAlignment = NSTextAlignmentCenter;
    title.font = [UIFont boldSystemFontOfSize:18];
    [panel addSubview:title];

    CGFloat y = 50;
    UILabel *ml = [[UILabel alloc] initWithFrame:CGRectMake(20, y, 120, 30)];
    ml.text = @"总开关"; ml.textColor = UIColor.whiteColor;
    [panel addSubview:ml];

    UISwitch *sw = [[UISwitch alloc] initWithFrame:CGRectMake(240, y, 51, 31)];
    sw.on = cfg.masterEnabled; sw.tag = 2001;
    [sw addTarget:self action:@selector(masterSwitchChanged:)
            forControlEvents:UIControlEventValueChanged];
    [panel addSubview:sw];
    y += 45;

    [self addRowToPanel:panel y:y title:@"每秒次数"
                 value:[NSString stringWithFormat:@"%.1f", cfg.tapsPerSecond]
                   tag:2002 kb:UIKeyboardTypeDecimalPad]; y += 45;
    [self addRowToPanel:panel y:y title:@"摇杆中心 X"
                 value:[NSString stringWithFormat:@"%.0f", cfg.joystickX]
                   tag:2003 kb:UIKeyboardTypeNumberPad]; y += 45;
    [self addRowToPanel:panel y:y title:@"摇杆中心 Y"
                 value:[NSString stringWithFormat:@"%.0f", cfg.joystickY]
                   tag:2004 kb:UIKeyboardTypeNumberPad]; y += 45;
    [self addRowToPanel:panel y:y title:@"拉动距离"
                 value:[NSString stringWithFormat:@"%.0f", cfg.pullDistance]
                   tag:2005 kb:UIKeyboardTypeNumberPad]; y += 55;

    UIButton *saveBtn = [self makeButton:@"保存配置"
        color:[UIColor colorWithRed:0.2 green:0.5 blue:0.8 alpha:1] action:@selector(saveConfig)];
    saveBtn.frame = CGRectMake(20, y, 90, 36); [panel addSubview:saveBtn];

    UIButton *resetBtn = [self makeButton:@"恢复默认"
        color:[UIColor colorWithRed:0.5 green:0.5 blue:0.5 alpha:1] action:@selector(resetConfig)];
    resetBtn.frame = CGRectMake(115, y, 90, 36); [panel addSubview:resetBtn];

    UIButton *exitBtn = [self makeButton:@"退出"
        color:[UIColor colorWithRed:0.8 green:0.2 blue:0.2 alpha:1] action:@selector(exitPlugin)];
    exitBtn.frame = CGRectMake(210, y, 90, 36); [panel addSubview:exitBtn];

    y += 55;
    UILabel *tip = [[UILabel alloc] initWithFrame:CGRectMake(10, y, w - 20, 40)];
    tip.text = @"音量+ 显示面板  音量- 隐藏面板\n(起停按钮始终显示)";
    tip.textColor = UIColor.lightGrayColor;
    tip.font = [UIFont systemFontOfSize:11];
    tip.numberOfLines = 2;
    tip.textAlignment = NSTextAlignmentCenter;
    [panel addSubview:tip];
}

- (void)addRowToPanel:(UIView *)panel y:(CGFloat)y title:(NSString *)title
                value:(NSString *)value tag:(NSInteger)tag kb:(UIKeyboardType)kb {
    UILabel *l = [[UILabel alloc] initWithFrame:CGRectMake(20, y, 120, 30)];
    l.text = title; l.textColor = UIColor.whiteColor;
    [panel addSubview:l];

    UITextField *tf = [[UITextField alloc] initWithFrame:CGRectMake(150, y, 100, 30)];
    tf.text = value;
    tf.textColor = UIColor.whiteColor;
    tf.backgroundColor = [UIColor colorWithWhite:0.22 alpha:1];
    tf.keyboardType = kb;
    tf.textAlignment = NSTextAlignmentCenter;
    tf.layer.cornerRadius = 6;
    tf.tag = tag;
    [panel addSubview:tf];
}

- (UIButton *)makeButton:(NSString *)title color:(UIColor *)c action:(SEL)sel {
    UIButton *b = [UIButton buttonWithType:UIButtonTypeSystem];
    [b setTitle:title forState:UIControlStateNormal];
    [b setTitleColor:UIColor.whiteColor forState:UIControlStateNormal];
    b.backgroundColor = c;
    b.titleLabel.font = [UIFont systemFontOfSize:13];
    b.layer.cornerRadius = 6;
    [b addTarget:self action:sel forControlEvents:UIControlEventTouchUpInside];
    return b;
}

- (void)buildStartStopButton {
    JoystickConfig *cfg = [JoystickConfig shared];
    UIButton *btn = [UIButton buttonWithType:UIButtonTypeCustom];
    btn.frame = CGRectMake(cfg.buttonX, cfg.buttonY, 40, 40);
    btn.layer.cornerRadius = 20;
    btn.backgroundColor = [UIColor colorWithRed:0.2 green:0.65 blue:0.2 alpha:0.95];
    [btn setTitle:@"开" forState:UIControlStateNormal];
    [btn setTitleColor:UIColor.whiteColor forState:UIControlStateNormal];
    btn.titleLabel.font = [UIFont boldSystemFontOfSize:13];
    btn.layer.borderWidth = 2;
    btn.layer.borderColor = UIColor.whiteColor.CGColor;
    [self.buttonWindow.rootViewController.view addSubview:btn];
    self.startStopButton = btn;

    UITapGestureRecognizer *tap =
        [[UITapGestureRecognizer alloc] initWithTarget:self action:@selector(toggleRunning)];
    [btn addGestureRecognizer:tap];

    UIPanGestureRecognizer *pan =
        [[UIPanGestureRecognizer alloc] initWithTarget:self action:@selector(handlePan:)];
    [btn addGestureRecognizer:pan];
    [tap requireGestureRecognizerToFail:pan];
}

- (void)toggleRunning {
    JoystickConfig *cfg = [JoystickConfig shared];
    if (!cfg.masterEnabled) { [self toast:@"请先打开总开关"]; return; }
    self.running = !self.running;
    if (self.running) {
        [self startLoop];
        self.startStopButton.backgroundColor =
            [UIColor colorWithRed:0.85 green:0.2 blue:0.2 alpha:0.95];
        [self.startStopButton setTitle:@"停" forState:UIControlStateNormal];
    } else {
        [self stopLoop];
        self.startStopButton.backgroundColor =
            [UIColor colorWithRed:0.2 green:0.65 blue:0.2 alpha:0.95];
        [self.startStopButton setTitle:@"开" forState:UIControlStateNormal];
    }
}

- (void)handlePan:(UIPanGestureRecognizer *)pan {
    UIView *v = pan.view;
    CGPoint tr = [pan translationInView:v.superview];
    v.center = CGPointMake(v.center.x + tr.x, v.center.y + tr.y);
    [pan setTranslation:CGPointZero inView:v.superview];
    if (pan.state == UIGestureRecognizerStateEnded) {
        JoystickConfig *cfg = [JoystickConfig shared];
        cfg.buttonX = v.frame.origin.x;
        cfg.buttonY = v.frame.origin.y;
        [cfg save];
    }
}

- (void)startLoop { self.stepIndex = 0; [self doStep]; }

- (void)stopLoop {
    self.running = NO;
    JoystickConfig *cfg = [JoystickConfig shared];
    injectTouch(CGPointMake(cfg.joystickX, cfg.joystickY), NO);
}

- (void)doStep {
    if (!self.running) return;
    JoystickConfig *cfg = [JoystickConfig shared];
    float tps = MAX(cfg.tapsPerSecond, 0.1f);
    NSTimeInterval dur = 1.0 / tps;

    CGPoint center = CGPointMake(cfg.joystickX, cfg.joystickY);
    BOOL left = (self.stepIndex % 2 == 0);
    CGPoint target = left
        ? CGPointMake(center.x - cfg.pullDistance, center.y)
        : CGPointMake(center.x + cfg.pullDistance, center.y);
    self.stepIndex++;

    injectTouch(center, YES);
    __weak typeof(self) ws = self;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.02 * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
        if (!ws.running) return;
        injectTouch(target, YES);
    });
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(dur * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
        injectTouch(target, NO);
        if (ws.running) [ws doStep];
    });
}

- (void)masterSwitchChanged:(UISwitch *)sw {
    JoystickConfig *cfg = [JoystickConfig shared];
    cfg.masterEnabled = sw.on;
    [cfg save];
    if (!sw.on) {
        [self stopLoop];
        self.startStopButton.backgroundColor =
            [UIColor colorWithRed:0.2 green:0.65 blue:0.2 alpha:0.95];
        [self.startStopButton setTitle:@"开" forState:UIControlStateNormal];
    }
}

- (void)saveConfig {
    UIView *panel = [self.panelWindow viewWithTag:1001]; if (!panel) return;
    JoystickConfig *cfg = [JoystickConfig shared];
    cfg.tapsPerSecond = [[panel viewWithTag:2002].text floatValue];
    cfg.joystickX     = [[panel viewWithTag:2003].text floatValue];
    cfg.joystickY     = [[panel viewWithTag:2004].text floatValue];
    cfg.pullDistance  = [[panel viewWithTag:2005].text floatValue];
    [cfg save];
    [self toast:@"配置已保存"];
}

- (void)resetConfig {
    JoystickConfig *cfg = [JoystickConfig shared];
    [cfg resetDefaults]; [cfg save];
    UIView *panel = [self.panelWindow viewWithTag:1001];
    if (panel) {
        [panel viewWithTag:2002].text = [NSString stringWithFormat:@"%.1f", cfg.tapsPerSecond];
        [panel viewWithTag:2003].text = [NSString stringWithFormat:@"%.0f", cfg.joystickX];
        [panel viewWithTag:2004].text = [NSString stringWithFormat:@"%.0f", cfg.joystickY];
        [panel viewWithTag:2005].text = [NSString stringWithFormat:@"%.0f", cfg.pullDistance];
        ((UISwitch *)[panel viewWithTag:2001]).on = cfg.masterEnabled;
    }
    [self stopLoop]; self.running = NO;
    [self toast:@"已恢复默认"];
}

- (void)exitPlugin {
    [self stopLoop]; self.running = NO;
    [self toast:@"插件已退出，请重启游戏"];
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(1.2 * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
        self.panelWindow.hidden = YES;
        self.buttonWindow.hidden = YES;
        self.panelWindow = nil; self.buttonWindow = nil;
    });
}

- (void)setupVolumeListener {
    [[NSNotificationCenter defaultCenter]
        addObserver:self selector:@selector(volumeChanged:)
               name:@"AVSystemController_SystemVolumeDidChangeNotification" object:nil];
}

- (void)volumeChanged:(NSNotification *)note {
    NSString *reason =
        note.userInfo[@"AVSystemController_AudioVolumeChangeReasonNotificationParameter"];
    if (![reason isEqualToString:@"ExplicitVolumeChange"]) return;
    float vol = [note.userInfo[@"AVSystemController_AudioVolumeNotificationParameter"] floatValue];
    static float last = -1;
    if (last < 0) { last = vol; return; }
    if (vol > last) [self showPanel]; else if (vol < last) [self hidePanel];
    last = vol;
}

- (void)showPanel {
    JoystickConfig *cfg = [JoystickConfig shared];
    cfg.panelVisible = YES; [cfg save]; [self refreshPanelVisibility];
}
- (void)hidePanel {
    JoystickConfig *cfg = [JoystickConfig shared];
    cfg.panelVisible = NO; [cfg save]; [self refreshPanelVisibility];
}
- (void)refreshPanelVisibility {
    UIView *panel = [self.panelWindow viewWithTag:1001];
    panel.hidden = ![JoystickConfig shared].panelVisible;
}

- (void)toast:(NSString *)text {
    UIWindow *win = self.panelWindow; if (!win) return;
    UILabel *l = [[UILabel alloc] initWithFrame:CGRectMake(0, 0, 220, 42)];
    l.text = text; l.textColor = UIColor.whiteColor;
    l.backgroundColor = [UIColor colorWithWhite:0 alpha:0.85];
    l.textAlignment = NSTextAlignmentCenter;
    l.layer.cornerRadius = 8; l.clipsToBounds = YES;
    l.font = [UIFont systemFontOfSize:13];
    l.center = CGPointMake(win.bounds.size.width / 2, win.bounds.size.height - 120);
    [win.rootViewController.view addSubview:l];
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(1.2 * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
        [UIView animateWithDuration:0.25 animations:^{ l.alpha = 0; }
                         completion:^(BOOL f) { [l removeFromSuperview]; }];
    });
}
@end

#pragma mark - ===== 初始化 =====

%ctor {
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(4.0 * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
        if ([UIApplication sharedApplication]) [[JoystickManager shared] setup];
    });
}
