// SPDX-License-Identifier: GPL-3.0-or-later

#if targetEnvironment(macCatalyst)
import CoreImage.CIFilterBuiltins
import SwiftUI

/// Settings' sections on a Mac, after the model: this Mac (pairing devices with it, its helper in
/// Login Items, Stop Serving), the devices paired with it, the other Mac it uses, and Tailscale.
struct MacSections: View {
    @Environment(Engine.self) private var engine
    @State private var server = MacServer.shared
    @State private var unpairing: MacServer.PairedDevice?
    @State private var problem: String?

    private var serving: Bool { !(server.status?.catalog?.current ?? "").isEmpty }

    var body: some View {
        Group {
            Section {
                NavigationLink(value: SettingsPage.pairDevice) {
                    Label("Pair a Device…", systemImage: "qrcode")
                }
                .disabled(server.state != .running)
                if server.state == .needsApproval {
                    Button("Open Login Items…", systemImage: "gearshape") { server.openLoginItems() }
                }
                if serving {
                    Button("Stop Serving", systemImage: "stop.circle") {
                        Task {
                            do { try await server.stopServing() } catch { problem = error.localizedDescription }
                        }
                    }
                }
                if let problem {
                    Text(problem).font(.callout).foregroundStyle(.secondary)
                }
            } header: {
                Text("This Mac")
            } footer: {
                Text(footer)
            }

            if MacServer.canServe || !server.devices.isEmpty {
                Section {
                    if server.devices.isEmpty {
                        Text("None yet").foregroundStyle(.secondary)
                    }
                    ForEach(server.devices) { device in
                        LabeledContent {
                            Button("Unpair…") { unpairing = device }
                        } label: {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(device.name)
                                Text(Self.seen(device)).font(.caption).foregroundStyle(.secondary)
                            }
                        }
                    }
                } header: {
                    Text("Paired Devices")
                }
            }

            Section {
                NavigationLink(value: SettingsPage.otherMac) {
                    LabeledContent {
                        Text(engine.mac.isConfigured ? engine.mac.computerName : "Not Paired")
                    } label: {
                        Label("Another Mac", systemImage: "desktopcomputer")
                    }
                }
            } footer: {
                Text("Use the models another Mac runs, beside this Mac's own.")
            }

            Section {
                TailscaleRows(tailnet: Tailnet.shared, route: engine.mac.route)
            } header: {
                Text("Away From Home")
            } footer: {
                Text("Signed in to Tailscale, this Mac reaches your other Macs from anywhere, and your devices reach it.")
            }
        }
        .confirmationDialog(
            "Unpair \(unpairing?.name ?? "")?",
            isPresented: Binding(get: { unpairing != nil }, set: { if !$0 { unpairing = nil } }),
            titleVisibility: .visible, presenting: unpairing
        ) { device in
            Button("Unpair", role: .destructive) { Task { await server.remove(device) } }
        } message: { _ in
            Text("It can't use this Mac until it's paired again.")
        }
    }

    private var footer: String {
        if server.state == .needsApproval { return "Turn Lantern on in Login Items, and this Mac runs its models again." }
        if !MacServer.canServe { return MacServer.whyNot ?? "" }
        return "This Mac runs its model for itself and the devices paired with it, even while Lantern is closed."
    }

    private static func seen(_ device: MacServer.PairedDevice) -> String {
        if let last = device.lastSeen, last > device.paired {
            return "Last used \(last.formatted(.relative(presentation: .named)))"
        }
        return "Paired \(device.paired.formatted(date: .abbreviated, time: .omitted))"
    }
}

/// Pair a Device: a QR code holding a `lantern://pair` link (this Mac's addresses, its
/// certificate's fingerprint and a one-time code) for an iPhone's or iPad's camera, and a code to
/// type instead (on another Mac, or without a camera), which the device proves to this Mac found by
/// Bonjour. Each works once, for ten minutes; the device that pairs is shown when it does.
struct PairDeviceView: View {
    @State private var server = MacServer.shared
    @State private var pairing: MacServer.Pairing?
    @State private var typed: MacServer.Code?
    @State private var failure: String?
    /// The devices when this code was made, to notice the one that pairs with it.
    @State private var before: Set<String> = []
    @State private var copied = false

