import CoreGraphics
import Foundation
import DeviceManagerCore
@testable import DeviceManagerUI
import Testing

@Suite struct ScreenCaptureTests {
    /// A white test screen.
    private func screen(width: Int, height: Int) -> CGImage {
        let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                                space: CGColorSpaceCreateDeviceRGB(),
                                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        context.setFillColor(CGColor(gray: 1, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        return context.makeImage()!
    }

    /// Alpha of the pixel at (x, y), counted from the image's top-left corner.
    private func alpha(_ image: CGImage, _ x: Int, _ y: Int) -> UInt8 {
        let data = image.dataProvider!.data! as Data
        return data[y * image.bytesPerRow + x * 4 + 3]
    }

    @Test func bezelFollowsTheHinge() throws {
        // The closed iPhone Duo: tight corners on the leading (hinge) side, round on the other.
        let shape = try #require(ScreenShape.from(corners: [24, 177, 177, 24], shortSide: 466))
        let framed = try #require(ScreenCapture.addBezel(to: screen(width: 466, height: 678), shape: shape))
        let last = framed.width - 5, bottom = framed.height - 5
        // The hinge side's outer corners are nearly square (filled 4 px in); the rounded side's are clear there.
        #expect(alpha(framed, 4, 4) == 255)
        #expect(alpha(framed, 4, bottom) == 255)
        #expect(alpha(framed, last, 1) == 0)
        #expect(alpha(framed, last, bottom) == 0)
    }

    @Test func evenScreensKeepEvenCorners() throws {
        let framed = try #require(ScreenCapture.addBezel(to: screen(width: 400, height: 800), shape: .uniform(0.1)))
        for (x, y) in [(1, 1), (framed.width - 2, 1), (1, framed.height - 2), (framed.width - 2, framed.height - 2)] {
            #expect(alpha(framed, x, y) == 0)
        }
    }
}
