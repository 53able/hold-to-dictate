import AppKit
import XCTest
import DictationCore
@testable import VoiceInputCore

@MainActor
final class StatusIconTests: XCTestCase {
    private let allIcons: [StatusIcon] = [.idle, .recording, .processing]
    private let scale = 8

    private func makeRep(width: Int, height: Int) -> NSBitmapImageRep {
        let rep = NSBitmapImageRep(
            bitmapDataPlanes: nil, pixelsWide: width, pixelsHigh: height,
            bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
            colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
        return rep
    }

    /// Draws with `body` into a transparent bitmap.
    private func render(_ rep: NSBitmapImageRep, _ body: () -> Void) {
        NSGraphicsContext.saveGraphicsState()
        defer { NSGraphicsContext.restoreGraphicsState() }
        NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
        NSColor.clear.set()
        NSRect(x: 0, y: 0, width: rep.pixelsWide, height: rep.pixelsHigh).fill(using: .copy)
        body()
    }

    private func renderImage(_ icon: StatusIcon) -> NSBitmapImageRep {
        let image = statusImage(for: icon, accessibilityDescription: "test")
        let rep = makeRep(width: 22, height: 18)
        render(rep) { image.draw(in: NSRect(x: 0, y: 0, width: 22, height: 18)) }
        return rep
    }

    private func renderScaled(_ icon: StatusIcon) -> NSBitmapImageRep {
        let rep = makeRep(width: 22 * scale, height: 18 * scale)
        render(rep) {
            let t = NSAffineTransform()
            t.scale(by: CGFloat(scale))
            t.concat()
            drawStatusIcon(icon, in: NSRect(x: 0, y: 0, width: 22, height: 18))
        }
        return rep
    }

    private func opaqueMask(_ rep: NSBitmapImageRep) -> [Bool] {
        var mask: [Bool] = []
        for y in 0..<rep.pixelsHigh {
            for x in 0..<rep.pixelsWide {
                let a = rep.colorAt(x: x, y: y)?.alphaComponent ?? 0
                mask.append(a > 127.0 / 255.0)
            }
        }
        return mask
    }

    private func dump(_ rep: NSBitmapImageRep, icon: StatusIcon) {
        guard let dir = ProcessInfo.processInfo.environment["STATUS_ICON_DUMP_DIR"] else { return }
        let url = URL(fileURLWithPath: dir, isDirectory: true)
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        for (label, bg) in [("light", NSColor.white), ("dark", NSColor(white: 0.15, alpha: 1))] {
            let out = makeRep(width: rep.pixelsWide, height: rep.pixelsHigh)
            render(out) {
                bg.set()
                NSRect(x: 0, y: 0, width: out.pixelsWide, height: out.pixelsHigh).fill()
                let fg = label == "light" ? NSColor.black : NSColor.white
                // Re-tint the template icons (alpha of rep as mask); recording is drawn in its own red.
                let tinted = NSImage(size: NSSize(width: rep.pixelsWide, height: rep.pixelsHigh))
                tinted.addRepresentation(rep)
                tinted.lockFocus()
                if icon != .recording {
                    fg.set()
                    NSRect(x: 0, y: 0, width: rep.pixelsWide, height: rep.pixelsHigh).fill(using: .sourceAtop)
                }
                tinted.unlockFocus()
                tinted.draw(in: NSRect(x: 0, y: 0, width: out.pixelsWide, height: out.pixelsHigh))
            }
            if let png = out.representation(using: .png, properties: [:]) {
                try? png.write(to: url.appendingPathComponent("\(icon)-\(label).png"))
            }
        }
    }

    // MARK: criterion 1

    func testStatusImageSizeIs22x18ForAllStates() {
        for icon in allIcons {
            XCTAssertEqual(statusImage(for: icon, accessibilityDescription: "x").size, NSSize(width: 22, height: 18), "\(icon)")
        }
    }

    func testStatusImageIsTemplateExceptRecording() {
        for icon in allIcons {
            XCTAssertEqual(statusImage(for: icon, accessibilityDescription: "x").isTemplate, icon != .recording, "\(icon)")
        }
    }

    func testRecordingImageHasOnlyRedVisiblePixels() {
        let rep = renderImage(.recording)
        var visible = 0
        for y in 0..<rep.pixelsHigh {
            for x in 0..<rep.pixelsWide {
                guard let c = rep.colorAt(x: x, y: y)?.usingColorSpace(.deviceRGB), c.alphaComponent > 0 else { continue }
                visible += 1
                XCTAssertGreaterThan(c.redComponent, c.greenComponent + 0.3, "(\(x),\(y))")
                XCTAssertGreaterThan(c.redComponent, c.blueComponent + 0.3, "(\(x),\(y))")
            }
        }
        XCTAssertGreaterThan(visible, 0)
    }

    func testStatusImageHasNoNonBlackVisiblePixels() {
        for icon in allIcons where icon != .recording {
            let rep = renderImage(icon)
            var visible = 0
            for y in 0..<rep.pixelsHigh {
                for x in 0..<rep.pixelsWide {
                    guard let c = rep.colorAt(x: x, y: y)?.usingColorSpace(.deviceRGB), c.alphaComponent > 0 else { continue }
                    visible += 1
                    XCTAssertLessThan(max(c.redComponent, c.greenComponent, c.blueComponent), 0.02, "\(icon) (\(x),\(y))")
                }
            }
            XCTAssertGreaterThan(visible, 0, "\(icon) draws nothing")
        }
    }

    func testStatusImageCarriesAccessibilityDescription() {
        XCTAssertEqual(statusImage(for: .idle, accessibilityDescription: "状態: 待機中").accessibilityDescription, "状態: 待機中")
    }

    // MARK: criterion 2

    func testEveryPairOfStatesDiffersByAtLeast20PercentOfUnion() {
        let masks = Dictionary(uniqueKeysWithValues: allIcons.map { icon -> (StatusIcon, [Bool]) in
            let rep = renderScaled(icon)
            dump(rep, icon: icon)
            return (icon, opaqueMask(rep))
        })
        let pairs: [(StatusIcon, StatusIcon)] = [(.idle, .recording), (.idle, .processing), (.recording, .processing)]
        for (a, b) in pairs {
            let ma = masks[a]!, mb = masks[b]!
            XCTAssertEqual(ma.count, mb.count)
            var diff = 0, union = 0
            for i in 0..<ma.count {
                if ma[i] || mb[i] { union += 1 }
                if ma[i] != mb[i] { diff += 1 }
            }
            XCTAssertGreaterThan(union, 0)
            let ratio = Double(diff) / Double(max(union, 1))
            print("STATUS_ICON_DIFF \(a)/\(b): \(String(format: "%.1f", ratio * 100))%")
            XCTAssertGreaterThanOrEqual(ratio, 0.20, "\(a)/\(b)")
        }
    }

    // MARK: criterion 3

    private func readyStatus() -> AppStatus {
        var s = AppStatus()
        _ = s.modelLoadStarted()
        s.modelLoadSucceeded()
        s.hotkeyStarted()
        return s
    }

    func testPresentReturnsIdleIconWhenIdle() {
        XCTAssertEqual(StatusPresenter.present(state: .idle, status: readyStatus()).icon, .idle)
    }

    func testPresentReturnsIdleIconWhenIdleAndModelNotReady() {
        XCTAssertEqual(StatusPresenter.present(state: .idle, status: AppStatus()).icon, .idle)
    }

    func testPresentReturnsRecordingIconWhenRecording() {
        XCTAssertEqual(StatusPresenter.present(state: .recording, status: readyStatus()).icon, .recording)
    }

    func testPresentReturnsProcessingIconWhenProcessing() {
        XCTAssertEqual(StatusPresenter.present(state: .processing, status: readyStatus()).icon, .processing)
    }
}
