import AppKit
import AVFoundation
import CoreVideo
import DeviceManagerCore
import SwiftUI
import UniformTypeIdentifiers

enum ScreenCapture {
    static func fileName(for device: DeviceSnapshot, extension ext: String, prefix: String) -> String {
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyy-MM-dd 'at' HH.mm.ss"
        let safeName = device.name.replacingOccurrences(of: "/", with: "-")
        return "\(prefix) \(safeName) \(formatter.string(from: .now)).\(ext)"
    }

    /// The frame as an image, optionally inside a simple bezel.
    static func image(of frame: DisplayFrame, device: DeviceSnapshot, withBezel: Bool) -> CGImage? {
        guard let image = frame.makeCGImage() else { return nil }
        if withBezel, let framed = addBezel(to: image, shape: frame.shape ?? .uniform(device.screenCornerFraction)) {
            return framed
        }
        return image
    }

    static func writePNG(_ image: CGImage, to url: URL) throws {
        try? FileManager.default.removeItem(at: url)   // the save panel already confirmed replacing it
        guard let destination = CGImageDestinationCreateWithURL(url as CFURL, UTType.png.identifier as CFString, 1, nil)
        else { throw DeviceManagerError("The screenshot couldn't be saved.") }
        CGImageDestinationAddImage(destination, image, nil)
        guard CGImageDestinationFinalize(destination) else { throw DeviceManagerError("The screenshot couldn't be saved.") }
    }

    static func copy(_ images: [CGImage]) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.writeObjects(images.map { NSImage(cgImage: $0, size: .zero) })
    }

    /// A PNG in a temporary folder, named like a saved screenshot, so a preview can be dragged into Finder or an app.
    static func temporaryPNG(_ image: CGImage, name: String) -> URL? {
        let folder = FileManager.default.temporaryDirectory
            .appendingPathComponent("Device Manager Screenshots", isDirectory: true)
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        let url = folder.appendingPathComponent(name)
        do {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            try writePNG(image, to: url)
            return url
        } catch {
            return nil
        }
    }

    /// Recordings are written here while in progress, then moved to where the user saves them.
    static var temporaryRecordingFolder: URL {
        FileManager.default.temporaryDirectory.appendingPathComponent("Device Manager Recordings", isDirectory: true)
    }

    static func move(_ source: URL, to destination: URL) throws {
        let fm = FileManager.default
        if fm.fileExists(atPath: destination.path) { try fm.removeItem(at: destination) }
        try fm.moveItem(at: source, to: destination)
    }

    static func addBezel(to image: CGImage, shape: ScreenShape) -> CGImage? {
        let border = Double(min(image.width, image.height)) * 0.04
        let width = Double(image.width) + border * 2
        let height = Double(image.height) + border * 2
        guard let context = CGContext(data: nil, width: Int(width), height: Int(height), bitsPerComponent: 8,
                                      bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
                                      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
        let outer = CGRect(x: 0, y: 0, width: width, height: height)
        let screen = outer.insetBy(dx: border, dy: border)
        let size = CGSize(width: image.width, height: image.height)
        context.addPath(roundedPath(outer, shape.radii(for: size, bezel: border)))
        context.setFillColor(CGColor(gray: 0.08, alpha: 1))
        context.fillPath()
        context.addPath(roundedPath(screen, shape.radii(for: size)))
        context.clip()
        context.draw(image, in: screen)
        return context.makeImage()
    }

    /// A rectangle with its own radius at each corner, in Core Graphics' bottom-up coordinates.
    private static func roundedPath(_ rect: CGRect, _ radii: RectangleCornerRadii) -> CGPath {
        let path = CGMutablePath()
        let (minX, minY, maxX, maxY) = (rect.minX, rect.minY, rect.maxX, rect.maxY)
        path.move(to: CGPoint(x: minX + radii.topLeading, y: maxY))
        path.addArc(tangent1End: CGPoint(x: maxX, y: maxY), tangent2End: CGPoint(x: maxX, y: minY), radius: radii.topTrailing)
        path.addArc(tangent1End: CGPoint(x: maxX, y: minY), tangent2End: CGPoint(x: minX, y: minY), radius: radii.bottomTrailing)
        path.addArc(tangent1End: CGPoint(x: minX, y: minY), tangent2End: CGPoint(x: minX, y: maxY), radius: radii.bottomLeading)
        path.addArc(tangent1End: CGPoint(x: minX, y: maxY), tangent2End: CGPoint(x: maxX, y: maxY), radius: radii.topLeading)
        path.closeSubpath()
        return path
    }
}

