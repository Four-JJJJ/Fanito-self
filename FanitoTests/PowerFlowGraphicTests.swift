import AppKit
import XCTest
@testable import Fanito

@MainActor
final class PowerFlowGraphicTests: XCTestCase {
    /// 参考值来自原型里同一套积分；物理上也说得通：正后方的爱因斯坦环比弱场近似 √(4·30) ≈ 10.95 M 稍大，次像紧贴阴影外
    func testLensMatchesPrototypeAndPhysics() {
        let lens = BlackHoleLens.shared
        XCTAssertEqual(BlackHoleLens.shadowRadius, 5.196, accuracy: 0.001)
        XCTAssertEqual(lens.impact(phi: 0.01, radius: 10), 0.1065, accuracy: 0.01)
        XCTAssertEqual(lens.impact(phi: .pi / 2, radius: 10), 10.9561, accuracy: 0.02)
        XCTAssertEqual(lens.impact(phi: .pi, radius: 10), 7.8884, accuracy: 0.02)
        XCTAssertEqual(lens.impact(phi: .pi, radius: 30), 12.4857, accuracy: 0.02)
        let secondary = lens.impact(phi: 1.5 * .pi, radius: 10)
        XCTAssertEqual(secondary, 5.6662, accuracy: 0.02)
        XCTAssertGreaterThan(secondary, BlackHoleLens.shadowRadius)
        XCTAssertEqual(lens.impact(phi: 2 * .pi - 0.01, radius: 20), 5.3186, accuracy: 0.02)
    }

    func testFarSideOfTheDiskIsLiftedAboveTheShadow() {
        let lens = BlackHoleLens.shared
        let ci = 0.17
        let si = (1 - ci * ci).squareRoot()
        // 盘的正后方本该被黑洞挡住，光线弯过来后出现在阴影上方
        XCTAssertGreaterThan(lens.image(radius: 10, azimuth: .pi / 2, cos: ci, sin: si).y, BlackHoleLens.shadowRadius)
        // 正前方在中心稍下，挡在阴影前面
        let near = lens.image(radius: 10, azimuth: -.pi / 2, cos: ci, sin: si)
        XCTAssertLessThan(near.y, 0)
        XCTAssertLessThan(hypot(near.x, near.y), BlackHoleLens.shadowRadius)
        // 次像从下方绕过来，在阴影下面
        XCTAssertLessThan(lens.image(radius: 10, azimuth: .pi / 2, cos: ci, sin: si, secondary: true).y, -BlackHoleLens.shadowRadius)
    }

    func testAnimatesOnlyWhileOpenAndInAWindow() throws {
        let window = NSWindow(contentRect: NSRect(x: -30000, y: 0, width: 192, height: 68), styleMask: .borderless,
                              backing: .buffered, defer: false)
        let graphic = PowerFlowGraphic(frame: PowerFlowGraphic.frameInBlock)
        try XCTUnwrap(window.contentView).addSubview(graphic)
        let tip = ChartTooltipView(frame: .zero)
        let power = Self.charging
        graphic.update(power: power, cursor: nil, active: true, tip: tip)
        XCTAssertEqual(graphic.isAnimating, !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion)
        graphic.update(power: power, cursor: nil, active: false, tip: tip)
        XCTAssertFalse(graphic.isAnimating)
        graphic.update(power: power, cursor: nil, active: true, tip: tip)
        // 显示链接强引用视图，离开窗口必须停掉
        graphic.removeFromSuperview()
        XCTAssertFalse(graphic.isAnimating)
    }

