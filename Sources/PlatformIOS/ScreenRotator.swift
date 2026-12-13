import Accelerate
import CoreVideo
import Foundation
import IOSurface

/// Turns a sideways framebuffer upright (BGRA, 90° steps), reusing a pool of output buffers.
final class ScreenRotator: @unchecked Sendable {
    let clockwiseTurns: Int
    private let lock = NSLock()
    private var pool: CVPixelBufferPool?
    private var poolSize: CGSize = .zero

    init(clockwiseTurns: Int) {
        self.clockwiseTurns = ((clockwiseTurns % 4) + 4) % 4
    }

    func rotate(_ surface: IOSurface) -> CVPixelBuffer? {
        let width = surface.width, height = surface.height
        let size = clockwiseTurns % 2 == 1 ? CGSize(width: height, height: width) : CGSize(width: width, height: height)
        lock.lock()
        defer { lock.unlock() }
        if pool == nil || poolSize != size {
            let attributes: [String: Any] = [
                kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
                kCVPixelBufferWidthKey as String: Int(size.width),
                kCVPixelBufferHeightKey as String: Int(size.height),
                kCVPixelBufferIOSurfacePropertiesKey as String: [:] as [String: Any],
            ]
            var made: CVPixelBufferPool?
            CVPixelBufferPoolCreate(kCFAllocatorDefault, [kCVPixelBufferPoolMinimumBufferCountKey: 3] as CFDictionary,
                                    attributes as CFDictionary, &made)
            pool = made
            poolSize = size
        }
        guard let pool else { return nil }
        var output: CVPixelBuffer?
        guard CVPixelBufferPoolCreatePixelBuffer(kCFAllocatorDefault, pool, &output) == kCVReturnSuccess,
              let output else { return nil }

        surface.lock(options: .readOnly, seed: nil)
        CVPixelBufferLockBaseAddress(output, [])
        defer {
            CVPixelBufferUnlockBaseAddress(output, [])
            surface.unlock(options: .readOnly, seed: nil)
        }
        var source = vImage_Buffer(data: surface.baseAddress, height: vImagePixelCount(height),
                                   width: vImagePixelCount(width), rowBytes: surface.bytesPerRow)
        var destination = vImage_Buffer(data: CVPixelBufferGetBaseAddress(output),
                                         height: vImagePixelCount(CVPixelBufferGetHeight(output)),
                                         width: vImagePixelCount(CVPixelBufferGetWidth(output)),
                                         rowBytes: CVPixelBufferGetBytesPerRow(output))
        // vImage counts turns counter-clockwise.
        let constant: UInt8 = switch clockwiseTurns {
        case 1: UInt8(kRotate90DegreesClockwise)
        case 2: UInt8(kRotate180DegreesClockwise)
        default: UInt8(kRotate270DegreesClockwise)
        }
        var black: [UInt8] = [0, 0, 0, 255]
        let error = vImageRotate90_ARGB8888(&source, &destination, constant, &black, vImage_Flags(kvImageNoFlags))
        return error == kvImageNoError ? output : nil
    }

    /// Maps a point on the upright screen (0–1) to the framebuffer's own layout, where input is delivered.
    static func framebufferPoint(_ point: CGPoint, clockwiseTurns: Int) -> CGPoint {
        switch ((clockwiseTurns % 4) + 4) % 4 {
        case 1: CGPoint(x: point.y, y: 1 - point.x)
        case 2: CGPoint(x: 1 - point.x, y: 1 - point.y)
        case 3: CGPoint(x: 1 - point.y, y: point.x)
        default: point
        }
    }
}
