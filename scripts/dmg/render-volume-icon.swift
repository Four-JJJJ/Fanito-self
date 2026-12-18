// 把满版的 App 图标裁成 macOS 标准圆角图标，生成 DMG 卷图标。
// App 图标是满版正方形，系统显示 App 时会自动裁圆角，但磁盘卷图标不会，直接用会是方块。
// 用法：swift render-volume-icon.swift <1024 图标原图> <输出.icns>

import AppKit
import QuartzCore

let arguments = CommandLine.arguments
// 支持 SVG 矢量或高分辨率位图；位图文件可能有多种尺寸，取最大一张避免小图放大发糊。
func loadSourceImage(at path: String) -> (CGImage, Bool)? {
    guard let image = NSImage(contentsOfFile: path) else { return nil }
    if let bitmap = image.representations
        .compactMap({ $0 as? NSBitmapImageRep })
        .max(by: { $0.pixelsWide < $1.pixelsWide }),
       let cgImage = bitmap.cgImage
    {
        let alreadyShaped = (bitmap.colorAt(x: 4, y: 4)?.alphaComponent ?? 1) < 0.05
        return (cgImage, alreadyShaped)
    }
    // 矢量源（如 SVG）直接按 1024x1024 栅格化，保留完整清晰度。
    let raster = NSBitmapImageRep(
        bitmapDataPlanes: nil, pixelsWide: 1024, pixelsHigh: 1024, bitsPerSample: 8,
        samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB,
        bytesPerRow: 0, bitsPerPixel: 0
    )!
    NSGraphicsContext.saveGraphicsState()
    NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: raster)
    NSGraphicsContext.current?.imageInterpolation = .high
    image.draw(in: NSRect(x: 0, y: 0, width: 1024, height: 1024))
    NSGraphicsContext.restoreGraphicsState()
    guard let cgImage = raster.cgImage else { return nil }
    let alreadyShaped = (raster.colorAt(x: 4, y: 4)?.alphaComponent ?? 1) < 0.05
    return (cgImage, alreadyShaped)
}

guard arguments.count == 3, let (source, alreadyShaped) = loadSourceImage(at: arguments[1]) else {
    FileHandle.standardError.write("Usage: swift render-volume-icon.swift <icon image or svg> <output.icns>\n".data(using: .utf8)!)
    exit(1)
}
let output = URL(fileURLWithPath: arguments[2])

// 按 Apple 图标模板：1024 画布里图标本体 824，圆角 185，四周留出投影的位置。
func render(size: Int) -> Data {
    let scale = CGFloat(size) / 1024
    let bitmap = NSBitmapImageRep(
        bitmapDataPlanes: nil, pixelsWide: size, pixelsHigh: size, bitsPerSample: 8,
        samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB,
        bytesPerRow: 0, bitsPerPixel: 0
    )!
    NSGraphicsContext.saveGraphicsState()
    NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: bitmap)
    let context = NSGraphicsContext.current!.cgContext
    context.interpolationQuality = .high
    if alreadyShaped {
        context.draw(source, in: CGRect(x: 0, y: 0, width: size, height: size))
        NSGraphicsContext.restoreGraphicsState()
        return bitmap.representation(using: .png, properties: [:])!
    }

    let body = CGRect(x: 100 * scale, y: 100 * scale, width: 824 * scale, height: 824 * scale)
    let icon = CALayer()
    icon.bounds = CGRect(origin: .zero, size: body.size)
    icon.cornerCurve = .continuous
    icon.cornerRadius = 185 * scale
    icon.masksToBounds = true
    icon.backgroundColor = NSColor.white.cgColor
    icon.contents = source

    context.saveGState()
    context.setShadow(offset: CGSize(width: 0, height: -10 * scale), blur: 28 * scale,
                      color: NSColor.black.withAlphaComponent(0.3).cgColor)
    context.translateBy(x: body.minX, y: body.minY)
    context.beginTransparencyLayer(auxiliaryInfo: nil)
    icon.render(in: context)
    context.endTransparencyLayer()
    context.restoreGState()

    NSGraphicsContext.restoreGraphicsState()
    return bitmap.representation(using: .png, properties: [:])!
}

let iconset = FileManager.default.temporaryDirectory
    .appendingPathComponent("volume-\(UUID().uuidString).iconset", isDirectory: true)
try FileManager.default.createDirectory(at: iconset, withIntermediateDirectories: true)
defer { try? FileManager.default.removeItem(at: iconset) }

// Finder 磁盘卷图标最大展示 128pt（256px@2x），最高输出到 256@2x（512px）即可保持 Retina 清晰度并大幅缩减体积。
for points in [16, 32, 128, 256] {
    try render(size: points).write(to: iconset.appendingPathComponent("icon_\(points)x\(points).png"))
    try render(size: points * 2).write(to: iconset.appendingPathComponent("icon_\(points)x\(points)@2x.png"))
}

let iconutil = Process()
iconutil.executableURL = URL(fileURLWithPath: "/usr/bin/iconutil")
iconutil.arguments = ["-c", "icns", iconset.path, "-o", output.path]
try iconutil.run()
iconutil.waitUntilExit()
exit(iconutil.terminationStatus)
