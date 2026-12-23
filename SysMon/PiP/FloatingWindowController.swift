import Foundation
import AVKit
import AVFoundation
import UIKit

/// 画中画悬浮小窗（v1.3：改用「视频通话 PiP」通道 + 失败自动重试）。
///
/// v1.1 / v1.2 走 `AVSampleBufferDisplayLayer` 作内容源，真机上报
/// `PGPegasusErrorDomain 错误 -1003`——这是苹果私有 Pegasus 服务对该通道
/// 首次启动的已知拒绝（Apple 开发者论坛多人复现，常见"第二次启动即成功"）。
///
/// v1.3 改用苹果为视频通话 App 提供的官方 PiP 通道：
/// `AVPictureInPictureController.ContentSource(activeVideoCallSourceView:contentViewController:)`
/// + `AVPictureInPictureVideoCallViewController`。
/// 不需要 CVPixelBuffer / CMSampleBuffer / 时间基，系统兼容性更好，
/// 且失败时自动延迟重试（针对首次 -1003 的时序问题）。
@MainActor
final class FloatingWindowController: NSObject, ObservableObject {

    static let shared = FloatingWindowController()

    // MARK: - 对外状态

    @Published private(set) var isSupported = false
    @Published private(set) var isActive = false
    @Published private(set) var possible = false
    @Published private(set) var lastError: String?
    @Published private(set) var diagnostics = "未启动"
    /// 当前悬浮通道：真透明 HUD / 画中画 / 未启动
    @Published private(set) var channel = "未启动"
    @Published private(set) var hudFallbackNote: String?
    /// 小窗不透明度（0.15 ~ 1.0）。HUD 通道为真透视 alpha，PiP 回退时为亮度淡出。
    @Published private(set) var opacity: Double = 0.65
    private var hudActive = false

    // MARK: - 核心对象

    private var pipController: AVPictureInPictureController?
    private var pipVideoVC: AVPictureInPictureVideoCallViewController?
    private var pipImageView: UIImageView?
    private var previewImageView: UIImageView?

    /// 极低幅度音频源，用于维持后台 audio 会话
    private var silentPlayer: AVAudioPlayer?
    private var renderTimer: DispatchSourceTimer?
    /// v1.15：主进程 HUD 兜底时的后台任务，防止进程被立刻挂起导致数字停刷
    private var inlineBgTask: UIBackgroundTaskIdentifier = .invalid
    private let frameIntervalSeconds: Double = 0.5
    private let frameSize = CGSize(width: 600, height: 300)   // v1.4：2:1 极小窗
    private static let opacityKey = "sysmon.pip.opacity"

    private var latestSnapshot: MetricsSnapshot = .empty
    private var lastRenderTime: CFTimeInterval = 0

    /// 宿主 view（必须真实可见，作为 activeVideoCallSourceView）
    private weak var hostView: UIView?
    private var possibleObservation: NSKeyValueObservation?
    private var wantActive = false
    private var retryCount = 0
    private let maxRetry = 3

    // MARK: - 初始化

    private override init() {
        super.init()
        isSupported = AVPictureInPictureController.isPictureInPictureSupported()
        opacity = Self.loadOpacity()
        registerNotifications()
        updateDiagnostics()
    }

    private static func loadOpacity() -> Double {
        let v = UserDefaults.standard.double(forKey: opacityKey)
        if v < 0.15 || v > 1.0 { return 0.65 }
        return v
    }

    func setOpacity(_ value: Double) {
        let clamped = min(max(value, 0.15), 1.0)
        opacity = clamped
        UserDefaults.standard.set(clamped, forKey: Self.opacityKey)
        if hudActive {
            SysMonHUD.setHudOpacity(clamped)
        } else {
            renderFrame(MetricsStore.shared.snapshot)
        }
    }

