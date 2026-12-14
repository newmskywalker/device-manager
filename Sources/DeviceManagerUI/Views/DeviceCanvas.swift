import AppKit
import DeviceManagerCore
import SwiftUI

/// The detail area: the selected device's screen, or an empty/multiple-selection state.
struct CanvasView: View {
    let model: HubModel

    var body: some View {
        let selected = model.selected
        Group {
            if selected.isEmpty {
                ContentUnavailableView("No Device Selected", systemImage: "iphone.gen3",
                                       description: Text("Select a device in the sidebar."))
            } else if let device = model.primary {
                DeviceCanvas(model: model, deviceID: device.id)
                    .id(device.id)
            } else {
                MultipleSelectionView(devices: selected)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .overlay(alignment: .bottom) { ToastStack(model: model) }
        .overlay(alignment: .bottomTrailing) { ScreenshotPreviewStack(model: model) }
        .modifier(ScreenshotFlights(model: model))
    }
}

struct MultipleSelectionView: View {
    let devices: [DeviceSnapshot]
    var body: some View {
        VStack(spacing: 16) {
            HStack(spacing: 24) {
                ForEach(devices.prefix(5)) { device in
                    VStack {
                        Image(systemName: device.formFactor.systemImage).font(.system(size: 44))
                        Text(device.name).font(.caption).lineLimit(1)
                    }
                    .frame(width: 90)
                }
            }
            Text("Multiple Devices Selected").font(.title2)
            Text("Settings you change in the inspector apply to all \(devices.count) devices.")
                .foregroundStyle(.secondary)
        }
    }
}

/// One device: bezel, live screen, state overlays and action bar.
struct DeviceCanvas: View {
    let model: HubModel
    let deviceID: DeviceID
    var compact = false
    @State private var controller: DisplayController?

    var body: some View {
        let device = model.store.device(deviceID)
        VStack(spacing: 0) {
            CanvasBanners(model: model, deviceID: deviceID)
            GeometryReader { proxy in
                ZStack {
                    if let device {
                        if device.state.isRunning && device.supports(.display), let controller {
                            ScrollView([.horizontal, .vertical]) {
                                DeviceFrame(model: model, device: device, controller: controller,
                                            available: proxy.size, compact: compact)
                                    .frame(minWidth: proxy.size.width, minHeight: proxy.size.height)
                            }
                            .scrollIndicators(.automatic)
                        } else {
                            DeviceStateView(model: model, device: device)
                        }
                    }
                }
                .frame(width: proxy.size.width, height: proxy.size.height)
            }
            if let device, device.state.isRunning, !compact {
                ActionBar(model: model, device: device)
            }
        }
        .onAppear(perform: update)
        .onChange(of: device?.state) { update() }
        .onDisappear {
            if let controller {
                controller.stop()
                model.unregister(controller)
            }
        }
    }

    private func update() {
        guard let device = model.store.device(deviceID) else { return }
        if device.state.isRunning && device.supports(.display) {
            let controller = controller ?? DisplayController(deviceID: deviceID, store: model.store)
            self.controller = controller
            model.register(controller)
            controller.start()
        } else if let controller {
            controller.stop()
        }
    }
}

/// Draws the bezel and screen at the current zoom.
struct DeviceFrame: View {
    let model: HubModel
    let device: DeviceSnapshot
    let controller: DisplayController
    let available: CGSize
    let compact: Bool
    @Environment(\.displayScale) private var displayScale
    /// Live pinch magnification; springs back to 1 as the committed zoom animates in, so the two hand off smoothly.
    @GestureState(resetTransaction: Transaction(animation: HubAnimation.zoom)) private var pinch: CGFloat = 1
    /// Rotation animation: the new layout starts turned back (and scaled) to look like the old one, then settles.
    @State private var turnBack: Double = 0
    @State private var turnScale: CGFloat = 1

    private struct Orientation: Equatable {
        var turns: Int?
        var box: CGSize
    }

    var body: some View {
        let pixelSize = controller.frameSize == .zero
            ? CGSize(width: device.displaySize?.width ?? 1080, height: device.displaySize?.height ?? 1920)
            : controller.frameSize
        let showBezel = model.showBezels && !compact
        let bezel: CGFloat = showBezel ? 14 : 0
        let screenSize = screenPointSize(pixelSize: pixelSize, bezel: bezel)
        let shape = controller.shape ?? .uniform(device.screenCornerFraction)
        let screenRadii = showBezel ? shape.radii(for: screenSize) : RectangleCornerRadii()
        ZStack {
            if showBezel {
                if let hinge = shape.hinge {
                    HingeSpine(edge: hinge, screen: screenSize, bezel: bezel)
                        .transition(.opacity)
                }
                let outline = UnevenRoundedRectangle(cornerRadii: shape.radii(for: screenSize, bezel: bezel),
                                                     style: .continuous)
                outline
                    .fill(Color(white: 0.09))
                    .overlay(outline.strokeBorder(Color(white: 0.3), lineWidth: 1.5))
                    .shadow(color: .black.opacity(0.35), radius: 18, y: 8)
            }
            DisplaySurface(controller: controller, model: model,
                           cornerFraction: showBezel ? (shape.corners.min() ?? 0) : 0)
                .frame(width: screenSize.width, height: screenSize.height)
                .clipShape(UnevenRoundedRectangle(cornerRadii: screenRadii, style: .continuous))
                .overlay {
                    if controller.status != .streaming {
                        DisplayStatusOverlay(controller: controller)
                    }
                }
                // Shutter flash when a screenshot is taken.
                .overlay {
                    UnevenRoundedRectangle(cornerRadii: screenRadii, style: .continuous)
                        .fill(.white)
                        .allowsHitTesting(false)
                        .keyframeAnimator(initialValue: 0.0, trigger: model.captureFlashes[device.id] ?? 0) { view, value in
                            view.opacity(value)
                        } keyframes: { _ in
                            LinearKeyframe(0.85, duration: 0.05)
                            CubicKeyframe(0, duration: 0.4)
                        }
                }
                .anchorPreference(key: CaptureAnchorKey.self, value: .bounds) { [CaptureAnchorKey.screen(device.id): $0] }
        }
        .frame(width: screenSize.width + bezel * 2, height: screenSize.height + bezel * 2)
        // A small press, like a shutter, as the screen flashes.
        .keyframeAnimator(initialValue: 1.0, trigger: model.captureFlashes[device.id] ?? 0) { view, value in
            view.scaleEffect(value)
        } keyframes: { _ in
            CubicKeyframe(0.985, duration: 0.08)
            SpringKeyframe(1, duration: 0.35, spring: .bouncy)
        }
        .rotationEffect(.degrees(turnBack))
        .scaleEffect(pinch * turnScale)
        .onChange(of: Orientation(turns: controller.quarterTurns,
                                  box: CGSize(width: screenSize.width + bezel * 2,
                                              height: screenSize.height + bezel * 2))) { old, new in
            animateTurn(from: old, to: new)
        }
        .padding(compact ? 0 : 24)
        .gesture(
            MagnifyGesture()
                .updating($pinch) { value, pinch, _ in pinch = value.magnification }
                .onEnded { value in
                    let current = currentScale(pixelSize: pixelSize)
                    model.adjustZoom(device.id, by: value.magnification, currentScale: current)
                })
    }

    /// Frames arrive already rotated, so turning the device swaps the layout at once. Draw the new layout turned
    /// back to the old orientation and size, then animate it to rest, so the device appears to turn.
    private func animateTurn(from old: Orientation, to new: Orientation) {
        guard let from = old.turns, let to = new.turns, from != to,
              old.box.width > 0, new.box.width > 0 else { return }
        var delta = ((to - from) % 4 + 4) % 4     // counter-clockwise quarter turns
        if delta == 3 { delta = -1 }
        // The new image is the old one turned counter-clockwise; turning it clockwise by the same amount matches it.
        let matchedWidth = delta % 2 == 0 ? new.box.width : new.box.height
        var start = Transaction()
        start.disablesAnimations = true
        withTransaction(start) {
            turnBack = Double(delta) * 90
            turnScale = old.box.width / matchedWidth
        }
        // Next run loop, so the start state is drawn before the animation begins.
        DispatchQueue.main.async {
            withAnimation(HubAnimation.rotation) {
                turnBack = 0
                turnScale = 1
            }
        }
    }

    private func currentScale(pixelSize: CGSize) -> Double {
        let size = screenPointSize(pixelSize: pixelSize, bezel: 0)
        return size.width / max(pixelSize.width, 1)
    }

    /// Screen size in points for the zoom mode.
    private func screenPointSize(pixelSize: CGSize, bezel: CGFloat) -> CGSize {
        switch model.zoom(for: device.id) {
        case .fit:
            let padding: CGFloat = compact ? 0 : 48
            let width = max(available.width - padding - bezel * 2, 50)
            let height = max(available.height - padding - bezel * 2, 50)
            let scale = min(width / pixelSize.width, height / pixelSize.height)
            return CGSize(width: pixelSize.width * scale, height: pixelSize.height * scale)
        case .actual:
            return CGSize(width: pixelSize.width / displayScale, height: pixelSize.height / displayScale)
        case .physical:
            let dpi = device.displayDPI ?? 420
            let pointsPerInch = Self.hostPointsPerInch
            // Frame pixels may be downscaled from the device's native resolution.
            let native = device.displaySize.map { max($0.width, $0.height) } ?? max(pixelSize.width, pixelSize.height)
            let ratio = native / max(pixelSize.width, pixelSize.height)
            let scale = pointsPerInch / dpi * ratio
            return CGSize(width: pixelSize.width * scale, height: pixelSize.height * scale)
        case .scale(let scale):
            return CGSize(width: pixelSize.width * scale, height: pixelSize.height * scale)
        }
    }

    /// Points per physical inch on the main display.
    static var hostPointsPerInch: Double {
        guard let screen = NSScreen.main,
              let number = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? CGDirectDisplayID
        else { return 110 }
        let millimeters = CGDisplayScreenSize(number)
        guard millimeters.width > 0 else { return 110 }
        return screen.frame.width / (millimeters.width / 25.4)
    }
}

struct DisplayStatusOverlay: View {
    let controller: DisplayController

    var body: some View {
        ZStack {
            Color.black.opacity(0.6)
            switch controller.status {
            case .failed(let message):
                VStack(spacing: 10) {
                    Image(systemName: "exclamationmark.triangle").font(.largeTitle)
                    Text("Problem showing device display.").font(.headline)
                    Text(message).font(.caption).multilineTextAlignment(.center).padding(.horizontal)
                    Button("Retry") { controller.retry() }.buttonStyle(.glass)
                }
                .foregroundStyle(.white)
            default:
                VStack(spacing: 8) {
                    ProgressView().controlSize(.large).tint(.white)
                    Text("Connecting display…").foregroundStyle(.white).font(.callout)
                }
            }
        }
    }
}

/// What the canvas shows when the device's screen isn't available.
struct DeviceStateView: View {
    let model: HubModel
    let device: DeviceSnapshot

    var body: some View {
        let activity = model.store.activities[device.id]
        VStack(spacing: 14) {
            Image(systemName: device.formFactor.systemImage)
                .font(.system(size: 96, weight: .thin))
                .foregroundStyle(.tint)
            Text(device.name).font(.title2.weight(.semibold))
            Text(device.osDescription).foregroundStyle(.secondary)
            switch device.state {
            case .shutdown:
                if let activity {
                    ProgressView(activity + "…")
                } else if device.supports(.start) {
                    Button("Start") { model.start([device.id]) }
                        .buttonStyle(.glassProminent)
                        .controlSize(.large)
                        .keyboardShortcut(.defaultAction)
                }
            case .booting:
                ProgressView("Starting…")
            case .shuttingDown:
                ProgressView("Shutting Down…")
            case .booted:
                Text("This device doesn't support viewing its screen.").foregroundStyle(.secondary)
            case .unauthorized:
                StateMessage(icon: "lock.shield", title: "Allow USB Debugging",
                             message: "Unlock \(device.name) and accept the “Allow USB debugging?” prompt to use it.")
            case .offline:
                StateMessage(icon: "bolt.horizontal.circle", title: "\(device.name) Is Offline",
                             message: "Reconnect the device, or restart it if it doesn't come back.")
            case .recovery, .bootloader, .sideload:
                StateMessage(icon: "wrench.and.screwdriver", title: device.state.title,
                             message: "The device is in \(device.state.title.lowercased()). Restart it normally to use it.")
            case .error(let message):
                StateMessage(icon: "exclamationmark.triangle", title: "Device Error", message: message)
            }
        }
        .padding(40)
    }
}

struct StateMessage: View {
    let icon: String
    let title: String
    let message: String
    var body: some View {
        VStack(spacing: 6) {
            Label(title, systemImage: icon).font(.headline)
            Text(message).foregroundStyle(.secondary).multilineTextAlignment(.center).frame(maxWidth: 360)
        }
    }
}

/// Banners above the canvas: keyboard capture, recording, route playback, operations.
struct CanvasBanners: View {
    let model: HubModel
    let deviceID: DeviceID

    var body: some View {
        GlassEffectContainer(spacing: 6) {
        VStack(spacing: 6) {
            if let activity = model.store.activities[deviceID], model.store.device(deviceID)?.state.isRunning == true {
                Banner(icon: "hourglass", text: activity + "…", tint: .blue)
            }
            if model.keyboardCapture {
                Banner(icon: "keyboard", text: "Capturing Keyboard — hold Escape to stop", tint: .purple)
            }
            if model.recordingDevices.contains(deviceID) {
                Banner(icon: "record.circle", text: "Recording Screen", tint: .red) {
                    Button("Stop") { model.toggleRecording(of: [deviceID]) }.buttonStyle(.glass).controlSize(.small)
                }
            }
            if model.store.routesPlaying.contains(deviceID) {
                Banner(icon: "location.fill", text: "Playing GPX Route", tint: .green) {
                    Button("Stop") { model.store.stopRoute(on: [deviceID]) }.buttonStyle(.glass).controlSize(.small)
                }
            }
        }
        }
        .padding(.horizontal)
        .padding(.top, 6)
    }
}

struct Banner<Accessory: View>: View {
    let icon: String
    let text: String
    let tint: Color
    @ViewBuilder var accessory: Accessory

    init(icon: String, text: String, tint: Color, @ViewBuilder accessory: () -> Accessory = { EmptyView() }) {
        self.icon = icon
        self.text = text
        self.tint = tint
        self.accessory = accessory()
    }

    var body: some View {
        HStack {
            Image(systemName: icon).foregroundStyle(tint)
            Text(text).font(.callout)
            Spacer()
            accessory
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 6)
        .glassEffect(.regular.tint(tint.opacity(0.25)), in: .rect(cornerRadius: 12))
    }
}

struct ToastStack: View {
    let model: HubModel
    var body: some View {
        GlassEffectContainer(spacing: 8) {
        VStack(spacing: 8) {
            ForEach(model.toasts) { toast in
                HStack(spacing: 10) {
                    Image(systemName: "checkmark.circle.fill").foregroundStyle(.green)
                    Text(toast.title)
                    if let url = toast.fileURL {
                        Button("Show in Finder") { NSWorkspace.shared.activateFileViewerSelecting([url]) }
                            .buttonStyle(.link)
                    }
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 8)
                .glassEffect(.regular, in: .capsule)
                .transition(.move(edge: .bottom).combined(with: .opacity))
            }
        }
        }
        .padding(.bottom, 64)
        .animation(.spring, value: model.toasts)
    }
}

/// Floating previews of new screenshots, like macOS's screenshot thumbnail: copy, save, drag out or dismiss.
struct ScreenshotPreviewStack: View {
    let model: HubModel
    var compact = false

    var body: some View {
        GlassEffectContainer(spacing: 10) {
            VStack(alignment: .trailing, spacing: 10) {
                ForEach(model.screenshotPreviews) { preview in
                    ScreenshotPreviewCard(model: model, preview: preview, compact: compact)
                        // The image flies in on its own; the card fades in around it and slides away when done.
                        .transition(.asymmetric(
                            insertion: .opacity,
                            removal: .move(edge: .trailing).combined(with: .opacity)))
                }
            }
        }
        .padding(.trailing, 16)
        .padding(.bottom, compact ? 16 : 64)   // clear of the action bar
    }
}

struct ScreenshotPreviewCard: View {
    let model: HubModel
    let preview: ScreenshotPreview
    var compact = false
    @State private var hovering = false

    var body: some View {
        let side: CGFloat = compact ? 110 : 150
        let aspect = CGFloat(preview.image.width) / CGFloat(max(preview.image.height, 1))
        let size = aspect < 1 ? CGSize(width: side * aspect, height: side) : CGSize(width: side, height: side / aspect)
        VStack(spacing: 8) {
            Image(decorative: preview.image, scale: 1)
                .resizable()
                .interpolation(.high)
                .frame(width: size.width, height: size.height)
                .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                .shadow(color: .black.opacity(0.25), radius: 4, y: 2)
                .opacity(model.flyingPreviews.contains(preview.id) ? 0 : 1)
                .anchorPreference(key: CaptureAnchorKey.self, value: .bounds) { [AnyHashable(preview.id): $0] }
                .onDrag {
                    if let file = preview.dragFile, let provider = NSItemProvider(contentsOf: file) { return provider }
                    return NSItemProvider(object: NSImage(cgImage: preview.image, size: .zero))
                }
                .help("Drag into Finder or another app")
                .accessibilityLabel("Screenshot of \(preview.device.name)")
            HStack(spacing: 6) {
                Button { model.copy(preview) } label: { Label("Copy", systemImage: "doc.on.doc") }
                Button { model.save(preview) } label: { Label("Save…", systemImage: "square.and.arrow.down") }
            }
            .buttonStyle(.glass)
            .controlSize(.small)
            .labelStyle(.titleAndIcon)
        }
        .padding(10)
        .glassEffect(.regular, in: .rect(cornerRadius: 16))
        .overlay(alignment: .topLeading) {
            Button { model.dismiss(preview) } label: {
                Image(systemName: "xmark.circle.fill")
                    .font(.system(size: 18))
                    .symbolRenderingMode(.palette)
                    .foregroundStyle(.white, .black.opacity(0.6))
            }
            .buttonStyle(.plain)
            .help("Discard Screenshot")
            .accessibilityLabel("Discard Screenshot")
            .offset(x: -7, y: -7)
            .opacity(hovering ? 1 : 0.75)
        }
        .onHover { hovering = $0 }
    }
}

/// Where device screens and screenshot thumbnails are, so a new screenshot can fly from one to the other.
struct CaptureAnchorKey: PreferenceKey {
    static var defaultValue: [AnyHashable: Anchor<CGRect>] { [:] }
    static func reduce(value: inout [AnyHashable: Anchor<CGRect>], nextValue: () -> [AnyHashable: Anchor<CGRect>]) {
        value.merge(nextValue()) { $1 }
    }
    static func screen(_ id: DeviceID) -> AnyHashable { AnyHashable("screen:" + id.rawValue) }
}

/// Draws each new screenshot leaving the device screen and shrinking into its preview card.
struct ScreenshotFlights: ViewModifier {
    let model: HubModel

    func body(content: Content) -> some View {
        content.overlayPreferenceValue(CaptureAnchorKey.self) { anchors in
            GeometryReader { proxy in
                ForEach(model.screenshotPreviews.filter { model.flyingPreviews.contains($0.id) }) { preview in
                    if let thumbnail = anchors[AnyHashable(preview.id)] {
                        FlyingScreenshot(
                            image: preview.image,
                            from: anchors[CaptureAnchorKey.screen(preview.device.id)].map { proxy[$0] },
                            to: proxy[thumbnail],
                            cornerFraction: preview.device.screenCornerFraction
                        ) { model.finishFlight(preview.id) }
                    }
                }
            }
            .allowsHitTesting(false)
        }
    }
}

struct FlyingScreenshot: View {
    let image: CGImage
    let from: CGRect?
    let to: CGRect
    let cornerFraction: Double
    let onLanded: () -> Void
    @State private var landed = false

    var body: some View {
        let rect = landed ? to : (from ?? to)
        let radius = landed ? 8 : min(rect.width, rect.height) * cornerFraction
        Image(decorative: image, scale: 1)
            .resizable()
            .interpolation(.high)
            .clipShape(RoundedRectangle(cornerRadius: radius, style: .continuous))
            .shadow(color: .black.opacity(landed ? 0.25 : 0.45), radius: landed ? 4 : 18, y: landed ? 2 : 10)
            .frame(width: rect.width, height: rect.height)
            .position(x: rect.midX, y: rect.midY)
            .onAppear {
                guard from != nil else { onLanded(); return }
                // Let the flash play on the screen, then fly; the start position is drawn first.
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.12) {
                    withAnimation(.spring(duration: 0.55, bounce: 0.18)) {
                        landed = true
                    } completion: {
                        onLanded()
                    }
                }
            }
    }
}

extension ScreenShape {
    /// Corner radii in points for a screen of `size`. With a `bezel`, the radii of the frame's outer edge: grown by the
    /// bezel, except where the hinge is, which stays nearly square the way a folding phone's spine is.
    func radii(for size: CGSize, bezel: CGFloat = 0) -> RectangleCornerRadii {
        let short = min(size.width, size.height)
        func radius(_ index: Int) -> CGFloat {
            let inner = corners[index] * short
            guard bezel > 0 else { return inner }
            return isHingeCorner(index) ? inner * 0.5 : inner + bezel
        }
        return RectangleCornerRadii(topLeading: radius(0), bottomLeading: radius(3), bottomTrailing: radius(2),
                                    topTrailing: radius(1))
    }
}

/// The spine of a folding phone, along its hinge edge just outside the bezel.
struct HingeSpine: View {
    let edge: ScreenShape.Edge
    let screen: CGSize
    let bezel: CGFloat

    var body: some View {
        let thickness = max(3, bezel * 0.5)
        let vertical = edge == .leading || edge == .trailing
        let length = (vertical ? screen.height : screen.width) + bezel * 1.4
        let outward = bezel * 0.25 + thickness / 2
        RoundedRectangle(cornerRadius: thickness / 2, style: .continuous)
            .fill(Color(white: 0.24))
            .overlay(RoundedRectangle(cornerRadius: thickness / 2, style: .continuous)
                .strokeBorder(Color(white: 0.36), lineWidth: 1))
            .frame(width: vertical ? thickness : length, height: vertical ? length : thickness)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: alignment)
            .offset(x: edge == .leading ? -outward : edge == .trailing ? outward : 0,
                    y: edge == .top ? -outward : edge == .bottom ? outward : 0)
    }

    private var alignment: Alignment {
        switch edge {
        case .top: .top
        case .trailing: .trailing
        case .bottom: .bottom
        case .leading: .leading
        }
    }
}
