import CoreMedia
import CoreVideo
import Foundation
import VideoToolbox

/// Decodes an H.264 stream (Annex B packets, as scrcpy sends them) into IOSurface-backed pixel buffers using the
/// Mac's hardware decoder. Not thread-safe: feed it from one task.
final class H264Decoder {
    private var format: CMVideoFormatDescription?
    private var session: VTDecompressionSession?

    deinit { invalidate() }

    /// Takes a config packet (the SPS and PPS). A new one arrives whenever the device turns or the encoder restarts,
    /// and replaces the decoder.
    func configure(_ packet: Data) throws {
        let nals = H264Bitstream.nalUnits(packet)
        guard let sps = nals.first(where: { H264Bitstream.type($0) == 7 }),
              let pps = nals.first(where: { H264Bitstream.type($0) == 8 }) else {
            throw DecoderError("The config packet has no SPS or PPS.")
        }
        var description: CMVideoFormatDescription?
        let status = sps.withUnsafeBytes { spsBytes in
            pps.withUnsafeBytes { ppsBytes in
                let pointers = [spsBytes.bindMemory(to: UInt8.self).baseAddress!,
                                ppsBytes.bindMemory(to: UInt8.self).baseAddress!]
                let sizes = [sps.count, pps.count]
                return CMVideoFormatDescriptionCreateFromH264ParameterSets(
                    allocator: nil, parameterSetCount: 2, parameterSetPointers: pointers,
                    parameterSetSizes: sizes, nalUnitHeaderLength: 4, formatDescriptionOut: &description)
            }
        }
        guard status == noErr, let description else { throw DecoderError("Bad parameter sets (\(status)).") }
        if session != nil, let format, CMFormatDescriptionEqual(format, otherFormatDescription: description) { return }
        try makeSession(description)
    }

    /// Set when the decoder lost its state and needs a key frame before it can show anything again.
    private(set) var needsKeyFrame = false

    private func makeSession(_ description: CMVideoFormatDescription) throws {
        invalidate()
        format = description
        let attributes: [CFString: Any] = [
            kCVPixelBufferPixelFormatTypeKey: kCVPixelFormatType_32BGRA,
            kCVPixelBufferIOSurfacePropertiesKey: [:] as CFDictionary,
            kCVPixelBufferMetalCompatibilityKey: true,
        ]
        var newSession: VTDecompressionSession?
        let created = VTDecompressionSessionCreate(
            allocator: nil, formatDescription: description, decoderSpecification: nil,
            imageBufferAttributes: attributes as CFDictionary, outputCallback: nil,
            decompressionSessionOut: &newSession)
        guard created == noErr, let newSession else { throw DecoderError("Couldn't start the decoder (\(created)).") }
        VTSessionSetProperty(newSession, key: kVTDecompressionPropertyKey_RealTime, value: kCFBooleanTrue)
        session = newSession
        needsKeyFrame = false
    }

    /// Decodes one packet (one access unit) and returns its picture, or nil if there's nothing to show yet.
    func decode(_ packet: Data) throws -> CVPixelBuffer? {
        guard let session, let format else { return nil }
        // Parameter sets sometimes ride along with a key frame; the decoder only wants the slices.
        let nals = H264Bitstream.nalUnits(packet).filter { ![7, 8, 9].contains(H264Bitstream.type($0)) }
        guard !nals.isEmpty else { return nil }
        let avcc = H264Bitstream.lengthPrefixed(nals)

        var block: CMBlockBuffer?
        var status = CMBlockBufferCreateWithMemoryBlock(
            allocator: nil, memoryBlock: nil, blockLength: avcc.count, blockAllocator: nil,
            customBlockSource: nil, offsetToData: 0, dataLength: avcc.count, flags: 0, blockBufferOut: &block)
        guard status == noErr, let block else { throw DecoderError("Out of memory (\(status)).") }
        status = avcc.withUnsafeBytes {
            CMBlockBufferReplaceDataBytes(with: $0.baseAddress!, blockBuffer: block, offsetIntoDestination: 0,
                                          dataLength: avcc.count)
        }
        guard status == noErr else { throw DecoderError("Out of memory (\(status)).") }

        var sample: CMSampleBuffer?
        var size = avcc.count
        status = CMSampleBufferCreateReady(
            allocator: nil, dataBuffer: block, formatDescription: format, sampleCount: 1, sampleTimingEntryCount: 0,
            sampleTimingArray: nil, sampleSizeEntryCount: 1, sampleSizeArray: &size, sampleBufferOut: &sample)
        guard status == noErr, let sample else { throw DecoderError("Couldn't wrap the packet (\(status)).") }

        // Synchronous: the handler runs before this returns.
        var picture: CVPixelBuffer?
        var decodeError: OSStatus = noErr
        let result = VTDecompressionSessionDecodeFrame(session, sampleBuffer: sample, flags: [], infoFlagsOut: nil) {
            status, _, image, _, _ in
            decodeError = status
            picture = image
        }
        if result == kVTInvalidSessionErr {
            // The hardware decoder can be reclaimed (sleep, GPU switch): start a new one, which needs a key frame.
            try makeSession(format)
            needsKeyFrame = true
            return nil
        }
        if H264Bitstream.type(nals[0]) == 5 { needsKeyFrame = false }
        guard result == noErr, decodeError == noErr else { return nil }
        return picture
    }

    private func invalidate() {
        if let session { VTDecompressionSessionInvalidate(session) }
        session = nil
        format = nil
    }
}

struct DecoderError: Error, CustomStringConvertible {
    let description: String
    init(_ description: String) { self.description = description }
}