    private func registerNotifications() {
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(handlePipStart),
            name: Notification.Name("AVPictureInPictureControllerDidStartPictureInPictureNotification"),
            object: nil
        )
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(handlePipStop),
            name: Notification.Name("AVPictureInPictureControllerDidStopPictureInPictureNotification"),
            object: nil
        )
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(handlePipFailed(_:)),
            name: Notification.Name("AVPictureInPictureControllerFailedToStartPictureInPictureNotification"),
            object: nil
        )
    }

    // MARK: - 宿主视图

    /// ContentView 的 PiPHostView 调用这里，把预览图挂到可见宿主上。
    func attachHostLayer(to view: UIView) {
        guard hostView !== view else { return }
        hostView = view
        previewImageView?.removeFromSuperview()
        let pv = UIImageView(frame: view.bounds)
        pv.contentMode = .scaleAspectFill
        pv.backgroundColor = UIColor(red: 0.05, green: 0.05, blue: 0.07, alpha: 1)
        pv.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        view.addSubview(pv)
        previewImageView = pv
        updateDiagnostics()
    }

    func syncHostLayerFrame() {
        guard let host = hostView else { return }
        previewImageView?.frame = host.bounds
    }

    // MARK: - 开启 / 关闭

    func start() {
        wantActive = true
        retryCount = 0

        // v1.8：无论 HUD 还是 PiP，都必须先起后台保活。
        // HUD 不占音频通道，但 App 退到后台若无 UIBackgroundModes=audio 保活，
        // 进程会被系统挂起 → MetricsStore 采样停摆 → 小窗网速恒 0。
        configureAudioSession()
        startSilentAudio()

        // v1.9：优先以 root 拉起独立 HUD 守护进程（真透明 + 后台实时 + 可拖动）；
        // 不可用则回退 v1.5 的 PiP 通道
        if SysMonHUD.supported() {
            if SysMonHUD.startDaemon() {
                SysMonHUD.setHudOpacity(opacity)
                hudActive = true
                channel = "独立 HUD 进程"
                hudFallbackNote = nil
                isActive = true
                lastError = nil
                updateDiagnostics()
                return
            }
            // v1.14：root 守护进程起不来时，先在主 App 进程内建真透明 HUD（v1.7 已验证可透视），
            // 保证「至少是透明的」；代价是 App 进后台会被系统冻结、网速停刷。
            if SysMonHUD.startInlineHUD() {
                hudActive = true
                channel = "主进程 HUD(SpringBoard 托管)"
                let why = SysMonHUD.lastError() ?? ""
                hudFallbackNote = "root 守护进程不可用（\(why)），已用主进程真透明 HUD 兜底"
                isActive = true
                lastError = nil
                beginInlineBackgroundTask()
                updateDiagnostics()
                return
            }
            channel = "画中画(HUD失败)"
            let whyPip = SysMonHUD.lastError() ?? ""
            hudFallbackNote = "独立 HUD 启动失败：\(whyPip)，已回退画中画"
        } else {
            channel = "画中画"
        }

        guard isSupported else {
            lastError = "此设备不支持画中画"
            updateDiagnostics()
            return
        }
        guard let host = hostView else {
            lastError = "悬浮窗宿主视图未就绪，请停留在主界面再开启"
            updateDiagnostics()
            return
        }
        guard host.window != nil, host.bounds.width >= 8, host.bounds.height >= 8 else {
            lastError = "悬浮窗宿主视图尺寸异常，请回到主界面重试"
            updateDiagnostics()
            return
        }

        lastError = nil
        configureAudioSession()
        startSilentAudio()

        // 先画一帧，保证宿主和小窗内容视图都不是空白
        let snap = MetricsStore.shared.snapshot
        latestSnapshot = snap
        renderFrame(snap)

        if pipController == nil {
            let vc = AVPictureInPictureVideoCallViewController()
            // v1.5：112×56 低于系统最小下限，iOS 16 会放弃 preferredContentSize 回退到全屏宽大窗。
            // 180×90 是系统接受的 2:1 最小档（约 3.2×1.6cm），面积只有 v1.3 的 1/3。
            vc.preferredContentSize = CGSize(width: 180, height: 90)
            let iv = UIImageView(frame: CGRect(x: 0, y: 0, width: 180, height: 90))
            iv.contentMode = .scaleAspectFill
            iv.backgroundColor = UIColor(red: 0.05, green: 0.05, blue: 0.07, alpha: 1)
            iv.autoresizingMask = [.flexibleWidth, .flexibleHeight]
            vc.view.addSubview(iv)
            pipImageView = iv
            pipVideoVC = vc

            let source = AVPictureInPictureController.ContentSource(
                activeVideoCallSourceView: host,
                contentViewController: vc
            )
            let controller = AVPictureInPictureController(contentSource: source)
            controller.delegate = self
            controller.canStartPictureInPictureAutomaticallyFromInline = true
            pipController = controller

            possibleObservation = controller.observe(
                \.isPictureInPicturePossible,
                options: [.initial, .new]
            ) { [weak self] _, change in
                guard let newValue = change.newValue else { return }
                Task { @MainActor in
                    guard let self else { return }
                    self.possible = newValue
                    self.updateDiagnostics()
                    if newValue { self.startPipIfReady() }
                }
            }
        }

        pipImageView?.image = previewImageView?.image

        startRendering()
        updateDiagnostics()
        startPipIfReady()

        DispatchQueue.main.asyncAfter(deadline: .now() + 4.0) { [weak self] in
            guard let self, self.wantActive else { return }
            guard let c = self.pipController else { return }
            if !self.isActive && !c.isPictureInPictureActive {
                self.lastError = "画中画未能启动（\(self.diagnostics)）。请确认：设置→通用→画中画→「自动启动画中画」已打开。"
                self.updateDiagnostics()
            }
        }
    }

    private func startPipIfReady() {
        guard wantActive, let c = pipController else { return }
        guard !isActive, !c.isPictureInPictureActive else { return }
        guard c.isPictureInPicturePossible else {
            updateDiagnostics()
            return
        }
        c.startPictureInPicture()
    }

    /// 针对 Pegasus 首次启动拒绝（-1003）的自动重试。
    private func retryStartPip() {
        guard wantActive, retryCount < maxRetry, pipController != nil else { return }
        retryCount += 1
        let delay = 0.5 * Double(retryCount)
        Task { @MainActor [weak self] in
            guard let self, self.wantActive else { return }
            try? await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
            guard self.wantActive, let c = self.pipController,
                  !self.isActive, !c.isPictureInPictureActive else { return }
            self.updateDiagnostics()
            c.startPictureInPicture()
        }
    }

    func stop() {
        wantActive = false
        retryCount = maxRetry
        if hudActive {
            hudActive = false
            SysMonHUD.stopDaemon()
            SysMonHUD.stopInlineHUD()
            endInlineBackgroundTask()
            stopRendering()
            stopSilentAudio()
            deactivateAudioSession()
            isActive = false
            channel = "未启动"
            hudFallbackNote = nil
            lastError = nil
            updateDiagnostics()
            return
        }
        possibleObservation?.invalidate()
        possibleObservation = nil
        pipController?.stopPictureInPicture()
        stopRendering()
        stopSilentAudio()
        deactivateAudioSession()
        isActive = false
        channel = "未启动"
        hudFallbackNote = nil
        lastError = nil
        updateDiagnostics()
    }

    func toggle() {
        isActive ? stop() : start()
    }

    // MARK: - 音视频会话

    private func configureAudioSession() {
        do {
            let session = AVAudioSession.sharedInstance()
            try session.setCategory(.playback, mode: .moviePlayback, options: [.mixWithOthers])
            try session.setActive(true)
        } catch {
            lastError = "音频会话配置失败：\(error.localizedDescription)"
            updateDiagnostics()
        }
    }

    private func deactivateAudioSession() {
        try? AVAudioSession.sharedInstance().setActive(false, options: [.notifyOthersOnDeactivation])
    }

    private func startSilentAudio() {
        guard silentPlayer == nil else { return }
        guard let url = Self.makeNearSilentWav(duration: 2.0) else { return }
        do {
            let player = try AVAudioPlayer(contentsOf: url)
            player.numberOfLoops = -1
            player.volume = 1.0
            player.prepareToPlay()
            player.play()
            silentPlayer = player
        } catch {
            lastError = "静音音频启动失败：\(error.localizedDescription)"
            updateDiagnostics()
        }
    }

    private func stopSilentAudio() {
        silentPlayer?.stop()
        silentPlayer = nil
    }

    // MARK: - v1.15 主进程 HUD 保活

    /// 主进程 HUD 兜底时，进程被挂起数字就不刷新了。
    /// UIBackgroundTask 只争取几分钟，配合 audio 后台模式尽力维持；
    /// 真正可靠的后台常驻仍然只能靠 root 守护进程。
    private func beginInlineBackgroundTask() {
        endInlineBackgroundTask()
        inlineBgTask = UIApplication.shared.beginBackgroundTask(withName: "sysmon.inline.hud") { [weak self] in
            Task { @MainActor in
                self?.endInlineBackgroundTask()
                // 到期后立刻再申请一次，尽量拖延被挂起的时间
                self?.beginInlineBackgroundTask()
            }
        }
    }

    private func endInlineBackgroundTask() {
        guard inlineBgTask != .invalid else { return }
        UIApplication.shared.endBackgroundTask(inlineBgTask)
        inlineBgTask = .invalid
    }

    private static func makeNearSilentWav(duration: Double) -> URL? {
        let sampleRate = 8000
        let frameCount = Int(Double(sampleRate) * duration)
        let dataSize = frameCount * 2

        let amplitude: Double = 0.001
        let freq: Double = 20.0

        var data = Data()
        func append(_ s: String) { data.append(contentsOf: Array(s.utf8)) }
        func append32(_ v: UInt32) { var x = v.littleEndian; withUnsafeBytes(of: &x) { data.append(contentsOf: $0) } }
        func append16(_ v: UInt16) { var x = v.littleEndian; withUnsafeBytes(of: &x) { data.append(contentsOf: $0) } }

        append("RIFF")
        append32(UInt32(36 + dataSize))
        append("WAVE")
        append("fmt ")
        append32(16)
        append16(1)
        append16(1)
        append32(UInt32(sampleRate))
        append32(UInt32(sampleRate * 2))
        append16(2)
        append16(16)
        append("data")
        append32(UInt32(dataSize))

        var pcm = Data(capacity: dataSize)
        for i in 0..<frameCount {
            let t = Double(i) / Double(sampleRate)
            let v = sin(2.0 * Double.pi * freq * t) * amplitude
            let s = Int16(max(-32767, min(32767, v * 32767.0)))
            var le = s.littleEndian
            withUnsafeBytes(of: &le) { pcm.append(contentsOf: $0) }
        }
        data.append(pcm)

        let url = FileManager.default.temporaryDirectory.appendingPathComponent("sysmon-near-silent.wav")
        do {
            try data.write(to: url, options: .atomic)
            return url
        } catch {
            return nil
        }
    }

    // MARK: - 渲染循环（后台可用）

    private func startRendering() {
        guard renderTimer == nil else { return }
        let timer = DispatchSource.makeTimerSource(queue: .main)
        timer.schedule(deadline: .now() + 0.1,
                       repeating: .milliseconds(500),
                       leeway: .milliseconds(50))
        timer.setEventHandler { [weak self] in
            Task { @MainActor in
                guard let self else { return }
                let now = CACurrentMediaTime()
                guard now - self.lastRenderTime >= self.frameIntervalSeconds else { return }
                self.lastRenderTime = now
                self.renderFrame(MetricsStore.shared.snapshot)
                if !self.hudActive, self.wantActive, let c = self.pipController,
                   !c.isPictureInPictureActive, c.isPictureInPicturePossible {
                    c.startPictureInPicture()
                }
            }
        }
        timer.resume()
        renderTimer = timer
    }

    private func stopRendering() {
        renderTimer?.cancel()
        renderTimer = nil
    }

    private func renderFrame(_ snap: MetricsSnapshot) {
        latestSnapshot = snap
        // v1.9：HUD 由独立守护进程自己采样与刷新，主 App 不再喂帧
        if hudActive { return }
        syncHostLayerFrame()
        guard let image = FloatingRenderer.render(snapshot: snap, size: frameSize, opacity: opacity) else { return }
        previewImageView?.image = image
        pipImageView?.image = image
    }

    // MARK: - 诊断

    private func updateDiagnostics() {
        let hostDesc: String
        if let host = hostView {
            hostDesc = String(format: "%.0f×%.0f %@",
                              host.bounds.width, host.bounds.height,
                              host.window == nil ? "无window" : "已挂载")
        } else {
            hostDesc = "未挂载"
        }
        let audioActive = AVAudioSession.sharedInstance().isOtherAudioPlaying ? "占用中" : "正常"
        diagnostics = "通道:\(channel) · 可能启动:\(possible ? "是" : "否") · 画面:\(previewImageView?.image == nil ? "无" : "已绘") · 宿主:\(hostDesc) · 音频:\(audioActive) · 重试:\(retryCount)/\(maxRetry)"
        if let note = hudFallbackNote {
            diagnostics += " · \(note)"
        }
    }

    // MARK: - 通知（nonisolated）

    @objc private nonisolated func handlePipStart() {
        Task { @MainActor in
            self.isActive = true
            self.retryCount = 0
            self.lastError = nil
            self.updateDiagnostics()
        }
    }

    @objc private nonisolated func handlePipStop() {
        Task { @MainActor in
            self.isActive = false
            self.stopRendering()
            self.stopSilentAudio()
            self.deactivateAudioSession()
            self.updateDiagnostics()
        }
    }

    @objc private nonisolated func handlePipFailed(_ note: Notification) {
        var msg = "系统拒绝启动画中画"
        if let err = note.userInfo?["AVPictureInPictureControllerErrorKey"] as? Error {
            msg = "\(msg)：\(err.localizedDescription)"
        }
        Task { @MainActor in
            self.isActive = false
            self.lastError = msg
            self.updateDiagnostics()
            self.retryStartPip()
        }
    }
}

