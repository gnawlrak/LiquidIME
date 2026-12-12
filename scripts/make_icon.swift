import AppKit
import Foundation

// 液态玻璃水滴图标:同一套矢量绘制,输出 PNG 位图页(只喂 AppIcon.icns)与 icon.pdf(菜单/切换 HUD 用)。
// 菜单/切换 HUD 图标必须是 16pt 单页矢量 PDF(WeType/Squirrel 同款结构):HUD 对 icns/tiff 多表示的
// 尺寸处理不可靠(大像素页曾被直接当点数渲染成巨无霸),PDF 是本机实测正常的唯一结构。

private func dropletPath(in size: CGFloat, centerY: CGFloat, radius: CGFloat, tipY: CGFloat) -> NSBezierPath {
    let cx = size / 2
    let drop = NSBezierPath()
    drop.move(to: NSPoint(x: cx, y: tipY))
    drop.curve(to: NSPoint(x: cx - radius, y: centerY),
               controlPoint1: NSPoint(x: cx - radius * 0.55, y: centerY + (tipY - centerY) * 0.55),
               controlPoint2: NSPoint(x: cx - radius, y: centerY + radius * 1.1))
    drop.appendArc(withCenter: NSPoint(x: cx, y: centerY), radius: radius,
                   startAngle: 180, endAngle: 0, clockwise: false)
    drop.curve(to: NSPoint(x: cx, y: tipY),
               controlPoint1: NSPoint(x: cx + radius, y: centerY + radius * 1.1),
               controlPoint2: NSPoint(x: cx + radius * 0.55, y: centerY + (tipY - centerY) * 0.55))
    drop.close()
    return drop
}

/// App/Dock 图标：蓝色渐变圆 + 白色水滴。
func drawAppIcon(in size: CGFloat) {
    let inset = size * 0.05
    let circle = NSBezierPath(ovalIn: NSRect(x: inset, y: inset,
                                             width: size - inset * 2,
                                             height: size - inset * 2))
    NSGraphicsContext.saveGraphicsState()
    circle.addClip()
    NSGradient(colors: [
        NSColor(srgbRed: 0.42, green: 0.85, blue: 1.0, alpha: 1),
        NSColor(srgbRed: 0.0, green: 0.53, blue: 1.0, alpha: 1)
    ])?.draw(from: NSPoint(x: size * 0.5, y: size),
             to: NSPoint(x: size * 0.5, y: 0), options: [])
    NSGraphicsContext.restoreGraphicsState()

    circle.lineWidth = max(0.5, size * 0.035)
    NSColor.white.withAlphaComponent(0.35).setStroke()
    circle.stroke()

    NSColor.white.setFill()
    dropletPath(in: size, centerY: size * 0.40, radius: size * 0.16, tipY: size * 0.76).fill()
}

/// 菜单栏/切换 HUD 图标：透明底 + 纯文字“中”（模板渲染时自动跟随菜单栏明暗）。
func drawMenuGlyph(in size: CGFloat) {
    let font = NSFont.systemFont(ofSize: size * 0.84, weight: .medium)
    let text = NSAttributedString(
        string: "中",
        attributes: [.font: font, .foregroundColor: NSColor.black])
    let bounds = text.boundingRect(
        with: NSSize(width: size, height: size),
        options: [.usesLineFragmentOrigin, .usesFontLeading])
    let origin = NSPoint(
        x: (size - bounds.width) / 2 - bounds.minX,
        y: (size - bounds.height) / 2 - bounds.minY)
    text.draw(at: origin)
}

func pngIcon(size: CGFloat) -> Data {
    let px = Int(size)
    guard let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: px, pixelsHigh: px,
                                     bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true,
                                     isPlanar: false, colorSpaceName: .deviceRGB,
                                     bytesPerRow: 0, bitsPerPixel: 0) else {
        fatalError("bitmap create failed")
    }
    rep.size = NSSize(width: px, height: px)
    NSGraphicsContext.saveGraphicsState()
    NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
    NSColor.clear.setFill()
    NSRect(x: 0, y: 0, width: size, height: size).fill()
    drawAppIcon(in: size)
    NSGraphicsContext.restoreGraphicsState()
    guard let png = rep.representation(using: .png, properties: [:]) else {
        fatalError("icon encode failed")
    }
    return png
}

func pdfIcon(pagePt: CGFloat, draw: (CGFloat) -> Void) -> Data {
    let data = NSMutableData()
    guard let consumer = CGDataConsumer(data: data as CFMutableData) else {
        fatalError("pdf consumer failed")
    }
    var mediaBox = CGRect(x: 0, y: 0, width: pagePt, height: pagePt)
    guard let cg = CGContext(consumer: consumer, mediaBox: &mediaBox, nil) else {
        fatalError("pdf context failed")
    }
    cg.beginPDFPage(nil)
    NSGraphicsContext.saveGraphicsState()
    NSGraphicsContext.current = NSGraphicsContext(cgContext: cg, flipped: false)
    draw(pagePt)
    NSGraphicsContext.restoreGraphicsState()
    cg.endPDFPage()
    cg.closePDF()
    return data as Data
}

let outDir = CommandLine.arguments.count > 1 ? CommandLine.arguments[1] : "build"
try? FileManager.default.createDirectory(atPath: outDir, withIntermediateDirectories: true)
// icns 页封顶 256px(WeType/Squirrel 同款,NSImage 自然尺寸 128pt);更大的页只会被 HUD 拿去放大
for s in [16, 32, 64, 128, 256] {
    try pngIcon(size: CGFloat(s)).write(to: URL(fileURLWithPath: "\(outDir)/icon_\(s).png"))
}
try pdfIcon(pagePt: 16, draw: drawAppIcon).write(to: URL(fileURLWithPath: "\(outDir)/icon.pdf"))
try pdfIcon(pagePt: 16, draw: drawMenuGlyph).write(to: URL(fileURLWithPath: "\(outDir)/menu_icon.pdf"))
print("icons + icon.pdf + menu_icon.pdf written to \(outDir)")
