#import <AppKit/AppKit.h>
#import <ApplicationServices/ApplicationServices.h>
#include <stdint.h>
#include <unistd.h>

unsigned ws_setup_uid(void) { return getuid(); }
extern void ws_state(uint16_t info[5], char user[65]);
extern int ws_control(int action);
extern int ws_save_credentials(const char *, const char *, const char *);

static NSString *const EnabledKey = @"WayshareServiceEnabled";

static void openPrivacy(NSString *anchor) {
    NSString *url = [@"x-apple.systempreferences:com.apple.preference.security?" stringByAppendingString:anchor];
    if (![[NSWorkspace sharedWorkspace] openURL:[NSURL URLWithString:url]]) {
        [[NSWorkspace sharedWorkspace] openURL:[NSURL fileURLWithPath:@"/System/Applications/System Settings.app"]];
    }
}

static NSTextField *label(NSString *text, CGFloat size, NSFontWeight weight) {
    NSTextField *v = [NSTextField wrappingLabelWithString:text];
    v.font = [NSFont systemFontOfSize:size weight:weight];
    return v;
}

static NSStackView *stack(NSUserInterfaceLayoutOrientation orientation, NSArray<NSView *> *children, CGFloat spacing) {
    NSStackView *view = [NSStackView stackViewWithViews:children];
    view.orientation = orientation;
    view.spacing = spacing;
    view.alignment = orientation == NSUserInterfaceLayoutOrientationVertical ? NSLayoutAttributeLeading : NSLayoutAttributeCenterY;
    return view;
}

static NSWindow *makeWindow(NSString *name, NSStackView *content) {
    NSWindow *window = [[NSWindow alloc] initWithContentRect:NSMakeRect(0, 0, 478, 368)
        styleMask:NSWindowStyleMaskTitled | NSWindowStyleMaskClosable
        backing:NSBackingStoreBuffered defer:NO];
    window.title = name;
    window.releasedWhenClosed = NO;
    NSView *root = window.contentView;
    [root addSubview:content];
    content.translatesAutoresizingMaskIntoConstraints = NO;
    [NSLayoutConstraint activateConstraints:@[
        [content.topAnchor constraintEqualToAnchor:root.topAnchor constant:25],
        [content.leadingAnchor constraintEqualToAnchor:root.leadingAnchor constant:25],
        [content.trailingAnchor constraintEqualToAnchor:root.trailingAnchor constant:-25],
        [content.bottomAnchor constraintLessThanOrEqualToAnchor:root.bottomAnchor constant:-18]
    ]];
    [window center];
    return window;
}

@interface WayshareController : NSObject <NSApplicationDelegate, NSWindowDelegate>
@property(nonatomic, strong) NSStatusItem *item;
@property(nonatomic, strong) NSMenuItem *summary;
@property(nonatomic, strong) NSMenuItem *ports;
@property(nonatomic, strong) NSMenuItem *toggle;
@property(nonatomic, strong) NSWindow *guide;
@property(nonatomic, strong) NSWindow *account;
@property(nonatomic, strong) NSTextField *screen;
@property(nonatomic, strong) NSTextField *input;
@property(nonatomic, strong) NSTextField *configuration;
@property(nonatomic, strong) NSTextField *message;
@property(nonatomic, strong) NSTextField *username;
@property(nonatomic, strong) NSSecureTextField *password;
@property(nonatomic, strong) NSSecureTextField *confirmation;
@property(nonatomic, strong) NSTextField *accountMessage;
@property(nonatomic, strong) NSString *savedUser;
@property BOOL enabled;
@property BOOL loaded;
@property BOOL permissionReady;
@property BOOL polling;
@property BOOL ready;
@property BOOL inputRequired;
@property BOOL saving;
@property uint16_t state;
@property uint16_t tcp;
@property uint16_t udp;
@property NSTimeInterval nextTry;
@property NSTimeInterval probeUntil;
@property NSUInteger attempts;
@end

@implementation WayshareController
- (NSMenuItem *)itemWithTitle:(NSString *)title action:(SEL)action {
    NSMenuItem *item = [[NSMenuItem alloc] initWithTitle:title action:action keyEquivalent:@""];
    item.target = self;
    return item;
}

