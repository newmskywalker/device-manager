import Foundation

/// The wire format of scrcpy's server (https://github.com/Genymobile/scrcpy), which Device Manager runs on Android
/// devices to stream the screen as hardware-encoded H.264 and inject input. The protocol is internal to scrcpy and
/// changes between versions, so the client must match the bundled server exactly: see `version`.
/// References: scrcpy's doc/develop.md, and the server's Streamer.java, DesktopConnection.java and
/// ControlMessageReader.java at the tag for `version`.
enum ScrcpyProtocol {
    /// The bundled server's version. The server refuses a client that announces any other.
    static let version = "5.1"
    /// Where the server is pushed. Its own name, so it doesn't disturb a scrcpy the user runs separately.
    static let remotePath = "/data/local/tmp/devicemanager-scrcpy-server.jar"
    /// Fixed-size field holding the device name, sent first on the first socket.
    static let deviceNameLength = 64
    static let h264CodecID: UInt32 = 0x6832_3634 // "h264"

    /// The abstract socket the server listens on (forward tunnel), for a client id.
    static func socketName(scid: UInt32) -> String { String(format: "scrcpy_%08x", scid) }

    /// The shell command that starts the server: video and control, no audio, H.264 at most `maxSize` pixels on the
    /// long side.
    static func serverCommand(scid: UInt32, maxSize: Int, maxFPS: Int = 60) -> String {
        let options = [
            "scid=\(String(format: "%08x", scid))",
            "log_level=warn",
            "tunnel_forward=true",
            "audio=false",
            "control=true",
            "video_codec=h264",
            "max_size=\(maxSize)",
            "max_fps=\(maxFPS)",
            // Device Manager reads and sets the clipboard itself, and stays out of the way when it disconnects.
            "clipboard_autosync=false",
            "cleanup=true",
            "power_off_on_close=false",
        ]
        return "CLASSPATH=\(remotePath) app_process / com.genymobile.scrcpy.Server \(version) "
            + options.joined(separator: " ")
    }

    // MARK: Video stream

    /// The 12-byte header before each piece of the video stream.
    enum Header: Equatable {
        /// A new capture session (at start and whenever the device turns): the video size from now on.
        case session(width: Int, height: Int)
        /// An encoder packet of `size` bytes follows. Config packets carry the parameter sets (SPS/PPS).
        case media(size: Int, config: Bool, keyFrame: Bool, pts: UInt64)
    }

    static func parseHeader(_ data: Data) -> Header? {
        guard data.count == 12 else { return nil }
        let bytes = [UInt8](data)
        let high = bytes[0..<8].reduce(UInt64(0)) { $0 << 8 | UInt64($1) }
        let low = bytes[8..<12].reduce(UInt32(0)) { $0 << 8 | UInt32($1) }
        if high & (1 << 63) != 0 {
            let width = Int(UInt32(truncatingIfNeeded: high))
            return .session(width: width, height: Int(low))
        }
        let config = high & (1 << 62) != 0
        let keyFrame = high & (1 << 61) != 0
        return .media(size: Int(low), config: config, keyFrame: keyFrame, pts: high & ((1 << 61) - 1))
    }

    // MARK: Control messages (client to device)

    enum Action: UInt8 {
        case down = 0, up = 1, move = 2
    }

    /// A finger at `(x, y)` in the current video frame of `width`×`height` pixels. The server ignores touches whose
    /// frame size doesn't match the video it's sending.
    static func touch(_ action: Action, pointer: Int64, x: Int, y: Int, width: Int, height: Int,
                      pressure: Double = 1) -> Data {
        var data = Data([2, action.rawValue])
        data.appendBE(UInt64(bitPattern: pointer))
        data.appendPosition(x: x, y: y, width: width, height: height)
        data.appendBE(UInt16(action == .up ? 0 : (min(max(pressure, 0), 1) * 0xFFFF).rounded()))
        data.appendBE(UInt32(0)) // action button: none for fingers
        data.appendBE(UInt32(0)) // buttons
        return data
    }

