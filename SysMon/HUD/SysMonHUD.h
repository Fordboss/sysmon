#import <Foundation/Foundation.h>

/// TrollStore 全局真透明悬浮窗（TrollSpeed / ChargeLimiter 同款 SpringBoard 窗口托管）。
/// 仅提供与 Swift 侧交互的最小接口，不触碰指标采样与 PiP 代码。
@interface SysMonHUD : NSObject

+ (BOOL)supported;
+ (instancetype)sharedInstance;

- (BOOL)startHUD:(double)opacity;
- (void)stopHUD;
- (void)setHudOpacity:(double)opacity;
- (void)updateCpu:(double)cpu mem:(double)mem down:(double)down up:(double)up;
- (NSString *)lastError;

@end
