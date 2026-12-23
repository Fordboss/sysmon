#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

/// 以 "-hud" 参数启动的独立 root HUD 守护进程入口；内部接管主线程 RunLoop，不返回。
void SysMonRunHUDDaemon(void);

/// 供 "-check" 参数使用：若守护进程存活返回 1，否则返回 0。
int SysMonCheckHUDDaemon(void);

/// v1.14 兜底：在主 App 进程内直接建真透明 HUD 窗口（v1.7 已验证可透视）。
/// root 守护进程起不来时用它，保证「至少是透明的」，而不是回退不透明画中画。
/// 返回 YES 表示窗口已建立。注意：App 进后台会被系统冻结，网速会停刷。
BOOL SysMonRunInlineHUD(void);

/// v1.14：撤掉主进程兜底 HUD。
void SysMonStopInlineHUD(void);

NS_ASSUME_NONNULL_END
