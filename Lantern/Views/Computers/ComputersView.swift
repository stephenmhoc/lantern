// SPDX-License-Identifier: GPL-3.0-or-later

import SwiftUI

/// Settings › Connections on iPhone and iPad (on a Mac, Connections › Another Mac): the paired Mac, whose models this device can use through Lantern's bridge. What
/// it is, whether it answers and how Lantern reaches it, and the way to unpair. Without one it's the
/// pairing page (`AddComputerView`). It checks the Mac while open, and only then: nothing here
/// runs at launch.
struct ComputersView: View {
    @Environment(MacLink.self) private var mac
    @Environment(\.colorScheme) private var colorScheme
    @AppStorage(MacLink.lanKey) private var lanHost = MacLink.defaultLAN
    @AppStorage(MacLink.tailnetKey) private var tailnetHost = MacLink.defaultTailnet
    @AppStorage(MacLink.computerNameKey) private var storedName = ""
    @State private var confirmingRemove = false
    @State private var pairing: PairingSheet.Request?

    /// A Mac is set up once this device is paired with its bridge.
    private var configured: Bool {
        MacPairing.isPaired && (MacLink.normalized(lanHost) != nil || MacLink.normalized(tailnetHost) != nil)
    }
    private var name: String { MacLink.computerName(stored: storedName, lan: lanHost, tailnet: tailnetHost) }

    var body: some View {
        Group {
            if configured { page } else { AddComputerView(pairing: $pairing) }
        }
        // Here, not on AddComputerView: that page goes as soon as pairing succeeds.
        .sheet(item: $pairing) { request in
            switch request {
            case .link(let offer): PairingSheet(offer: offer, mac: mac)
            case .code(let code, let bridges): PairingSheet(code: code, bridges: bridges, mac: mac)
            }
        }
        .navigationTitle(Device.isMac ? "Another Mac" : "Connections")
        .navigationBarTitleDisplayMode(.inline)
    }

    private var page: some View {
        List {
            Section {
                VStack(spacing: 12) {
                    Image(systemName: "desktopcomputer")
                        .font(.system(size: 36, weight: .medium))
                        .foregroundStyle(.tint)
                        .frame(width: 88, height: 88)
                        .background(.tint.opacity(colorScheme == .dark ? 0.18 : 0.12), in: .circle)
                        .accessibilityHidden(true)
                    Text(name).font(.title.bold()).multilineTextAlignment(.center)
                    HStack(spacing: 6) {
                        Circle().fill(statusColor).frame(width: 8, height: 8).accessibilityHidden(true)
                        Text(Self.status(of: mac.route))
                    }
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity)
                .accessibilityElement(children: .combine)
                .listRowBackground(Color.clear)
                .listRowInsets(EdgeInsets(top: 8, leading: 16, bottom: 0, trailing: 16))
            }

            Section {
                NavigationLink(value: SettingsPage.models) {
                    LabeledContent("Running", value: mac.modelName.isEmpty ? "No Model" : ModelSelection.shared.title(of: .pairedMac))
                }
            } footer: {
                Text("Pick its models in Settings › Models. Chats with it are encrypted from this \(Device.name) to \(name).")
            }

            Section {
                LabeledContent("At Home", value: MacLink.normalized(lanHost) == nil ? "Not Set Up" : "Your Network")
                TailscaleRows(tailnet: Tailnet.shared, route: mac.route)
            } header: {
                Text("How Lantern Reaches It")
            } footer: {
                Text("At home Lantern uses your own network, which works with the internet down. Away from home it uses your tailnet.")
            }

            Section {
                Button("Unpair \(name)", role: .destructive) { confirmingRemove = true }
            } footer: {
                Text(Device.isMac ? "To use another Mac instead, unpair this one, then enter the other's code."
                     : "To use another Mac instead, scan its pairing code with the camera.")
            }
        }
        .confirmationDialog("Unpair \(name)?", isPresented: $confirmingRemove, titleVisibility: .visible) {
            Button("Unpair", role: .destructive) { mac.removeComputer() }
        } message: {
            Text(Device.isMac ? "Lantern forgets how to reach it. Your chats stay, and carry on with this Mac's own model."
                 : "Lantern forgets how to reach it. Your chats stay, and carry on with this \(Device.name)'s model.")
        }
        // Checks while the page is open, and again when its addresses change.
        .task(id: "\(lanHost)\n\(tailnetHost)") { await mac.resolve() }
    }

    /// "Connected at home", "Connected over your tailnet", "Looking for it…", "Not reachable right now".
    static func status(of route: MacLink.Route) -> String {
        switch route {
        case .unknown, .checking: "Looking for it…"
        case .unreachable: "Not reachable right now"
        case .lan: "Connected at home"
        case .tailnet(_, let viaApp): viaApp ? "Connected through the Tailscale app" : "Connected over your tailnet"
        }
    }

    private var statusColor: Color {
        switch mac.route {
        case .lan, .tailnet: .green
        case .unreachable: .orange
        default: .secondary
        }
    }
}

/// Lantern's own tailnet node, or the Tailscale app's VPN when that's the way it answered.
struct TailscaleRows: View {
    let tailnet: Tailnet
    let route: MacLink.Route
    @Environment(\.openURL) private var openURL

    var body: some View {
        Group {
            if case .tailnet(_, viaApp: true) = route, tailnet.state != .connected {
                LabeledContent("Away From Home", value: "The Tailscale App")
            } else {
                switch tailnet.state {
                case .unavailable:
                    LabeledContent("Away From Home", value: "The Tailscale App")
                case .signedOut, .failed:
                    SignInWithTailscaleButton(tailnet: tailnet)
                    if case .failed(let message) = tailnet.state {
                        Text(message).font(.subheadline).foregroundStyle(.secondary)
                    }
                case .starting:
                    LabeledContent("Away From Home") { HStack { Text("Connecting…"); ProgressView() } }
                case .needsLogin(let url):
                    Button("Open Tailscale Sign-In…") { openURL(url) }.frame(minHeight: 44)
                case .connected:
                    LabeledContent("Away From Home", value: tailnet.account ?? "Your Tailnet")
                    Button("Sign Out of Tailscale", role: .destructive) { Task { await tailnet.signOut() } }
                        .frame(minHeight: 44)
                }
            }
        }
        .onChange(of: tailnet.state) { _, state in
            if case .needsLogin(let url) = state { openURL(url) }
        }
    }
}

/// "Sign in with Tailscale": this device joins your tailnet as its own node (on a Mac, the bridge's),
/// approved once in the browser, so your Mac answers away from home.
struct SignInWithTailscaleButton: View {
    let tailnet: Tailnet
    @State private var starting = false

    var body: some View {
        Button {
            starting = true
            Task {
                await tailnet.signIn()
                starting = false
            }
        } label: {
            HStack(spacing: 10) {
                Image(systemName: "point.3.filled.connected.trianglepath.dotted")
                    .accessibilityHidden(true)
                Text("Sign in with Tailscale")
                Spacer(minLength: 8)
                if starting { ProgressView().controlSize(.small) }
            }
            .frame(minHeight: 44)
            .contentShape(.rect)
        }
        .disabled(starting || tailnet.state == .starting)
    }
}
