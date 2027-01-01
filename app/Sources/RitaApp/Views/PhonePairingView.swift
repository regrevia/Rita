import SwiftUI
import CoreImage.CIFilterBuiltins

struct PhonePairingView: View {
    let store: AppStore
    @State private var code: NSImage?

    var body: some View {
        VStack(spacing: 12) {
            Text(L10n.pick("连接 iPhone", "Connect iPhone")).font(.headline)
            if store.phone.needsUnlock {
                Button(L10n.pick("连接或恢复配对", "Connect or restore pairing")) {
                    Task { await connect() }
                }
            } else if store.phone.problem {
                Text(L10n.pick("无法保存配对，请检查钥匙串", "Check Keychain access")).foregroundStyle(.red)
            } else if store.phone.connected {
                Label(L10n.pick("已连接", "Connected"), systemImage: "checkmark.circle")
            } else if store.phone.paired {
                Label(L10n.pick("已配对，等待连接", "Paired, waiting for connection"), systemImage: "iphone")
            } else if store.phone.pairing, let code {
                Image(nsImage: code).interpolation(.none).resizable().frame(width: 205, height: 205)
                    .padding(16).background(.white, in: RoundedRectangle(cornerRadius: 14))
                    .accessibilityLabel(L10n.pick("用 iPhone 版 Rita 扫码", "Scan with Rita on iPhone"))
            }
            if store.phone.paired {
                if let thread = store.threads.first(where: { $0.id == store.mobileThread }) {
                    Text(thread.title).lineLimit(1)
                }
                if store.selectedThreadID != nil && store.mobileThread != store.selectedThreadID {
                    Button(L10n.pick("共享当前会话", "Share current chat")) {
                        Task { await store.shareCurrentThread() }
                    }
                }
                Button(L10n.pick("解除配对", "Unpair"), role: .destructive) {
                    Task { await store.phone.unpair() }
                }
            } else if !store.phone.pairing && code != nil {
                Text(L10n.pick("二维码已过期，请重新打开", "Reopen to refresh the code"))
            }
        }
        .padding(18).frame(width: 280)
        .task { if !store.phone.needsUnlock { await connect() } }
        .onChange(of: store.phone.paired) { _, paired in if paired { code = nil } }
        .onDisappear { if code != nil { store.phone.cancelPairing() } }
    }

    private func connect() async {
        await store.phone.restoreFromDisk(interactive: true)
        if !Task.isCancelled, !store.phone.needsUnlock, let key = store.bindPhone() {
            let qr = CIFilter.qrCodeGenerator()
            qr.message = Data(key.code.utf8)
            if let image = qr.outputImage, let cg = CIContext().createCGImage(image, from: image.extent) {
                code = NSImage(cgImage: cg, size: image.extent.size)
            }
        }
    }
}
