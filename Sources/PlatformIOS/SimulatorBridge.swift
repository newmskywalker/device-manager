import AppKit
import CoreVideo
import Foundation
import DeviceManagerCore
import IOSurface
import ObjectiveC
import Synchronization

/// Access to the parts of Xcode's simulator frameworks (CoreSimulator and SimulatorKit) that `simctl` doesn't
/// offer: the live framebuffer, touch/button/keyboard input and memory warnings.
///
/// The frameworks are private, so they're loaded at runtime and called through the Objective-C runtime. If they
/// can't be loaded (no Xcode, or an Xcode that changed them) the bridge is `nil` and Device Manager falls back to what
/// `simctl` can do.
final class SimulatorBridge: @unchecked Sendable {
    typealias MouseFn = @convention(c) (UnsafeMutablePointer<CGPoint>?, UnsafeMutablePointer<CGPoint>?, UInt32, UInt,
                                        CGSize, UInt32) -> UnsafeMutableRawPointer?
    typealias ButtonFn = @convention(c) (UInt32, UInt32, UInt32) -> UnsafeMutableRawPointer?
    typealias HIDArbitraryFn = @convention(c) (UInt32, UInt32, UInt32, UInt32) -> UnsafeMutableRawPointer?

    /// The Indigo target for the main display (touches and buttons go here).
    static let displayTarget: UInt32 = 0x32

    let developerDir: URL
    private let serviceContext: NSObject
    let mouseMessage: MouseFn
    let buttonMessage: ButtonFn
    let hidMessage: HIDArbitraryFn
    private let hidClientClass: AnyClass

    private init(developerDir: URL, serviceContext: NSObject, mouse: MouseFn, button: ButtonFn,
                 hid: HIDArbitraryFn, hidClientClass: AnyClass) {
        self.developerDir = developerDir
        self.serviceContext = serviceContext
        self.mouseMessage = mouse
        self.buttonMessage = button
        self.hidMessage = hid
        self.hidClientClass = hidClientClass
    }

    static func load(developerDir: URL) -> SimulatorBridge? {
        let coreSimulator = "/Library/Developer/PrivateFrameworks/CoreSimulator.framework/CoreSimulator"
        let simulatorKit = developerDir.deletingLastPathComponent()
            .appendingPathComponent("SharedFrameworks/SimulatorKit.framework/SimulatorKit").path
        guard dlopen(coreSimulator, RTLD_NOW) != nil, let kit = dlopen(simulatorKit, RTLD_NOW),
              let mouse = dlsym(kit, "IndigoHIDMessageForMouseNSEvent"),
              let button = dlsym(kit, "IndigoHIDMessageForButton"),
              let hid = dlsym(kit, "IndigoHIDMessageForHIDArbitrary"),
              let hidClientClass = NSClassFromString("SimulatorKit.SimDeviceLegacyHIDClient"),
              let contextClass = NSClassFromString("SimServiceContext") as? NSObject.Type
        else { return nil }
        let selector = NSSelectorFromString("sharedServiceContextForDeveloperDir:error:")
        guard contextClass.responds(to: selector),
              let context = contextClass.perform(selector, with: developerDir.path, with: nil)?
                .takeUnretainedValue() as? NSObject
        else { return nil }
        return SimulatorBridge(
            developerDir: developerDir, serviceContext: context,
            mouse: unsafeBitCast(mouse, to: MouseFn.self), button: unsafeBitCast(button, to: ButtonFn.self),
            hid: unsafeBitCast(hid, to: HIDArbitraryFn.self), hidClientClass: hidClientClass)
    }

    /// The CoreSimulator device object for a UDID.
    func device(udid: String) -> NSObject? {
        guard let uuid = NSUUID(uuidString: udid),
              let set = serviceContext.perform(NSSelectorFromString("defaultDeviceSetWithError:"), with: nil)?
                .takeUnretainedValue() as? NSObject,
              let devices = set.value(forKey: "devicesByUDID") as? [NSUUID: NSObject]
        else { return nil }
        return devices[uuid]
    }

