import CoreMedia
import CoreVideo
import Foundation
@testable import PlatformAndroid
import Testing
import VideoToolbox

/// The byte layouts below follow scrcpy 5.1's server: Streamer.java writes the headers and
/// ControlMessageReader.java reads the control messages.
@Suite struct ScrcpyProtocolTests {
    @Test func sessionHeader() {
        // 0x80000000 flags, then width and height.
        let data = Data([0x80, 0, 0, 0, 0, 0, 0x04, 0x38, 0, 0, 0x09, 0x60])
        #expect(ScrcpyProtocol.parseHeader(data) == .session(width: 1080, height: 2400))
    }

    @Test func mediaHeaders() {
        let config = Data([0x40, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0x1A])
        #expect(ScrcpyProtocol.parseHeader(config) == .media(size: 26, config: true, keyFrame: false, pts: 0))
        // Key frame at pts 1_000_000 µs, 70_000 bytes.
        var key = Data()
        key.appendBE((UInt64(1) << 61) | 1_000_000)
        key.appendBE(UInt32(70_000))
        #expect(ScrcpyProtocol.parseHeader(key) == .media(size: 70_000, config: false, keyFrame: true, pts: 1_000_000))
        #expect(ScrcpyProtocol.parseHeader(Data(count: 11)) == nil)
    }

    @Test func touchMessage() {
        let data = ScrcpyProtocol.touch(.down, pointer: 3, x: 540, y: 1200, width: 1080, height: 2400)
        #expect(data.count == 32)
        #expect(Array(data) == [
            2, 0,                               // type, action
            0, 0, 0, 0, 0, 0, 0, 3,             // pointer id
            0, 0, 0x02, 0x1C, 0, 0, 0x04, 0xB0, // x, y
            0x04, 0x38, 0x09, 0x60,             // frame width, height
            0xFF, 0xFF,                         // pressure 1.0
            0, 0, 0, 0, 0, 0, 0, 0,             // action button, buttons
        ])
        let up = ScrcpyProtocol.touch(.up, pointer: 3, x: 1, y: 2, width: 10, height: 20)
        #expect(up[1] == 1 && up[22] == 0 && up[23] == 0)
    }

    @Test func keyMessage() {
        let data = ScrcpyProtocol.key(.up, keyCode: 4)
        #expect(Array(data) == [0, 1, 0, 0, 0, 4, 0, 0, 0, 0, 0, 0, 0, 0])
    }

    @Test func scrollMessage() {
        let data = ScrcpyProtocol.scroll(x: 10, y: 20, width: 100, height: 200, dx: 0, dy: 16)
        #expect(data.count == 21)
        #expect(data[0] == 3)
        #expect(Array(data[13..<17]) == [0, 0, 0x7F, 0xFF]) // hScroll 0, vScroll +16 (full range)
        let down = ScrcpyProtocol.scroll(x: 0, y: 0, width: 1, height: 1, dx: 0, dy: -40)
        #expect(Array(down[15..<17]) == [0x80, 0x01]) // clamped to -16
    }

    @Test func textMessages() {
        let short = ScrcpyProtocol.text("hé")
        #expect(short.count == 1)
        #expect(Array(short[0]) == [1, 0, 0, 0, 3, 0x68, 0xC3, 0xA9])

        // Split on character boundaries, each at most 300 bytes of UTF-8.
        let long = String(repeating: "€", count: 150) // 450 bytes
        let parts = ScrcpyProtocol.text(long)
        #expect(parts.count == 2)
        #expect(parts.allSatisfy { $0.count - 5 <= ScrcpyProtocol.maxTextLength })
        let joined = parts.map { String(decoding: $0.dropFirst(5), as: UTF8.self) }.joined()
        #expect(joined == long)
    }

    @Test func serverCommand() {
        let command = ScrcpyProtocol.serverCommand(scid: 0x1234ABCD, maxSize: 1920)
        #expect(command.hasPrefix("CLASSPATH=/data/local/tmp/devicemanager-scrcpy-server.jar app_process / "
            + "com.genymobile.scrcpy.Server 5.1 scid=1234abcd "))
        #expect(command.contains(" tunnel_forward=true ") && command.contains(" audio=false "))
        #expect(command.contains(" max_size=1920 "))
        #expect(ScrcpyProtocol.socketName(scid: 0xAB) == "scrcpy_000000ab")
    }

    @Test func annexBSplitting() {
        let stream = Data([0, 0, 0, 1, 0x67, 1, 2, 0, 0, 1, 0x68, 3, 0, 0, 0, 1, 0x65, 4, 5, 6])
        let nals = H264Bitstream.nalUnits(stream)
        #expect(nals == [Data([0x67, 1, 2]), Data([0x68, 3]), Data([0x65, 4, 5, 6])])
        #expect(nals.map(H264Bitstream.type) == [7, 8, 5])
        #expect(Array(H264Bitstream.lengthPrefixed([Data([0x65, 9])])) == [0, 0, 0, 2, 0x65, 9])
    }
}

