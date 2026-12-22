import Foundation
import AVKit
import AVFoundation
import UIKit
import CoreVideo
import CoreMedia

/// 画中画悬浮小窗（v1.2 修复版）。
///
/// iOS 不允许第三方 App 创建"系统级悬浮窗"，唯一能在别的 App 之上显示
/// 自绘内容的合法途径是「画中画」：把指标画面渲染进 `CVPixelBuffer`，
/// 包成 `CMSampleBuffer` 喂给 `AVSampleBufferDisplayLayer`，
/// 由 `AVPictureInPictureController` 把这一层显示成系统小窗。
///
/// v1.1 不能悬浮的三个真实原因（本版全部修复）：
/// 1. ★ PTS 与 controlTimebase 不匹配：controlTimebase 绑的是 host clock
///    （时间从开机算起，可达几十万秒），而旧代码把 PTS 写成 frameCount/4
///    （从 0.25 秒起）。相对时间基而言这些帧"过期了几十万秒"，
///    AVSampleBufferDisplayLayer 全部丢弃 → 无任何可显示内容 →
///    isPictureInPicturePossible 恒为 false → startPictureInPicture 静默失败。
///    现在 PTS 直接取 CMTimebaseGetTime(controlTimebase)。
/// 2. ★ CADisplayLink 与屏幕刷新绑定，App 一退到后台就停摆，
///    不再喂新帧，小窗冻结几秒后被系统判定"播放结束"而收起。
///    现在改用 DispatchSourceTimer(.main)，配合后台 audio 模式持续喂帧。
/// 3. delegate 方法被 @MainActor 隔离（与 ObjC 非隔离协议冲突），
///    且失败通知订阅后空实现，导致启动失败时看不到原因。
///    现在全部 nonisolated + 跳主 actor，并解析通知中的错误。
@MainActor
final class FloatingWindowController: NSObject, ObservableObject {

    static let shared = FloatingWindowController()

    // MARK: - 对外状态

    @Published private(set) var isSupported = false
    @Published private(set) var isActive = false
    @Published private(set) var possible = false
    @Published private(set) var lastError: String?
    @Published private(set) var diagnostics = "未启动"

    // MARK: - 核心对象

    private var pipController: AVPictureInPictureController?
    private let displayLayer = AVSampleBufferDisplayLayer()

    /// 极低幅度音频源，仅用于维持 audio 会话存活（不放真静音，见下）
    private var silentPlayer: AVAudioPlayer?
    private var renderTimer: DispatchSourceTimer?
    private let frameIntervalSeconds: Double = 0.5

    private var latestSnapshot: MetricsSnapshot = .empty
    private var lastRenderTime: CFTimeInterval = 0

    /// 宿主 view。画中画要求 layer 附着在真实可见的视图上
    private weak var hostView: UIView?

    private var possibleObservation: NSKeyValueObservation?

    /// 时间基。AVSampleBufferDisplayLayer 没有这个就不会推进播放
    private var controlTimebase: CMTimebase?

    /// 最近一帧的 PTS，保证严格单调递增
    private var lastPTS: CMTime = .invalid

    /// 用户是否主动要求悬浮（用于区分主动关闭与系统收起）
    private var wantActive = false

    // MARK: - 初始化

    private override init() {
        super.init()
        isSupported = AVPictureInPictureController.isPictureInPictureSupported()
        configureDisplayLayer()
        registerNotifications()
        updateDiagnostics()
    }

    private func configureDisplayLayer() {
        displayLayer.videoGravity = .resizeAspect
        displayLayer.isOpaque = true
        displayLayer.backgroundColor = UIColor.black.cgColor
        displayLayer.preventsDisplaySleepDuringVideoPlayback = false

        var tb: CMTimebase?
        let status = CMTimebaseCreateWithSourceClock(
            allocator: kCFAllocatorDefault,
            sourceClock: CMClockGetHostTimeClock(),
            timebaseOut: &tb
        )
        if status == noErr, let timebase = tb {
            _ = CMTimebaseSetTime(timebase, time: CMClockGetTime(CMClockGetHostTimeClock()))
            _ = CMTimebaseSetRate(timebase, rate: 1.0)
            displayLayer.controlTimebase = timebase
            controlTimebase = timebase
        }
    }