    func makeHIDClient(udid: String) throws -> SimulatorHIDClient {
        guard let device = device(udid: udid) else { throw DeviceManagerError("The simulator isn't available.") }
        let initSelector = NSSelectorFromString("initWithDevice:error:")
        typealias InitFn = @convention(c) (AnyObject, Selector, AnyObject, UnsafeMutablePointer<NSError?>?)
            -> Unmanaged<AnyObject>?
        guard let allocated = (hidClientClass as? NSObject.Type)?.perform(NSSelectorFromString("alloc"))?
                .takeUnretainedValue(),
              let imp = class_getMethodImplementation(hidClientClass, initSelector)
        else { throw DeviceManagerError("Simulator input isn't available in this version of Xcode.") }
        var error: NSError?
        guard let client = unsafeBitCast(imp, to: InitFn.self)(allocated, initSelector, device, &error)?
                .takeRetainedValue()
        else { throw error ?? DeviceManagerError("Couldn't connect to the simulator's input.") }
        return try SimulatorHIDClient(client: client, clientClass: hidClientClass)
    }

    func simulateMemoryWarning(udid: String) throws {
        guard let device = device(udid: udid) else { throw DeviceManagerError("The simulator isn't available.") }
        let selector = NSSelectorFromString("simulateMemoryWarning")
        guard device.responds(to: selector) else { throw DeviceManagerError.unsupported("memory warnings") }
        device.perform(selector)
    }

    /// The device's screens that have a framebuffer: one for most devices, two for the iPhone Duo (outer and
    /// inner). Each port descriptor vends the framebuffer IOSurface and change callbacks.
    func screens(udid: String) -> [SimulatorScreen] {
        guard let device = device(udid: udid),
              let io = device.perform(NSSelectorFromString("io"))?.takeUnretainedValue() as? NSObject,
              let ports = io.perform(NSSelectorFromString("ioPorts"))?.takeUnretainedValue() as? [NSObject]
        else { return [] }
        let surfaceSelector = NSSelectorFromString("framebufferSurface")
        return ports.compactMap { port in
            guard let descriptor = port.perform(NSSelectorFromString("descriptor"))?.takeUnretainedValue() as? NSObject,
                  descriptor.responds(to: surfaceSelector),
                  descriptor.perform(surfaceSelector)?.takeUnretainedValue() is IOSurface
            else { return nil }
            return SimulatorScreen(descriptor: descriptor)
        }
        .sorted { $0.screenID < $1.screenID }
    }
}

/// Sends Indigo HID messages (touches, buttons, keys) to one simulator.
final class SimulatorHIDClient: @unchecked Sendable {
    typealias SendFn = @convention(c) (AnyObject, Selector, UnsafeMutableRawPointer, Bool, DispatchQueue?,
                                       (@convention(block) (NSError?) -> Void)?) -> Void
    private let client: AnyObject
    private let sendFn: SendFn
    private let sendSelector = NSSelectorFromString("sendWithMessage:freeWhenDone:completionQueue:completion:")
    private let queue = DispatchQueue(label: "devicemanager.simulator.hid")

    init(client: AnyObject, clientClass: AnyClass) throws {
        guard let imp = class_getMethodImplementation(clientClass, sendSelector) else {
            throw DeviceManagerError("Simulator input isn't available in this version of Xcode.")
        }
        self.client = client
        self.sendFn = unsafeBitCast(imp, to: SendFn.self)
    }

    /// Sends a message created by an `IndigoHIDMessageFor…` function; the client frees it.
    func send(_ message: UnsafeMutableRawPointer?) async throws {
        guard let message else { throw DeviceManagerError("Couldn't create the input event.") }
        let client = client, sendFn = sendFn, selector = sendSelector, queue = queue
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            sendFn(client, selector, message, true, queue) { error in
                if let error { continuation.resume(throwing: error) } else { continuation.resume() }
            }
        }
    }
}