/// Encodes a picture with the Mac's own H.264 encoder, sends it through the decoder the way scrcpy delivers it
/// (a config packet with the parameter sets, then an Annex B frame), and checks the picture survives.
@Suite struct H264DecoderTests {
    @Test func decodesWhatTheEncoderMade() throws {
        let width = 320, height = 640
        let (config, frame) = try Self.encode(width: width, height: height)
        let decoder = H264Decoder()
        try decoder.configure(config)
        let picture = try #require(try decoder.decode(frame))
        #expect(CVPixelBufferGetWidth(picture) == width)
        #expect(CVPixelBufferGetHeight(picture) == height)
        #expect(CVPixelBufferGetIOSurface(picture) != nil)

        // The top half was red and the bottom blue.
        CVPixelBufferLockBaseAddress(picture, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(picture, .readOnly) }
        let base = try #require(CVPixelBufferGetBaseAddress(picture)).assumingMemoryBound(to: UInt8.self)
        let stride = CVPixelBufferGetBytesPerRow(picture)
        func bgra(_ x: Int, _ y: Int) -> (Int, Int, Int) {
            let p = base + y * stride + x * 4
            return (Int(p[0]), Int(p[1]), Int(p[2]))
        }
        let top = bgra(width / 2, height / 4), bottom = bgra(width / 2, height * 3 / 4)
        #expect(top.2 > 180 && top.0 < 80)
        #expect(bottom.0 > 180 && bottom.2 < 80)

        // The same parameter sets again (as after a turn back) keep the decoder going.
        try decoder.configure(config)
        #expect(try decoder.decode(frame) != nil)
    }

    @Test func rejectsConfigWithoutParameterSets() {
        #expect(throws: DecoderError.self) { try H264Decoder().configure(Data([0, 0, 0, 1, 0x65, 1])) }
    }

    /// Returns the parameter sets and one key frame, both Annex B.
    static func encode(width: Int, height: Int) throws -> (config: Data, frame: Data) {
        var session: VTCompressionSession?
        guard VTCompressionSessionCreate(
            allocator: nil, width: Int32(width), height: Int32(height), codecType: kCMVideoCodecType_H264,
            encoderSpecification: nil, imageBufferAttributes: nil, compressedDataAllocator: nil,
            outputCallback: nil, refcon: nil, compressionSessionOut: &session) == noErr, let session else {
            throw DecoderError("No encoder")
        }
        defer { VTCompressionSessionInvalidate(session) }
        VTSessionSetProperty(session, key: kVTCompressionPropertyKey_RealTime, value: kCFBooleanTrue)
        VTSessionSetProperty(session, key: kVTCompressionPropertyKey_ProfileLevel,
                             value: kVTProfileLevel_H264_Baseline_AutoLevel)

        var buffer: CVPixelBuffer?
        CVPixelBufferCreate(nil, width, height, kCVPixelFormatType_32BGRA, nil, &buffer)
        guard let buffer else { throw DecoderError("No buffer") }
        CVPixelBufferLockBaseAddress(buffer, [])
        let base = CVPixelBufferGetBaseAddress(buffer)!.assumingMemoryBound(to: UInt8.self)
        let stride = CVPixelBufferGetBytesPerRow(buffer)
        for y in 0..<height {
            for x in 0..<width {
                let p = base + y * stride + x * 4
                let red = y < height / 2
                p[0] = red ? 0 : 255; p[1] = 0; p[2] = red ? 255 : 0; p[3] = 255
            }
        }
        CVPixelBufferUnlockBaseAddress(buffer, [])

        var output: CMSampleBuffer?
        let frameProperties = [kVTEncodeFrameOptionKey_ForceKeyFrame: true] as CFDictionary
        VTCompressionSessionEncodeFrame(
            session, imageBuffer: buffer, presentationTimeStamp: .zero, duration: .invalid,
            frameProperties: frameProperties, infoFlagsOut: nil) { _, _, sample in output = sample }
        VTCompressionSessionCompleteFrames(session, untilPresentationTimeStamp: .invalid)
        guard let output, let format = CMSampleBufferGetFormatDescription(output),
              let block = CMSampleBufferGetDataBuffer(output) else { throw DecoderError("Nothing encoded") }

        let startCode = Data([0, 0, 0, 1])
        var config = Data()
        for index in 0..<2 {
            var pointer: UnsafePointer<UInt8>?
            var size = 0
            CMVideoFormatDescriptionGetH264ParameterSetAtIndex(
                format, parameterSetIndex: index, parameterSetPointerOut: &pointer, parameterSetSizeOut: &size,
                parameterSetCountOut: nil, nalUnitHeaderLengthOut: nil)
            config += startCode + Data(bytes: pointer!, count: size)
        }
        var length = 0
        var dataPointer: UnsafeMutablePointer<CChar>?
        CMBlockBufferGetDataPointer(block, atOffset: 0, lengthAtOffsetOut: nil, totalLengthOut: &length,
                                    dataPointerOut: &dataPointer)
        let avcc = Data(bytes: dataPointer!, count: length)
        var frame = Data()
        var offset = 0
        while offset + 4 <= avcc.count {
            let size = avcc[offset..<offset + 4].reduce(0) { $0 << 8 | Int($1) }
            frame += startCode + avcc[offset + 4..<offset + 4 + size]
            offset += 4 + size
        }
        return (config, frame)
    }
}
