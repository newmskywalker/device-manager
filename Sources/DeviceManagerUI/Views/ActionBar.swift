import DeviceManagerCore
import SwiftUI

/// Buttons under the device: hardware buttons, rotation, capture.
struct ActionBar: View {
    let model: HubModel
    let device: DeviceSnapshot
    @State private var buttons: Set<HardwareButton> = []

    private let primary: [HardwareButton] = [.back, .home, .appSwitch]
    private let secondary: [HardwareButton] = [.power, .volumeDown, .volumeUp, .assistant]
    private let dpad: [HardwareButton] = [.dpadLeft, .dpadUp, .dpadCenter, .dpadDown, .dpadRight, .playPause]

    var body: some View {
        GlassEffectContainer(spacing: 8) {
        HStack(spacing: 4) {
            group(primary)
            Divider().frame(height: 18)
            group(secondary)
            if device.formFactor == .tv {
                Divider().frame(height: 18)
                group(dpad)
            }
            if device.supports(.fold) {
                Divider().frame(height: 18)
                barButton("Open or Close", "rectangle.split.2x1") { model.fold(on: [device.id]) }
            }
            if device.supports(.rotation) {
                Divider().frame(height: 18)
                barButton("Rotate Left", "rotate.left") { model.rotate(left: true, on: [device.id]) }
                barButton("Rotate Right", "rotate.right") { model.rotate(left: false, on: [device.id]) }
            }
            Divider().frame(height: 18)
            barButton("Screenshot", "camera") { model.takeScreenshot(of: [device.id]) }
            let recording = model.recordingDevices.contains(device.id)
            barButton(recording ? "Stop Recording" : "Record Screen", recording ? "stop.circle.fill" : "record.circle") {
                model.toggleRecording(of: [device.id])
            }
            .foregroundStyle(recording ? .red : .primary)
        }
        .buttonStyle(.borderless)
        .padding(.horizontal, 14)
        .padding(.vertical, 8)
        .glassEffect(.regular.interactive(), in: .capsule)
        }
        .padding(.bottom, 12)
        .task(id: device.id) {
            buttons = (try? await model.store.value((any HardwareButtons).self, of: device.id) {
                $0.supportedButtons
            }) ?? []
        }
    }

    @ViewBuilder
    private func group(_ list: [HardwareButton]) -> some View {
        ForEach(list.filter(buttons.contains), id: \.self) { button in
            barButton(button.title, button.systemImage) { model.press(button, on: [device.id]) }
        }
    }

    private func barButton(_ title: String, _ image: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: image).font(.system(size: 15)).frame(width: 30, height: 26)
        }
        .help(title)
        .accessibilityLabel(title)
    }
}