    func testDrawsEveryPowerStateInBothAppearances() throws {
        let graphic = PowerFlowGraphic(frame: PowerFlowGraphic.frameInBlock)
        let tip = ChartTooltipView(frame: .zero)
        let states = [Self.charging, Self.onBattery, Self.boosting, Self.nearlyEmpty, Self.desktop]
        for name in [NSAppearance.Name.darkAqua, .aqua] {
            graphic.appearance = NSAppearance(named: name)
            for power in states {
                for cursor in [nil, CGPoint(x: 150, y: 6), CGPoint(x: 40, y: 40)] {
                    graphic.update(power: power, cursor: cursor, active: false, tip: tip)
                    graphic.updateLayer()
                    let contents = try XCTUnwrap(graphic.layer?.contents)
                    let bitmap = NSBitmapImageRep(cgImage: contents as! CGImage)
                    // 画布上下各比视图多出 10 pt
                    let scale = CGFloat(bitmap.pixelsWide) / graphic.bounds.width
                    XCTAssertEqual(CGFloat(bitmap.pixelsHigh) / scale, graphic.bounds.height + 20, accuracy: 0.5)
                    // 阴影上半部（区块 93, 41）是暗的；盘面和流画出了足够多的像素
                    let shadow = try XCTUnwrap(bitmap.colorAt(x: Int(93 * scale), y: Int((41 - 24 + 10) * scale)))
                    XCTAssertLessThan(shadow.brightnessComponent, 0.3)
                    XCTAssertGreaterThan(shadow.alphaComponent, 0.8)
                    var painted = 0
                    for x in stride(from: 0, to: bitmap.pixelsWide, by: 2) {
                        for y in stride(from: 0, to: bitmap.pixelsHigh, by: 2) where (bitmap.colorAt(x: x, y: y)?.alphaComponent ?? 0) > 0.1 {
                            painted += 1
                        }
                    }
                    XCTAssertGreaterThan(painted, 300)
                }
            }
        }
        graphic.update(power: Self.charging, cursor: nil, active: false, tip: tip)
        let texts = graphic.subviews.compactMap { ($0 as? NumericLabel)?.stringValue }
        XCTAssertEqual(texts, ["48 W", "18 W", "+30 W"])
    }

    /// 适配器功率是单独一项遥测，可能读不到；接着电充电时不能因此丢掉适配器那条吸积流
    func testAdapterStreamStaysWhenAdapterWattsAreUnknown() throws {
        let tip = ChartTooltipView(frame: .zero)
        func paintedNearPlug(_ power: PowerUsage) throws -> Int {
            let graphic = PowerFlowGraphic(frame: PowerFlowGraphic.frameInBlock)
            graphic.appearance = NSAppearance(named: .darkAqua)
            graphic.update(power: power, cursor: nil, active: false, tip: tip)
            graphic.updateLayer()
            let bitmap = NSBitmapImageRep(cgImage: try XCTUnwrap(graphic.layer?.contents) as! CGImage)
            let scale = CGFloat(bitmap.pixelsWide) / graphic.bounds.width
            // 插头右边、盘外沿以外的一块（区块 x 32…50，y 33…46），只有吸积流会经过
            var painted = 0
            for x in stride(from: Int(32 * scale), to: Int(50 * scale), by: 1) {
                for y in stride(from: Int((33 - 24 + 10) * scale), to: Int((46 - 24 + 10) * scale), by: 1)
                    where (bitmap.colorAt(x: x, y: y)?.alphaComponent ?? 0) > 0.1 {
                    painted += 1
                }
            }
            return painted
        }
        let unknown = PowerUsage(batteryPercent: 62, isCharging: true, isExternalPowerConnected: true,
                                 voltageVolts: 12, currentAmps: 2.5, systemLoadWatts: 18, adapterInputWatts: nil)
        XCTAssertGreaterThan(try paintedNearPlug(Self.charging), 20)
        XCTAssertGreaterThan(try paintedNearPlug(unknown), 20)
        XCTAssertEqual(try paintedNearPlug(Self.onBattery), 0)
    }

    private static let charging = PowerUsage(batteryPercent: 62, isCharging: true, isExternalPowerConnected: true,
                                             voltageVolts: 12, currentAmps: 2.5, systemLoadWatts: 18, adapterInputWatts: 48)
    private static let onBattery = PowerUsage(batteryPercent: 54, voltageVolts: 12, currentAmps: -0.75, systemLoadWatts: 9)
    private static let boosting = PowerUsage(batteryPercent: 71, isExternalPowerConnected: true, voltageVolts: 12, currentAmps: -2.2,
                                             systemLoadWatts: 92, adapterInputWatts: 66)
    private static let nearlyEmpty = PowerUsage(batteryPercent: 1, voltageVolts: 11, currentAmps: -0.3, systemLoadWatts: 3)
    private static let desktop = PowerUsage(isExternalPowerConnected: true, systemLoadWatts: 38)
}
