import UIKit

/// 把指标画成一张紧凑 2:1 位图，供极小画中画小窗喂帧。
///
/// 用 UIGraphicsImageRenderer 而不是手写 CoreGraphics。
/// 注意：这里刻意不依赖任何 SwiftUI，因为画中画需要确定性尺寸的位图。
/// v1.4：改为 2:1 极小布局（四格：下行 / 上行 / CPU / 内存），
/// 并支持 opacity 内容浓度调节——系统 PiP 窗口不能真正透视，
/// 因此用「整幅画面与黑色混合」实现视觉淡出。
enum FloatingRenderer {

    static func render(snapshot: MetricsSnapshot, size: CGSize, opacity: Double = 1.0) -> UIImage? {
        let renderer = UIGraphicsImageRenderer(size: size, format: {
            let f = UIGraphicsImageRendererFormat.default()
            f.scale = 1
            f.opaque = true      // PiP 上不出现透明边
            return f
        }())

        return renderer.image { ctx in
            let cg = ctx.cgContext
            draw(cg: cg, snapshot: snapshot, size: size)

            // 内容浓度：0.15 ~ 1.0，叠黑色遮罩让小窗整体变淡
            let clamped = min(max(opacity, 0.05), 1.0)
            if clamped < 0.999 {
                cg.setFillColor(UIColor.black.withAlphaComponent(1.0 - clamped).cgColor)
                cg.fill(CGRect(x: 0, y: 0, width: size.width, height: size.height))
            }
        }
    }

    // MARK: - 配色

    private static let bgColor = UIColor(red: 0.05, green: 0.05, blue: 0.07, alpha: 1)
    private static let cardColor = UIColor(red: 0.11, green: 0.11, blue: 0.14, alpha: 1)
    private static let textPrimary = UIColor.white
    private static let textSecondary = UIColor(white: 0.62, alpha: 1)

    private static let cpuColor = UIColor(red: 0.42, green: 0.55, blue: 1.0, alpha: 1)
    private static let memColor = UIColor(red: 0.31, green: 0.85, blue: 0.55, alpha: 1)
    private static let netColor = UIColor(red: 1.0, green: 0.66, blue: 0.26, alpha: 1)

    // MARK: - 2:1 紧凑绘制

    private static func draw(cg: CGContext, snapshot snap: MetricsSnapshot, size: CGSize) {
        let W = size.width
        let H = size.height

        cg.setFillColor(bgColor.cgColor)
        cg.fill(CGRect(x: 0, y: 0, width: W, height: H))

        let pad: CGFloat = 18
        let gap: CGFloat = 14
        let cellW = (W - pad * 2 - gap) / 2
        let cellH = (H - pad * 2 - gap) / 2

        drawCell(cg: cg, rect: CGRect(x: pad, y: pad, width: cellW, height: cellH))
        drawCell(cg: cg, rect: CGRect(x: pad + cellW + gap, y: pad, width: cellW, height: cellH))
        drawCell(cg: cg, rect: CGRect(x: pad, y: pad + cellH + gap, width: cellW, height: cellH))
        drawCell(cg: cg, rect: CGRect(x: pad + cellW + gap, y: pad + cellH + gap, width: cellW, height: cellH))

        // 上排：下行 / 上行
        drawNetCell(cg: cg,
                    rect: CGRect(x: pad, y: pad, width: cellW, height: cellH),
                    label: "↓ 下行",
                    value: Fmt.speed(snap.downloadSpeed))
        drawNetCell(cg: cg,
                    rect: CGRect(x: pad + cellW + gap, y: pad, width: cellW, height: cellH),
                    label: "↑ 上行",
                    value: Fmt.speed(snap.uploadSpeed))

        // 下排：CPU / 内存
        let cpuText = snap.cpuUsage.map { Fmt.percent($0) } ?? "—"
        drawStatCell(cg: cg,
                     rect: CGRect(x: pad, y: pad + cellH + gap, width: cellW, height: cellH),
                     label: "CPU",
                     value: cpuText,
                     color: cpuColor)
        drawStatCell(cg: cg,
                     rect: CGRect(x: pad + cellW + gap, y: pad + cellH + gap, width: cellW, height: cellH),
                     label: "内存",
                     value: Fmt.percent(snap.memoryUsage),
                     color: memColor)
    }

    private static func drawCell(cg: CGContext, rect: CGRect) {
        let path = UIBezierPath(roundedRect: rect, cornerRadius: 18)
        cg.setFillColor(cardColor.cgColor)
        cg.addPath(path.cgPath)
        cg.fillPath()
    }

    private static func drawNetCell(cg: CGContext, rect: CGRect, label: String, value: String) {
        let inner = rect.insetBy(dx: 20, dy: 12)
        drawLabel(label, color: netColor, at: CGPoint(x: inner.minX, y: inner.minY), size: 26)
        drawBigNumber(value, color: textPrimary, topLeft: CGPoint(x: inner.minX, y: inner.minY + 34), fontSize: 58)
    }

    private static func drawStatCell(cg: CGContext, rect: CGRect, label: String, value: String, color: UIColor) {
        let inner = rect.insetBy(dx: 20, dy: 12)
        drawLabel(label, color: color, at: CGPoint(x: inner.minX, y: inner.minY), size: 26)
        drawBigNumber(value, color: color, topLeft: CGPoint(x: inner.minX, y: inner.minY + 34), fontSize: 58)
    }

    // MARK: - 基础绘制工具

    private static func drawLabel(_ text: String, color: UIColor, at point: CGPoint, size: CGFloat) {
        let attrs: [NSAttributedString.Key: Any] = [
            .font: UIFont.systemFont(ofSize: size, weight: .semibold),
            .foregroundColor: color
        ]
        NSAttributedString(string: text, attributes: attrs).draw(at: point)
    }

    private static func drawBigNumber(_ text: String, color: UIColor, topLeft: CGPoint, fontSize: CGFloat) {
        let attrs: [NSAttributedString.Key: Any] = [
            .font: UIFont.monospacedDigitSystemFont(ofSize: fontSize, weight: .bold),
            .foregroundColor: color
        ]
        let str = NSAttributedString(string: text, attributes: attrs)
        // 自适应宽度，避免 "10.2 MB/s" 溢出小格
        let maxW = fontSize * 5.2
        if str.size().width > maxW {
            let scale = maxW / str.size().width
            let smaller = UIFont.monospacedDigitSystemFont(ofSize: fontSize * scale, weight: .bold)
            NSAttributedString(string: text, attributes: [
                .font: smaller, .foregroundColor: color
            ]).draw(at: topLeft)
        } else {
            str.draw(at: topLeft)
        }
    }
}