    /// A scroll of `dx`, `dy` notches (about ±16 at most) at `(x, y)`.
    static func scroll(x: Int, y: Int, width: Int, height: Int, dx: Double, dy: Double) -> Data {
        var data = Data([3])
        data.appendPosition(x: x, y: y, width: width, height: height)
        // Signed 16-bit fixed point over [-1, 1], which the server scales to [-16, 16].
        func fixed(_ value: Double) -> UInt16 {
            UInt16(bitPattern: Int16((min(max(value / 16, -1), 1) * 0x7FFF).rounded()))
        }
        data.appendBE(fixed(dx))
        data.appendBE(fixed(dy))
        data.appendBE(UInt32(0))
        return data
    }

    /// An Android key code going down or up.
    static func key(_ action: Action, keyCode: Int, repeatCount: Int = 0, metaState: Int = 0) -> Data {
        var data = Data([0, action.rawValue])
        data.appendBE(UInt32(bitPattern: Int32(keyCode)))
        data.appendBE(UInt32(bitPattern: Int32(repeatCount)))
        data.appendBE(UInt32(bitPattern: Int32(metaState)))
        return data
    }

    /// The most text the server takes in one message, in UTF-8 bytes.
    static let maxTextLength = 300

    /// Text typed as if from a keyboard. Longer text is split, on character boundaries, into several messages.
    static func text(_ text: String) -> [Data] {
        var messages: [Data] = []
        var chunk = ""
        func flush() {
            guard !chunk.isEmpty else { return }
            var data = Data([1])
            let utf8 = Data(chunk.utf8)
            data.appendBE(UInt32(utf8.count))
            data.append(utf8)
            messages.append(data)
            chunk = ""
        }
        for character in text {
            if chunk.utf8.count + String(character).utf8.count > maxTextLength { flush() }
            chunk.append(character)
        }
        flush()
        return messages
    }

    /// Asks the encoder for a fresh key frame (after the decoder lost its state).
    static func resetVideo() -> Data { Data([17]) }

    /// Puts `text` on the device's clipboard.
    static func setClipboard(_ text: String, sequence: UInt64 = 0) -> Data {
        var data = Data([9])
        data.appendBE(sequence)
        data.append(0) // don't paste
        let utf8 = Data(text.utf8)
        data.appendBE(UInt32(utf8.count))
        data.append(utf8)
        return data
    }
}

// MARK: - H.264 bitstream

enum H264Bitstream {
    /// Splits an Annex B stream (NAL units after 00 00 01 or 00 00 00 01 start codes) into NAL units.
    static func nalUnits(_ data: Data) -> [Data] {
        let bytes = [UInt8](data)
        var starts: [(code: Int, payload: Int)] = []
        var i = 0
        while i + 2 < bytes.count {
            if bytes[i] == 0, bytes[i + 1] == 0, bytes[i + 2] == 1 {
                let code = (i > 0 && bytes[i - 1] == 0) ? i - 1 : i
                starts.append((code, i + 3))
                i += 3
            } else {
                i += 1
            }
        }
        return starts.indices.compactMap { index in
            let end = index + 1 < starts.count ? starts[index + 1].code : bytes.count
            let start = starts[index].payload
            return start < end ? Data(bytes[start..<end]) : nil
        }
    }

    /// The NAL unit type (5 is an IDR slice, 7 a sequence parameter set, 8 a picture parameter set).
    static func type(_ nal: Data) -> UInt8 { (nal.first ?? 0) & 0x1F }

    /// The same NAL units with 4-byte big-endian lengths instead of start codes, as VideoToolbox expects.
    static func lengthPrefixed(_ nals: [Data]) -> Data {
        var out = Data()
        for nal in nals {
            out.appendBE(UInt32(nal.count))
            out.append(nal)
        }
        return out
    }
}

extension Data {
    mutating func appendBE<T: FixedWidthInteger>(_ value: T) {
        Swift.withUnsafeBytes(of: value.bigEndian) { append(contentsOf: $0) }
    }

    fileprivate mutating func appendPosition(x: Int, y: Int, width: Int, height: Int) {
        appendBE(UInt32(bitPattern: Int32(x)))
        appendBE(UInt32(bitPattern: Int32(y)))
        appendBE(UInt16(clamping: width))
        appendBE(UInt16(clamping: height))
    }
}