    private var newlyPaired: MacServer.PairedDevice? {
        guard pairing != nil else { return nil }
        return server.devices.first { !before.contains($0.id) }
    }

    var body: some View {
        ScrollView {
            VStack(spacing: 14) {
                if let device = newlyPaired { paired(device) } else { code }
            }
            .padding(.horizontal, 48)
            .padding(.vertical, 24)
            .frame(maxWidth: .infinity)
        }
        .navigationTitle("Pair a Device")
        .navigationBarTitleDisplayMode(.inline)
        .task { await makeCode() }
    }

    @ViewBuilder private var code: some View {
        Text("On your iPhone or iPad, point the camera at the code, or type the code below in Lantern under Settings › Connections.")
            .multilineTextAlignment(.center)
            .foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)
        ZStack {
            RoundedRectangle(cornerRadius: 14, style: .continuous).fill(.white)
            if let pairing, let image = Self.qr(pairing.link) {
                Image(uiImage: image)
                    .interpolation(.none)
                    .resizable()
                    .scaledToFit()
                    .padding(12)
                    .accessibilityLabel("QR code for pairing")
            } else if let failure {
                Text(failure).foregroundStyle(.secondary).multilineTextAlignment(.center).padding()
            } else {
                ProgressView()
            }
        }
        .frame(width: 200, height: 200)
        .overlay {
            RoundedRectangle(cornerRadius: 14, style: .continuous).strokeBorder(Color.primary.opacity(0.1))
        }
        if let typed {
            VStack(spacing: 4) {
                Text("Or type this code").font(.callout).foregroundStyle(.secondary)
                Text(typed.code)
                    .font(.system(size: 30, weight: .semibold, design: .monospaced))
                    .tracking(3)
                    .textSelection(.enabled)
                    .accessibilityLabel(typed.code.map(String.init).joined(separator: " "))
            }
            .padding(.top, 6)
        }
        if let pairing {
            TimelineView(.periodic(from: .now, by: 1)) { context in
                if context.date < pairing.expires {
                    Text("Each works once, for one device, until \(pairing.expires.formatted(date: .omitted, time: .shortened)).")
                        .font(.callout).foregroundStyle(.secondary)
                } else {
                    Button("These have expired. Make New Ones") { Task { await makeCode() } }
                }
            }
            HStack(spacing: 10) {
                Button(copied ? "Copied" : "Copy Link", systemImage: copied ? "checkmark" : "doc.on.doc") {
                    UIPasteboard.general.string = pairing.link
                    copied = true
                }
                if let url = URL(string: pairing.link) {
                    ShareLink(item: url) { Label("Send…", systemImage: "square.and.arrow.up") }
                }
                Button("New Codes") { Task { await makeCode() } }
            }
            .padding(.top, 4)
        }
    }

    private func paired(_ device: MacServer.PairedDevice) -> some View {
        VStack(spacing: 12) {
            Image(systemName: "checkmark.circle.fill")
                .font(.system(size: 48))
                .foregroundStyle(.green)
                .symbolEffect(.bounce, value: device.id)
                .accessibilityHidden(true)
            Text("\(device.name) Is Paired").font(.title2.weight(.semibold))
            Text("Its chats are encrypted all the way to this Mac.")
                .multilineTextAlignment(.center)
                .foregroundStyle(.secondary)
            Button("Pair Another") { Task { await makeCode() } }
                .padding(.top, 4)
        }
        .padding(.vertical, 40)
    }

    private func makeCode() async {
        failure = nil
        copied = false
        before = Set(server.devices.map(\.id))
        do {
            async let link = server.newPairing()
            async let code = try? server.newCode()
            pairing = try await link
            typed = await code
        } catch {
            pairing = nil
            typed = nil
            failure = "Lantern couldn't make a code: the bridge isn't running yet."
        }
    }

    private static func qr(_ text: String) -> UIImage? {
        let filter = CIFilter.qrCodeGenerator()
        filter.message = Data(text.utf8)
        filter.correctionLevel = "M"
        guard let output = filter.outputImage,
              let image = CIContext().createCGImage(output, from: output.extent) else { return nil }
        return UIImage(cgImage: image)
    }
}
#endif