/// Records frames to a QuickTime movie, timestamped as they arrive.
final class ScreenRecorder {
    private let writer: AVAssetWriter
    private let url: URL
    private var startTime: CFTimeInterval?
    private var lastImage: CGImage?
    private var size: CGSize?
    private let maxDimension = 1920.0

    init(device: DeviceSnapshot, folder: URL) throws {
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        url = folder.appendingPathComponent(ScreenCapture.fileName(for: device, extension: "mov", prefix: "Screen Recording"))
        writer = try AVAssetWriter(outputURL: url, fileType: .mov)
    }

    private var configuredInput: AVAssetWriterInput?
    private var configuredAdaptor: AVAssetWriterInputPixelBufferAdaptor?

    private func configure(for image: CGImage) {
        let scale = min(1, maxDimension / Double(max(image.width, image.height)))
        let width = Int(Double(image.width) * scale) & ~1
        let height = Int(Double(image.height) * scale) & ~1
        size = CGSize(width: width, height: height)
        let input = AVAssetWriterInput(mediaType: .video, outputSettings: [
            AVVideoCodecKey: AVVideoCodecType.h264,
            AVVideoWidthKey: width,
            AVVideoHeightKey: height,
        ])
        input.expectsMediaDataInRealTime = true
        let adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: input, sourcePixelBufferAttributes: [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
            kCVPixelBufferWidthKey as String: width,
            kCVPixelBufferHeightKey as String: height,
        ])
        writer.add(input)
        writer.startWriting()
        writer.startSession(atSourceTime: .zero)
        configuredInput = input
        configuredAdaptor = adaptor
    }

    func append(_ frame: DisplayFrame) {
        guard let image = frame.makeCGImage() else { return }
        if configuredInput == nil {
            configure(for: image)
            startTime = CACurrentMediaTime()
        }
        lastImage = image
        write(image, at: CACurrentMediaTime())
    }

    private func write(_ image: CGImage, at time: CFTimeInterval) {
        guard let input = configuredInput, let adaptor = configuredAdaptor, let pool = adaptor.pixelBufferPool,
              let size, let startTime, input.isReadyForMoreMediaData else { return }
        var buffer: CVPixelBuffer?
        CVPixelBufferPoolCreatePixelBuffer(nil, pool, &buffer)
        guard let buffer else { return }
        CVPixelBufferLockBaseAddress(buffer, [])
        if let context = CGContext(
            data: CVPixelBufferGetBaseAddress(buffer), width: Int(size.width), height: Int(size.height),
            bitsPerComponent: 8, bytesPerRow: CVPixelBufferGetBytesPerRow(buffer), space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue) {
            context.interpolationQuality = .high
            context.draw(image, in: CGRect(origin: .zero, size: size))
        }
        CVPixelBufferUnlockBaseAddress(buffer, [])
        let seconds = time - startTime
        adaptor.append(buffer, withPresentationTime: CMTime(seconds: seconds, preferredTimescale: 600))
    }

    func finish() async throws -> URL {
        guard configuredInput != nil else {
            writer.cancelWriting()
            throw DeviceManagerError("No frames were recorded.")
        }
        if let lastImage { write(lastImage, at: CACurrentMediaTime()) }
        configuredInput?.markAsFinished()
        await writer.finishWriting()
        if writer.status == .failed { throw writer.error ?? DeviceManagerError("The recording couldn't be saved.") }
        return url
    }
}
