#import <AppKit/AppKit.h>
#import <ApplicationServices/ApplicationServices.h>
#include <unistd.h>

unsigned ws_setup_uid(void) { return getuid(); }

static void openPrivacy(NSString *anchor) {
    NSString *url = [@"x-apple.systempreferences:com.apple.preference.security?" stringByAppendingString:anchor];
    if (![[NSWorkspace sharedWorkspace] openURL:[NSURL URLWithString:url]]) {
        [[NSWorkspace sharedWorkspace] openURL:[NSURL fileURLWithPath:@"/System/Applications/System Settings.app"]];
    }
}

// Called only on the main thread of the same bundle that runs the server.
// Return 0 to close, 1 to recheck, or 2 to start the installed LaunchAgent.
int ws_setup_step(const char *config, int inputNeeded, int ready, const char *service) {
    @autoreleasepool {
        static BOOL shown = NO;
        NSApplication *app = [NSApplication sharedApplication];
        [app setActivationPolicy:NSApplicationActivationPolicyRegular];
        if (!shown) {
            [app activateIgnoringOtherApps:YES];
            shown = YES;
        }

        BOOL screen = CGPreflightScreenCaptureAccess();
        BOOL input = AXIsProcessTrusted();
        NSString *inputStatus = !inputNeeded ? @"配置未启用键鼠控制" : input ? @"已授权" : @"未授权";
        NSAlert *alert = [[NSAlert alloc] init];
        alert.messageText = @"Wayshare Preview 设置向导";
        alert.informativeText = [NSString stringWithFormat:
            @"屏幕录制：%@\n辅助功能：%@\n\n%@%@\n\n授权后回到这里点「重新检查」。如果 macOS 提示退出并重新打开，请重新双击 Wayshare Preview。",
            screen ? @"已授权" : @"未授权", inputStatus,
            [NSString stringWithUTF8String:config], [NSString stringWithUTF8String:service]];

        BOOL canStart = ready && screen && (!inputNeeded || input);
        if (!screen) [alert addButtonWithTitle:@"申请屏幕录制"];
        else if (inputNeeded && !input) [alert addButtonWithTitle:@"申请辅助功能"];
        else if (canStart) [alert addButtonWithTitle:@"启动服务"];
        else [alert addButtonWithTitle:@"重新检查"];
        BOOL separateRecheck = !screen || (inputNeeded && !input) || canStart;
        if (separateRecheck) {
            [alert addButtonWithTitle:@"重新检查"];
        }
        [alert addButtonWithTitle:@"在 Finder 中显示应用"];
        NSButton *close = [alert addButtonWithTitle:@"关闭"];
        close.keyEquivalent = @"\033";
        NSModalResponse button = [alert runModal];
        if (button == NSAlertFirstButtonReturn) {
            if (!screen) {
                CGRequestScreenCaptureAccess();
                openPrivacy(@"Privacy_ScreenCapture");
            } else if (inputNeeded && !input) {
                AXIsProcessTrustedWithOptions((__bridge CFDictionaryRef)@{
                    (__bridge NSString *)kAXTrustedCheckOptionPrompt: @YES
                });
                openPrivacy(@"Privacy_Accessibility");
            } else if (canStart) {
                return 2;
            }
            return 1;
        }
        NSInteger finderButton = separateRecheck ? NSAlertThirdButtonReturn : NSAlertSecondButtonReturn;
        if (button == finderButton) {
            [[NSWorkspace sharedWorkspace] activateFileViewerSelectingURLs:@[[NSBundle mainBundle].bundleURL]];
            return 1;
        }
        return button == NSAlertSecondButtonReturn ? 1 : 0;
    }
}