- (void)applicationDidFinishLaunching:(NSNotification *)notification {
    NSUserDefaults *defaults = [NSUserDefaults standardUserDefaults];
    [defaults registerDefaults:@{EnabledKey: @YES}];
    self.enabled = [defaults boolForKey:EnabledKey];
    self.item = [[NSStatusBar systemStatusBar] statusItemWithLength:NSVariableStatusItemLength];
    self.summary = [self itemWithTitle:@"Wayshare · 正在检查" action:NULL];
    self.ports = [self itemWithTitle:@"连接端口待检查" action:NULL];
    self.toggle = [self itemWithTitle:@"关闭服务开关" action:@selector(toggleService:)];
    NSMenu *menu = [[NSMenu alloc] initWithTitle:@"Wayshare"];
    [menu addItem:self.summary];
    [menu addItem:self.ports];
    [menu addItem:NSMenuItem.separatorItem];
    [menu addItem:self.toggle];
    [menu addItem:[self itemWithTitle:@"权限与配置…" action:@selector(showGuide:)]];
    [menu addItem:[self itemWithTitle:@"账号与密码…" action:@selector(showAccount:)]];
    [menu addItem:NSMenuItem.separatorItem];
    [menu addItem:[self itemWithTitle:@"退出菜单栏" action:@selector(quit:)]];
    self.item.menu = menu;
    [self refreshLabels];
    [NSTimer scheduledTimerWithTimeInterval:2 target:self selector:@selector(tick:) userInfo:nil repeats:YES];
    [self tick:nil];
}

- (void)applicationDidBecomeActive:(NSNotification *)notification { [self tick:nil]; }
- (BOOL)applicationShouldHandleReopen:(NSApplication *)app hasVisibleWindows:(BOOL)flag {
    if (!flag) [self showGuide:nil];
    return YES;
}

- (void)quit:(id)sender { [NSApp terminate:nil]; }

- (void)toggleService:(id)sender {
    self.enabled = !self.enabled;
    [[NSUserDefaults standardUserDefaults] setBool:self.enabled forKey:EnabledKey];
    self.attempts = 0;
    self.nextTry = 0;
    if (!self.enabled && self.state >= 2) ws_control(0);
    if (self.enabled && (!self.ready || !CGPreflightScreenCaptureAccess() ||
        (self.inputRequired && !AXIsProcessTrusted()))) [self showGuide:nil];
    [self refreshLabels];
    [self tick:nil];
}

- (void)tick:(id)sender {
    if (self.polling) return;
    self.polling = YES;
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
        uint16_t info[5];
        char user[65];
        ws_state(info, user);
        uint16_t state = info[0], tcp = info[3], udp = info[4];
        BOOL ready = info[1] != 0, input = info[2] != 0;
        NSString *name = [NSString stringWithUTF8String:user] ?: @"";
        dispatch_async(dispatch_get_main_queue(), ^{
            self.polling = NO;
            self.state = state;
            self.ready = ready;
            self.inputRequired = input;
            self.tcp = tcp;
            self.udp = udp;
            self.savedUser = name;
            BOOL allowed = CGPreflightScreenCaptureAccess() && (!input || AXIsProcessTrusted());
            NSTimeInterval now = [NSProcessInfo processInfo].systemUptime;
            if (allowed && !self.permissionReady) {
                self.attempts = 0;
                self.nextTry = 0;
            }
            self.permissionReady = allowed;
            if (!self.enabled && state >= 2) {
                ws_control(0);
            } else if (state == 3) {
                self.attempts = 0;
                self.nextTry = 0;
                self.probeUntil = 0;
            } else if (self.enabled && ready && state == 1 && now >= self.nextTry &&
                       self.attempts < 4 && (allowed || now < self.probeUntil)) {
                // The fresh LaunchAgent always performs its own permission checks.
                self.attempts++;
                self.nextTry = now + 8;
                ws_control(1);
            }
            if (!self.loaded) {
                self.loaded = YES;
                if (state != 3 && (!allowed || !ready)) [self showGuide:nil];
            }
            [self refreshLabels];
        });
    });
}

- (void)refreshLabels {
    BOOL screen = CGPreflightScreenCaptureAccess();
    BOOL input = AXIsProcessTrusted();
    BOOL live = self.state == 3;
    NSString *status = !self.loaded ? @"正在检查" : live ? (self.enabled ? @"运行中" : @"正在停止") :
        self.state == 0 ? @"服务未注册" : !self.enabled ? @"已停止" :
        !screen || (self.inputRequired && !input) ? @"等待授权" : !self.ready ? @"等待配置" :
        self.attempts >= 4 && self.state == 1 ? @"未能启动" : @"正在启动";
    self.summary.title = [@"Wayshare · " stringByAppendingString:status];
    self.ports.title = self.tcp ? [NSString stringWithFormat:@"TCP %u  ·  视频 UDP %u", (unsigned)self.tcp, (unsigned)self.udp] : @"连接端口待检查";
    self.toggle.title = self.enabled ? @"关闭服务开关" : @"启动服务";
    self.item.button.toolTip = self.summary.title;
    self.item.button.image = [NSImage imageWithSystemSymbolName:(live ? @"display" : @"display.trianglebadge.exclamationmark")
        accessibilityDescription:self.summary.title];
    if (!self.item.button.image) self.item.button.title = @"Wayshare";
    self.screen.stringValue = screen ? @"已授权" : @"尚未生效";
    self.input.stringValue = !self.inputRequired ? @"键鼠控制未启用" : input ? @"已授权" : @"尚未生效";
    self.screen.textColor = screen ? NSColor.systemGreenColor : NSColor.systemOrangeColor;
    self.input.textColor = !self.inputRequired ? NSColor.secondaryLabelColor : input ? NSColor.systemGreenColor : NSColor.systemOrangeColor;
    self.configuration.stringValue = self.ready ? self.ports.title : @"还需要有效的账号和服务配置";
    self.message.stringValue = live ? @"服务已开始监听。可以从 MOOR 连接。" :
        !self.enabled ? @"服务开关已关闭。授权完成后也会保持关闭。" :
        self.attempts >= 4 ? @"服务未开始监听。如果系统显示已经允许，请移除旧条目，再添加当前 Wayshare 应用。" :
        @"在系统设置完成授权后，Wayshare 会自动检查并启动服务。";
}

