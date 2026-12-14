import CoreGraphics
import Foundation
import DeviceManagerCore
import ObjectiveC
import Synchronization
import XPC

/// Sends input to a simulator the way Device Hub does: CoreDevice "Indigo" events over XPC to the simulator's HID
/// server (`dtuhidd`). Recent runtimes take hardware buttons only this way on some devices (the iPhone Duo), and the
/// Duo's hinge has no other way in.
///
/// The protocol, as Device Hub and CoreDevice use it:
/// - The simulator vends `com.apple.coredevice.feature.remote.hid.*` services (button, digitizer, vendordefined, …),
///   which all lead to the same server. `SimDevice lookup:error:` returns one as a Mach port.
/// - The client wraps the port in an XPC endpoint and connects. The connection has to be marked as crossing from the
///   Mac into the simulator (`xpc_connection_enable_sim2host_4sim`), or the server drops every message.
/// - Each message is a dictionary naming the event and carrying its fields:
///   `{ messageType: "IndigoButtonEvent", isBarrier: false, payload: { usagePage, usageCode, state } }`.
/// - The server creates its virtual HID services when a client first sends something, and iOS takes a moment to
///   pick them up, so events in the first second are lost. A connection is warmed up and then kept for the session.
final class IndigoConnection: @unchecked Sendable {
    private typealias LookupFn = @convention(c) (AnyObject, Selector, NSString, UnsafeMutablePointer<NSError?>?)
        -> UInt32
    private typealias EndpointFn = @convention(c) (UInt32) -> xpc_endpoint_t?
    private typealias EnableFn = @convention(c) (xpc_connection_t) -> Void

    static let service = "com.apple.coredevice.feature.remote.hid.button"
    private static let warmUp: Duration = .seconds(1)

    private let connection: xpc_connection_t
    private let opened = ContinuousClock.now
    private let invalid = Atomic(false)

    /// Connects to a booted simulator's HID server, or returns `nil` if its runtime doesn't have one.
    init?(device: NSObject) {
        let lookupSelector = NSSelectorFromString("lookup:error:")
        let process = UnsafeMutableRawPointer(bitPattern: -2)    // RTLD_DEFAULT
        guard device.responds(to: lookupSelector),
              let lookupIMP = class_getMethodImplementation(object_getClass(device), lookupSelector),
              let makeEndpoint = dlsym(process, "xpc_endpoint_create_mach_port_4sim"),
              let enableSimToHost = dlsym(process, "xpc_connection_enable_sim2host_4sim")
        else { return nil }
        var error: NSError?
        let port = unsafeBitCast(lookupIMP, to: LookupFn.self)(device, lookupSelector, Self.service as NSString, &error)
        guard port != 0, let endpoint = unsafeBitCast(makeEndpoint, to: EndpointFn.self)(port) else { return nil }

        connection = xpc_connection_create_from_endpoint(endpoint)
        unsafeBitCast(enableSimToHost, to: EnableFn.self)(connection)
        xpc_connection_set_event_handler(connection) { [weak self] event in
            // The only events on a client connection are errors: the simulator shut down or its server restarted.
            if xpc_get_type(event) == XPC_TYPE_ERROR { self?.invalid.store(true, ordering: .relaxed) }
        }
        xpc_connection_resume(connection)
        // A Home button release on its own does nothing, and gets the server to set up its services.
        post("IndigoButtonEvent", ["usagePage": HIDUsage.consumerPage, "usageCode": HIDUsage.home, "state": 2])
    }

    deinit { xpc_connection_cancel(connection) }

    var isValid: Bool { !invalid.load(ordering: .relaxed) }

    /// Presses or releases a button (`HIDUsage` page and code).
    func button(page: UInt64, code: UInt64, down: Bool) async throws {
        try await send("IndigoButtonEvent", ["usagePage": page, "usageCode": code, "state": down ? 1 : 2])
    }

    enum TouchPhase: UInt64 { case start = 0, move = 1, end = 2 }

    /// Sends one or two fingers. Points are 0–1 in the screen's framebuffer layout (which may be on its side);
    /// `screenID` picks the screen (the Duo's inner and outer screens are separate touchscreens).
    func touch(_ first: CGPoint, _ second: CGPoint?, phase: TouchPhase, screenID: UInt32) async throws {
        func point(_ p: CGPoint) -> xpc_object_t {
            let value = xpc_dictionary_create(nil, nil, 0)
            xpc_dictionary_set_double(value, "x", p.x)
            xpc_dictionary_set_double(value, "y", p.y)
            return value
        }
        var objects = ["pointOne": point(first)]
        if let second { objects["pointTwo"] = point(second) }
        // CoreDevice's DigitizerTarget: mainScreen (0), then display1…display6 by screen ID.
        let target: UInt64 = screenID <= 1 ? 0 : UInt64(screenID)
        try await send("IndigoDigitizerEvent", ["eventType": phase.rawValue, "edge": 0, "target": target],
                       objects: objects)
    }