/// A simulator screen's framebuffer. The IOSurface is updated in place; damage callbacks say when.
final class SimulatorScreen: @unchecked Sendable {
    private let descriptor: NSObject
    /// CoreSimulator's screen ID (1 is the main screen).
    let screenID: UInt32

    init(descriptor: NSObject) {
        self.descriptor = descriptor
        var id: UInt32 = 1
        let propertiesSelector = NSSelectorFromString("screenProperties")
        if descriptor.responds(to: propertiesSelector),
           let properties = descriptor.perform(propertiesSelector)?.takeUnretainedValue() as? NSObject {
            let selector = NSSelectorFromString("screenID")
            typealias GetID = @convention(c) (AnyObject, Selector) -> UInt32
            if properties.responds(to: selector) {
                id = unsafeBitCast(properties.method(for: selector), to: GetID.self)(properties, selector)
            }
        }
        self.screenID = id
    }

    /// Whether the screen shows anything. An unlit panel (the Duo's inner screen while it's closed, its outer
    /// screen while it's open) is solid black.
    var isLit: Bool {
        guard let surface else { return false }
        surface.lock(options: .readOnly, seed: nil)
        defer { surface.unlock(options: .readOnly, seed: nil) }
        let base = surface.baseAddress.assumingMemoryBound(to: UInt8.self)
        let width = surface.width, height = surface.height, rowBytes = surface.bytesPerRow
        guard width > 0, height > 0, surface.bytesPerElement == 4 else { return true }
        var lit = 0
        for y in stride(from: height / 40, to: height, by: max(1, height / 20)) {
            for x in stride(from: width / 40, to: width, by: max(1, width / 16)) {
                let offset = y * rowBytes + x * 4
                if Int(base[offset]) + Int(base[offset + 1]) + Int(base[offset + 2]) > 24 { lit += 1 }
                if lit >= 8 { return true }
            }
        }
        return false
    }

    var surface: IOSurface? {
        descriptor.perform(NSSelectorFromString("framebufferSurface"))?.takeUnretainedValue() as? IOSurface
    }

    /// Calls `onChange` whenever the screen's contents or surfaces change, until `unregister` is called.
    func register(_ id: UUID, onChange: @escaping @Sendable () -> Void) {
        let damage: @convention(block) (AnyObject?) -> Void = { _ in onChange() }
        let surfaces: @convention(block) (AnyObject?) -> Void = { _ in onChange() }
        descriptor.perform(NSSelectorFromString("registerCallbackWithUUID:damageRectanglesCallback:"),
                           with: id as NSUUID, with: unsafeBitCast(damage, to: AnyObject.self))
        descriptor.perform(NSSelectorFromString("registerCallbackWithUUID:ioSurfacesChangeCallback:"),
                           with: id as NSUUID, with: unsafeBitCast(surfaces, to: AnyObject.self))
    }

    func unregister(_ id: UUID) {
        descriptor.perform(NSSelectorFromString("unregisterDamageRectanglesCallbackWithUUID:"), with: id as NSUUID)
        descriptor.perform(NSSelectorFromString("unregisterIOSurfacesChangeCallbackWithUUID:"), with: id as NSUUID)
    }
}

/// Wraps an IOSurface in a CVPixelBuffer, reusing the wrapper while the surface stays the same.
final class SurfaceWrapper: @unchecked Sendable {
    private let lock = NSLock()
    private var surface: IOSurface?
    private var buffer: CVPixelBuffer?

    func pixelBuffer(for surface: IOSurface) -> CVPixelBuffer? {
        lock.lock()
        defer { lock.unlock() }
        if self.surface === surface, let buffer { return buffer }
        var made: Unmanaged<CVPixelBuffer>?
        guard CVPixelBufferCreateWithIOSurface(kCFAllocatorDefault, surface, nil, &made) == kCVReturnSuccess,
              let buffer = made?.takeRetainedValue()
        else { return nil }
        self.surface = surface
        self.buffer = buffer
        return buffer
    }
}