- (void)preparePermissionProbe {
    self.attempts = 0;
    self.nextTry = 0;
    self.probeUntil = [NSProcessInfo processInfo].systemUptime + 100;
}

- (void)requestScreen:(id)sender {
    [self preparePermissionProbe];
    if (!CGPreflightScreenCaptureAccess()) CGRequestScreenCaptureAccess();
    openPrivacy(@"Privacy_ScreenCapture");
}

- (void)requestInput:(id)sender {
    [self preparePermissionProbe];
    if (!AXIsProcessTrusted()) AXIsProcessTrustedWithOptions((__bridge CFDictionaryRef)@{
        (__bridge NSString *)kAXTrustedCheckOptionPrompt: @YES
    });
    openPrivacy(@"Privacy_Accessibility");
}

- (void)reveal:(id)sender {
    [[NSWorkspace sharedWorkspace] activateFileViewerSelectingURLs:@[[NSBundle mainBundle].bundleURL]];
}

- (NSView *)permissionRow:(NSString *)title description:(NSString *)desc status:(NSTextField *)status action:(SEL)action {
    NSTextField *subtitle = label(desc, 12, NSFontWeightRegular);
    subtitle.textColor = NSColor.secondaryLabelColor;
    NSStackView *copy = stack(NSUserInterfaceLayoutOrientationVertical, @[label(title, 14, NSFontWeightSemibold), subtitle], 3);
    NSButton *settings = [NSButton buttonWithTitle:@"打开设置" target:self action:action];
    settings.accessibilityLabel = [@"打开" stringByAppendingString:title];
    NSStackView *actions = stack(NSUserInterfaceLayoutOrientationHorizontal, @[status, settings], 10);
    [actions setContentHuggingPriority:NSLayoutPriorityRequired forOrientation:NSLayoutConstraintOrientationHorizontal];
    NSStackView *row = stack(NSUserInterfaceLayoutOrientationHorizontal, @[copy, actions], 12);
    [row.widthAnchor constraintEqualToConstant:428].active = YES;
    return row;
}

- (void)showGuide:(id)sender {
    if (!self.guide) {
        self.screen = label(@"正在检查", 12, NSFontWeightSemibold);
        self.input = label(@"正在检查", 12, NSFontWeightSemibold);
        self.configuration = label(@"正在检查配置", 12, NSFontWeightSemibold);
        self.message = label(@"正在检查权限", 12, NSFontWeightRegular);
        self.message.textColor = NSColor.secondaryLabelColor;
        NSTextField *detail = label(@"在各项右侧打开系统设置。", 13, NSFontWeightRegular);
        detail.textColor = NSColor.secondaryLabelColor;
        NSButton *finder = [NSButton buttonWithTitle:@"在 Finder 中显示应用" target:self action:@selector(reveal:)];
        NSStackView *body = stack(NSUserInterfaceLayoutOrientationVertical, @[
            label(@"准备好共享这台 Mac", 24, NSFontWeightBold), detail,
            [self permissionRow:@"屏幕录制" description:@"向 MOOR 传输桌面画面" status:self.screen action:@selector(requestScreen:)],
            [self permissionRow:@"辅助功能" description:@"允许远程键盘和鼠标" status:self.input action:@selector(requestInput:)],
            self.configuration, self.message, finder
        ], 13);
        self.guide = makeWindow(@"Wayshare · 权限与配置", body);
    }
    [self refreshLabels];
    [NSApp activateIgnoringOtherApps:YES];
    [self.guide makeKeyAndOrderFront:nil];
}

