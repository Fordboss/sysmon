import Foundation
import UIKit

// v1.9：同一个 Mach-O 三种身份
//   正常启动  -> SwiftUI 主 App
//   "-hud"    -> root 权限独立 HUD 守护进程（TrollSpeed 同款）
//   "-check"  -> 轻量探测守护进程是否存活
let args = CommandLine.arguments
let mode = args.count > 1 ? args[1] : ""

switch mode {
case "-hud":
    SysMonRunHUDDaemon()
    exit(0)
case "-check":
    exit(SysMonCheckHUDDaemon())
case "-exit":
    SysMonHUD.stopDaemon()
    exit(0)
default:
    SysMonApp.main()
}