    private func registerNotifications() {
        // 用原始字符串最保险，不同 SDK 的 Swift 导入名不一致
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

    func attachHostLayer(to view: UIView) {
        guard hostView !== view else {
            displayLayer.frame = view.bounds
            return
        }
        hostView = view
        displayLayer.frame = view.bounds
        displayLayer.removeFromSuperlayer()
        view.layer.addSublayer(displayLayer)
        updateDiagnostics()
    }

    func syncHostLayerFrame() {
        guard let host = hostView else { return }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        displayLayer.frame = host.bounds
        CATransaction.commit()
    }

    // MARK: - 开启 / 关闭

    func start() {
        wantActive = true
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

        // 先喂一帧：layer 从未渲染过内容时系统不会允许启动画中画
        let snap = MetricsStore.shared.snapshot
        latestSnapshot = snap
        renderFrame(snap, force: true)

        if pipController == nil {
            let source = AVPictureInPictureController.ContentSource(
                sampleBufferDisplayLayer: displayLayer,
                playbackDelegate: self
            )
            let controller = AVPictureInPictureController(contentSource: source)
            controller.delegate = self
            controller.canStartPictureInPictureAutomaticallyFromInline = true
            pipController = controller

            // KVO：系统准备好内容源时会把 possible 翻成 true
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

        startRendering()
        updateDiagnostics()
        startPipIfReady()

        // 3 秒超时提示：把诊断状态一起给出来，方便定位卡在哪一步
        DispatchQueue.main.asyncAfter(deadline: .now() + 3.0) { [weak self] in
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

    func stop() {
        wantActive = false
        possibleObservation?.invalidate()
        possibleObservation = nil
        pipController?.stopPictureInPicture()
        stopRendering()
        stopSilentAudio()
        deactivateAudioSession()
        isActive = false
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

    /// -60 dBFS / 20Hz 正弦波，人耳听不见，但采样值非 0，
    /// 能让系统认为有真实音频在播，从而不降级后台 audio 会话。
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
        // ★ 不能用 CADisplayLink：它绑定屏幕刷新，进后台立刻停摆，
        //   小窗不再收到新帧，几秒后被系统判定"播放结束"而关闭。
        //   DispatchSourceTimer 跑在 .main，配合后台 audio 模式可持续触发。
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
                self.renderFrame(MetricsStore.shared.snapshot, force: false)
                // 万一系统把小窗收了但用户仍开着开关，尝试重新拉起
                if self.wantActive, let c = self.pipController,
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

    // MARK: - 画面渲染

    private func renderFrame(_ snap: MetricsSnapshot, force: Bool) {
        latestSnapshot = snap
        syncHostLayerFrame()

        let size = CGSize(width: 600, height: 400)
        guard let image = FloatingRenderer.render(snapshot: snap, size: size) else { return }
        guard let buffer = Self.pixelBuffer(from: image, size: size) else { return }

        // ★ 关键修复：PTS 必须与 controlTimebase 处于同一时间基。
        //   controlTimebase 基于 host clock（开机至今的秒数），
        //   旧代码用 frameCount/4（0.25 秒起）导致所有帧被判定为过期而丢弃。
        let nowPTS = controlTimebase.map { CMTimebaseGetTime($0) }
            ?? CMClockGetTime(CMClockGetHostTimeClock())
        let pts: CMTime
        if lastPTS.isValid && nowPTS <= lastPTS {
            pts = CMTimeAdd(lastPTS, CMTime(value: 1, timescale: 240))
        } else {
            pts = nowPTS
        }
        lastPTS = pts

        let duration = CMTime(value: 1, timescale: 4)  // 4 fps，与 0.5s 喂帧留足余量
        guard let sample = Self.sampleBuffer(from: buffer, presentationTime: pts, duration: duration) else { return }

        if displayLayer.status == .failed {
            displayLayer.flush()
            if let tb = controlTimebase {
                displayLayer.controlTimebase = tb
            }
        }
        displayLayer.enqueue(sample)
    }

    private static func pixelBuffer(from image: UIImage, size: CGSize) -> CVPixelBuffer? {
        let attrs: [CFString: Any] = [
            kCVPixelBufferCGImageCompatibilityKey: true,
            kCVPixelBufferCGBitmapContextCompatibilityKey: true,
            kCVPixelBufferIOSurfacePropertiesKey: [:] as CFDictionary
        ]
        var pb: CVPixelBuffer?
        let status = CVPixelBufferCreate(
            kCFAllocatorDefault,
            Int(size.width),
            Int(size.height),
            kCVPixelFormatType_32BGRA,
            attrs as CFDictionary,
            &pb
        )
        guard status == kCVReturnSuccess, let buffer = pb else { return nil }

        CVPixelBufferLockBaseAddress(buffer, [])
        defer { CVPixelBufferUnlockBaseAddress(buffer, []) }

        guard let ctx = CGContext(
            data: CVPixelBufferGetBaseAddress(buffer),
            width: Int(size.width),
            height: Int(size.height),
            bitsPerComponent: 8,
            bytesPerRow: CVPixelBufferGetBytesPerRow(buffer),
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue
        ) else { return nil }

        ctx.setFillColor(UIColor.black.cgColor)
        ctx.fill(CGRect(origin: .zero, size: size))

        guard let cg = image.cgImage else { return nil }
        ctx.draw(cg, in: CGRect(origin: .zero, size: size))
        return buffer
    }

    private static func sampleBuffer(
        from pixelBuffer: CVPixelBuffer,
        presentationTime: CMTime,
        duration: CMTime
    ) -> CMSampleBuffer? {
        var formatDesc: CMFormatDescription?
        CMVideoFormatDescriptionCreateForImageBuffer(
            allocator: kCFAllocatorDefault,
            imageBuffer: pixelBuffer,
            formatDescriptionOut: &formatDesc
        )
        guard let format = formatDesc else { return nil }

        var timing = CMSampleTimingInfo(
            duration: duration,
            presentationTimeStamp: presentationTime,
            decodeTimeStamp: .invalid
        )
        var sample: CMSampleBuffer?
        CMSampleBufferCreateReadyWithImageBuffer(
            allocator: kCFAllocatorDefault,
            imageBuffer: pixelBuffer,
            formatDescription: format,
            sampleTiming: &timing,
            sampleBufferOut: &sample
        )
        return sample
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
        diagnostics = "可能启动:\(possible ? "是" : "否") · 帧:\(lastPTS.isValid ? "已喂" : "无") · 宿主:\(hostDesc) · 音频:\(audioActive)"
    }

    // MARK: - 通知（nonisolated，避免 Swift 6 actor 隔离导致回调失效）

    @objc private nonisolated func handlePipStart() {
        Task { @MainActor in
            self.isActive = true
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
        }
    }
}

// MARK: - 代理（全部 nonisolated，符合 ObjC 非隔离协议）

extension FloatingWindowController: AVPictureInPictureControllerDelegate {

    nonisolated func pictureInPictureControllerWillStartPictureInPicture(_ controller: AVPictureInPictureController) {
        Task { @MainActor in
            self.isActive = true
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
        Task { @MainActor in
            self.isActive = false
            self.lastError = "启动悬浮窗失败：\(error.localizedDescription)"
            self.updateDiagnostics()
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

extension FloatingWindowController: AVPictureInPictureSampleBufferPlaybackDelegate {

    nonisolated func pictureInPictureController(
        _ pictureInPictureController: AVPictureInPictureController,
        setPlaying playing: Bool
    ) {}

    nonisolated func pictureInPictureControllerTimeRangeForPlayback(
        _ pictureInPictureController: AVPictureInPictureController
    ) -> CMTimeRange {
        CMTimeRange(start: .negativeInfinity, duration: .positiveInfinity)
    }

    nonisolated func pictureInPictureControllerIsPlaybackPaused(
        _ pictureInPictureController: AVPictureInPictureController
    ) -> Bool {
        false
    }

    nonisolated func pictureInPictureController(
        _ pictureInPictureController: AVPictureInPictureController,
        didTransitionToRenderSize newRenderSize: CMVideoDimensions
    ) {}

    nonisolated func pictureInPictureController(
        _ pictureInPictureController: AVPictureInPictureController,
        skipByInterval skipInterval: CMTime,
        completion completionHandler: @escaping () -> Void
    ) {
        completionHandler()
    }
}
