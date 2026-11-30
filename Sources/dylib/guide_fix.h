// Steam 用戶端裡 Steam Controller 2 的 logo 鍵修正（見 guide_fix.m）
#import <IOKit/hid/IOHIDLib.h>

/// 是 Steam Controller 2 就把 callback、context 換成會先修正 logo 鍵的包裝
void guideFixWrap(IOHIDDeviceRef device, IOHIDReportCallback *callback, void **context);
/// Steam 送給手柄的 SetReport：用來得知 Steam 何時切到組合鍵設定
void guideFixSawSetReport(IOHIDDeviceRef device, IOHIDReportType type, const uint8_t *report, CFIndex length);