    /// Moves the hinge of a foldable device. The angle goes to the simulated hinge sensor as a vendor-defined HID
    /// report, exactly as Device Hub's hinge slider sends it.
    func setHingeAngle(_ degrees: Double) async throws {
        try await send("IndigoVendorDefinedEvent", ["usagePage": 0xFF61, "usage": 91, "version": 0],
                       data: ["data": Self.hingeReport(angle: degrees)])
    }

    /// Turns a device whose orientation comes from its motion sensors (the iPhone Duo), the way Device Hub's
    /// orientation picker does. `devicectl device orientation set` has no effect there.
    func setOrientation(_ orientation: DeviceOrientation) async throws {
        try await send("IndigoVendorDefinedEvent", ["usagePage": 0xFF61, "usage": 91, "version": 0],
                       data: ["data": Self.orientationReport(orientation)])
    }

    private func send(_ type: String, _ fields: [String: UInt64], data: [String: Data] = [:],
                      objects: [String: xpc_object_t] = [:]) async throws {
        guard isValid else { throw DeviceManagerError("Lost the connection to the simulator's input.") }
        let age = ContinuousClock.now - opened
        if age < Self.warmUp { try await Task.sleep(for: Self.warmUp - age) }
        post(type, fields, data: data, objects: objects)
    }

    private func post(_ type: String, _ fields: [String: UInt64], data: [String: Data] = [:],
                      objects: [String: xpc_object_t] = [:]) {
        let payload = xpc_dictionary_create(nil, nil, 0)
        for (key, value) in objects { xpc_dictionary_set_value(payload, key, value) }
        for (key, value) in fields { xpc_dictionary_set_uint64(payload, key, value) }
        for (key, value) in data {
            value.withUnsafeBytes { xpc_dictionary_set_data(payload, key, $0.baseAddress!, $0.count) }
        }
        let message = xpc_dictionary_create(nil, nil, 0)
        xpc_dictionary_set_string(message, "messageType", type)
        xpc_dictionary_set_bool(message, "isBarrier", false)
        xpc_dictionary_set_value(message, "payload", payload)
        xpc_connection_send_message(connection, message)
    }

    /// The hinge sensor's report: an AVP-encoded dictionary
    /// `{ provider: "com.apple.Virtualization.VirtualMachines", value: <angle>, type: "range",
    ///    source: "hinge-slider-control" }`.
    /// Each entry is a 4-byte header (length, two zero bytes, type) and its bytes, padded to 4 bytes.
    static func hingeReport(angle: Double) -> Data {
        var report = AVPReport()
        report.key("provider")
        report.string(provider)
        report.key("value")
        report.double(max(0, min(180, angle)))
        report.key("type")
        report.string("range")
        report.key("source")
        report.string("hinge-slider-control", last: true)
        return report.data
    }

    /// The orientation picker's report: `{ provider, type: "enum", source: "orientation-picker-control",
    /// value: "portrait" | "landscape-left" | "landscape-right" | "pud" }` (as captured from Device Hub).
    static func orientationReport(_ orientation: DeviceOrientation) -> Data {
        let value = switch orientation {
        case .portrait: "portrait"
        case .landscapeLeft: "landscape-left"
        case .landscapeRight: "landscape-right"
        case .portraitUpsideDown: "pud"
        }
        var report = AVPReport()
        report.key("provider")
        report.string(provider)
        report.key("type")
        report.string("enum")
        report.key("source")
        report.string("orientation-picker-control")
        report.key("value")
        report.string(value, last: true)
        return report.data
    }

    private static let provider = "com.apple.Virtualization.VirtualMachines"
}

/// A small AVP-encoded dictionary, the format the simulator's motion services read from vendor HID reports:
/// a header, then 4-byte-aligned entries of `[length, 0, 0, type]` and their bytes. Keys are NUL-terminated
/// (type 8), strings aren't (type 9), and the last entry's type carries the 0x80 bit.
private struct AVPReport {
    private(set) var bytes: [UInt8] = [0xD3, 0, 0, 0, 4, 0, 0, 0x81]
    var data: Data { Data(bytes) }

    mutating func key(_ name: String) { entry(0x08, Array(name.utf8) + [0]) }
    mutating func string(_ value: String, last: Bool = false) { entry(last ? 0x89 : 0x09, Array(value.utf8)) }
    mutating func double(_ value: Double) {
        bytes += [0x3F, 0, 0, 0x04]
        withUnsafeBytes(of: value.bitPattern.littleEndian) { bytes += $0 }
    }

    private mutating func entry(_ type: UInt8, _ content: [UInt8]) {
        bytes += [UInt8(content.count), 0, 0, type] + content
        while bytes.count % 4 != 0 { bytes.append(0) }
    }
}

/// HID usages for the simulator's buttons (all on the Consumer page), as CoreDevice names them.
enum HIDUsage {
    static let consumerPage: UInt64 = 0x0C
    static let home: UInt64 = 0x40
    static let power: UInt64 = 0x30
    static let siri: UInt64 = 0xCF
    static let volumeUp: UInt64 = 0xE9
    static let volumeDown: UInt64 = 0xEA
}