- (void)showAccount:(id)sender {
    if (!self.account) {
        self.username = [NSTextField textFieldWithString:@""];
        self.password = [[NSSecureTextField alloc] init];
        self.confirmation = [[NSSecureTextField alloc] init];
        for (NSSecureTextField *field in @[self.password, self.confirmation]) {
            field.editable = YES;
            field.selectable = YES;
            field.bezeled = YES;
            field.drawsBackground = YES;
        }
        self.password.placeholderString = @"至少 8 个字符";
        self.username.accessibilityLabel = @"用户名";
        self.password.accessibilityLabel = @"新密码";
        self.confirmation.accessibilityLabel = @"确认新密码";
        self.accountMessage = label(@"", 12, NSFontWeightRegular);
        self.accountMessage.textColor = NSColor.systemRedColor;
        NSButton *cancel = [NSButton buttonWithTitle:@"取消" target:self action:@selector(cancelAccount:)];
        NSButton *save = [NSButton buttonWithTitle:@"保存" target:self action:@selector(saveAccount:)];
        save.keyEquivalent = @"\r";
        cancel.keyEquivalent = @"\033";
        NSStackView *buttons = stack(NSUserInterfaceLayoutOrientationHorizontal, @[save, cancel], 8);
        NSTextField *detail = label(@"仅用于 MOOR 连接，与 macOS 登录密码分开。保存后会更新现有连接凭据。", 13, NSFontWeightRegular);
        detail.textColor = NSColor.secondaryLabelColor;
        NSMutableArray *fields = [NSMutableArray arrayWithArray:@[label(@"账号与密码", 24, NSFontWeightBold), detail]];
        NSArray *names = @[@"用户名", @"新密码", @"确认新密码"];
        NSArray *inputs = @[self.username, self.password, self.confirmation];
        for (NSUInteger i = 0; i < inputs.count; i++) {
            NSTextField *field = inputs[i];
            [field.widthAnchor constraintEqualToConstant:428].active = YES;
            [fields addObject:stack(NSUserInterfaceLayoutOrientationVertical, @[label(names[i], 12, NSFontWeightSemibold), field], 4)];
        }
        [fields addObjectsFromArray:@[self.accountMessage, buttons]];
        self.account = makeWindow(@"Wayshare · 连接凭据", stack(NSUserInterfaceLayoutOrientationVertical, fields, 9));
        self.account.delegate = self;
        self.username.nextKeyView = self.password;
        self.password.nextKeyView = self.confirmation;
        self.confirmation.nextKeyView = save;
        save.nextKeyView = cancel;
    }
    self.username.stringValue = self.savedUser ?: @"";
    self.password.stringValue = @"";
    self.confirmation.stringValue = @"";
    self.accountMessage.stringValue = @"";
    [NSApp activateIgnoringOtherApps:YES];
    [self.account makeKeyAndOrderFront:nil];
    [self.account makeFirstResponder:self.username];
}

- (void)windowWillClose:(NSNotification *)notification {
    if (notification.object == self.account) {
        self.password.stringValue = @"";
        self.confirmation.stringValue = @"";
    }
}

- (void)cancelAccount:(id)sender {
    if (self.saving) return;
    [self.account makeFirstResponder:nil];
    self.password.stringValue = @"";
    self.confirmation.stringValue = @"";
    [self.account orderOut:nil];
}

- (void)saveAccount:(NSButton *)sender {
    if (self.saving) return;
    [self.account makeFirstResponder:nil];
    NSString *name = self.username.stringValue;
    NSString *pw = self.password.stringValue;
    NSString *confirm = self.confirmation.stringValue;
    if (![pw isEqualToString:confirm] || pw.length < 8) {
        self.accountMessage.stringValue = @"请输入至少 8 个字符的密码，两次输入必须一致。";
        return;
    }
    self.saving = YES;
    sender.enabled = NO;
    self.accountMessage.stringValue = @"正在保存…";
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        BOOL saved = ws_save_credentials(name.UTF8String, pw.UTF8String, confirm.UTF8String) != 0;
        dispatch_async(dispatch_get_main_queue(), ^{
            self.saving = NO;
            sender.enabled = YES;
            if (!saved) {
                self.accountMessage.stringValue = @"未能保存。请检查用户名格式或服务配置。";
                return;
            }
            [self cancelAccount:nil];
            self.attempts = 0;
            self.nextTry = 0;
            if (self.enabled && self.state == 3) ws_control(2);
            [self tick:nil];
        });
    });
}
@end

void ws_setup_run(void) {
    @autoreleasepool {
        NSApplication *app = [NSApplication sharedApplication];
        [app setActivationPolicy:NSApplicationActivationPolicyAccessory];
        __attribute__((objc_precise_lifetime)) WayshareController *controller = [[WayshareController alloc] init];
        app.delegate = controller;
        [app run];
        app.delegate = nil;
    }
}
