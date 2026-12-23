#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

/// 以 "-hud" 参数启动的独立 root HUD 守护进程入口；内部接管主线程 RunLoop，不返回。
void SysMonRunHUDDaemon(void);

/// 供 "-check" 参数使用：若守护进程存活返回 1，否则返回 0。
int SysMonCheckHUDDaemon(void);

NS_ASSUME_NONNULL_END
