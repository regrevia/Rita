import SwiftUI
import CoreImage.CIFilterBuiltins

struct PhonePairingView: View {
    let store: AppStore
    @State private var code: NSImage?
    @State private var removing: DeviceLink?
    @State private var editing: DeviceLink?
    @State private var name = ""

    private func label(_ device: DeviceLink) -> String {
        device.deviceName.isEmpty ? L10n.pick("设备", "Device") + " \(device.slot + 1)" : device.deviceName
    }

    var body: some View {
        let hub = store.phone
        VStack(spacing: 12) {
            HStack {
                Text(L10n.pick("移动设备", "Mobile devices")).font(.headline)
                Spacer()
                Text(L10n.pick("已绑定 \(hub.devices.count) 台，最多 \(MobileDevices.limit) 台", "\(hub.devices.count) of \(MobileDevices.limit)")).font(.caption).monospacedDigit().foregroundStyle(.secondary)
            }
            ForEach(hub.devices, id: \.slot) { device in
                HStack {
                    Image(systemName: "iphone.and.ipad")
                    Text(label(device)).lineLimit(2).help(label(device))
                    Spacer()
                    Text(device.connected ? L10n.pick("已连接", "Connected") : L10n.pick("离线", "Offline"))
                        .foregroundStyle(.secondary)
                    RitaIconButton("pencil", help: L10n.pick("重命名设备", "Rename device")) {
                        name = device.deviceName
                        editing = device
                    }
                    RitaIconButton("minus.circle", help: L10n.pick("解除配对", "Unpair")) { removing = device }
                }
            }
            if hub.problem {
                Text(L10n.pick("无法保存配对，请检查钥匙串", "Check Keychain access")).foregroundStyle(.red)
            }
            if hub.restoring {
                ProgressView().controlSize(.small)
            } else if hub.needsUnlock {
                Button(L10n.pick("连接或恢复配对", "Connect or restore pairing")) {
                    Task { await connect() }
                }
            } else if hub.pairing, let code {
                Image(nsImage: code).interpolation(.none).resizable().frame(width: 205, height: 205)
                    .padding(12).background(.white, in: RoundedRectangle(cornerRadius: 14))
                    .accessibilityLabel(L10n.pick("用移动端 Rita 扫码", "Scan with Rita on your device"))
                Button(L10n.pick("取消", "Cancel")) { hub.cancelPairing() }
            } else if hub.canAdd {
                Button(L10n.pick("添加设备", "Add device")) { invite() }
            }
            if hub.paired {
                if let thread = store.threads.first(where: { $0.id == store.mobileThread }) {
                    Text(thread.title).lineLimit(1)
                }
                if store.selectedThreadID != nil && store.mobileThread != store.selectedThreadID {
                    Button(L10n.pick("共享当前会话", "Share current chat")) {
                        Task { await store.shareCurrentThread() }
                    }
                }
            }
        }
        .padding(18).frame(width: 340)
        .task { if !hub.needsUnlock && !hub.paired { await connect() } }
        .onChange(of: hub.pairing) { _, active in if !active { code = nil } }
        .onDisappear { if code != nil { hub.cancelPairing() } }
        .alert(L10n.pick("重命名设备", "Rename device"), isPresented: Binding(
            get: { editing != nil }, set: { if !$0 { editing = nil } }
        ), presenting: editing) { device in
            TextField(device.reportedName, text: $name)
            Button(L10n.pick("取消", "Cancel"), role: .cancel) {}
            Button(L10n.pick("保存", "Save")) {
                if device.paired { device.updateName(name, asAlias: true) }
            }
        } message: { _ in
            Text(L10n.pick("留空恢复设备上报的名称", "Leave blank to use the name reported by the device."))
        }
        .alert(L10n.pick("解除设备配对？", "Unpair device?"), isPresented: Binding(
            get: { removing != nil }, set: { if !$0 { removing = nil } }
        ), presenting: removing) { device in
            Button(L10n.pick("取消", "Cancel"), role: .cancel) {}
            Button(L10n.pick("解除配对", "Unpair"), role: .destructive) { Task { await device.unpair() } }
        } message: { device in
            Text(label(device))
        }
    }

    private func connect() async {
        await store.phone.restoreFromDisk(interactive: true)
        if !Task.isCancelled && !store.phone.paired { invite() }
    }

    private func invite() {
        guard let key = store.bindPhone() else { return }
        let qr = CIFilter.qrCodeGenerator()
        qr.message = Data(key.code.utf8)
        if let image = qr.outputImage, let cg = CIContext().createCGImage(image, from: image.extent) {
            code = NSImage(cgImage: cg, size: image.extent.size)
        }
    }
}