// MARK: - 代理（全部 nonisolated）

extension FloatingWindowController: AVPictureInPictureControllerDelegate {

    nonisolated func pictureInPictureControllerWillStartPictureInPicture(_ controller: AVPictureInPictureController) {
        Task { @MainActor in
            self.isActive = true
            self.retryCount = 0
            self.lastError = nil
            self.updateDiagnostics()
        }
    }

    nonisolated func pictureInPictureControllerDidStartPictureInPicture(_ controller: AVPictureInPictureController) {
        Task { @MainActor in
            self.isActive = true
            self.updateDiagnostics()
        }
    }

    nonisolated func pictureInPictureController(
        _ controller: AVPictureInPictureController,
        failedToStartPictureInPictureWithError error: Error
    ) {
        let nsErr = error as NSError
        Task { @MainActor in
            self.isActive = false
            self.lastError = "启动悬浮窗失败：\(error.localizedDescription)（\(nsErr.domain) \(nsErr.code)）"
            self.updateDiagnostics()
            if nsErr.code == -1003 || self.retryCount < self.maxRetry {
                self.retryStartPip()
            }
        }
    }

    nonisolated func pictureInPictureControllerDidStopPictureInPicture(_ controller: AVPictureInPictureController) {
        Task { @MainActor in
            self.isActive = false
            self.stopRendering()
            self.stopSilentAudio()
            self.deactivateAudioSession()
            self.updateDiagnostics()
        }
    }

    nonisolated func pictureInPictureController(
        _ controller: AVPictureInPictureController,
        restoreUserInterfaceForPictureInPictureStopWithCompletionHandler completionHandler: @escaping (Bool) -> Void
    ) {
        Task { @MainActor in
            if let scene = UIApplication.shared.connectedScenes
                .compactMap({ $0 as? UIWindowScene })
                .first(where: { $0.activationState != .background }),
               let window = scene.windows.first(where: { $0.isKeyWindow }) {
                window.rootViewController?.dismiss(animated: false)
            }
            completionHandler(true)
        }
    }
}
