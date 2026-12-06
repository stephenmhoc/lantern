// SPDX-License-Identifier: GPL-3.0-or-later

import SwiftUI

/// Pairing with a Mac, from its QR code's link (`lantern://pair`) or a code typed here: connects,
/// gets this device's token, saves the Mac, and says so, including whether it answers away from
/// home (with Sign in with Tailscale when the Mac is on a tailnet and this device isn't).
struct PairingSheet: View {
    let request: Request
    /// Passed in, not read from the environment: a sheet from the Mac's Settings window crashed
    /// looking for it there (2.1.4).
    let mac: MacLink
    @Environment(\.dismiss) private var dismiss
    @Environment(\.openURL) private var openURL
    @State private var phase: Phase = .pairing

    init(offer: PairOffer, mac: MacLink) { request = .link(offer); self.mac = mac }
    init(code: String, bridges: [MacPairing.Advertised], mac: MacLink) { request = .code(code, bridges); self.mac = mac }

    enum Request: Identifiable {
        case link(PairOffer)
        case code(String, [MacPairing.Advertised])
        var id: String {
            switch self {
            case .link(let offer): offer.id
            case .code(let code, _): code
            }
        }
    }

    enum Phase {
        case pairing
        case paired(name: String, onTailnet: Bool)
        case failed(String)
    }

    private var name: String {
        if case .link(let offer) = request { return offer.name }
        return "your Mac"
    }

    var body: some View {
        NavigationStack {
            VStack(spacing: 16) {
                Spacer()
                switch phase {
                case .pairing:
                    ProgressView().controlSize(.large)
                    Text("Pairing with \(name)…").font(.title3.weight(.semibold))
                    Text("Lantern checks it's the Mac that showed the code, then sets up an encrypted connection to it.")
                        .multilineTextAlignment(.center).foregroundStyle(.secondary)
                case .paired(let name, let onTailnet):
                    Image(systemName: "checkmark.circle.fill").font(.system(size: 56)).foregroundStyle(.green)
                        .symbolEffect(.bounce, value: name)
                    Text("Paired with \(name)").font(.title2.weight(.semibold))
                    Text(away(onTailnet: onTailnet)).multilineTextAlignment(.center).foregroundStyle(.secondary)
                    if onTailnet, Tailnet.shared.state != .connected, Tailnet.shared.state != .unavailable {
                        tailnetButton
                    }
                case .failed(let message):
                    Image(systemName: "exclamationmark.triangle.fill").font(.system(size: 50)).foregroundStyle(.orange)
                    Text("Couldn't Pair").font(.title2.weight(.semibold))
                    Text(message).multilineTextAlignment(.center).foregroundStyle(.secondary)
                }
                Spacer()
            }
            .padding(28)
            .frame(maxWidth: .infinity)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    if case .pairing = phase {} else { DoneButton { dismiss() } }
                }
            }
        }
        .presentationDetents([.medium])
        .interactiveDismissDisabled({ if case .pairing = phase { true } else { false } }())
        .task { await pair() }
        .onChange(of: Tailnet.shared.state) { _, state in
            if case .needsLogin(let url) = state { openURL(url) }
        }
    }

    private func pair() async {
        do {
            let paired = switch request {
            case .link(let offer): try await MacPairing.pair(offer, device: Device.pairingName)
            case .code(let code, let bridges): try await MacPairing.pair(code: code, device: Device.pairingName, bridges: bridges)
            }
            mac.configure(name: paired.name, lan: paired.lan, tailnet: paired.tailnet)
            await mac.resolve()
            UINotificationFeedbackGenerator().notificationOccurred(.success)
            phase = .paired(name: paired.name, onTailnet: !paired.tailnet.isEmpty)
        } catch {
            phase = .failed(error.localizedDescription)
        }
    }

    /// How the Mac answers away from home.
    private func away(onTailnet: Bool) -> String {
        guard onTailnet else {
            return "It answers on your home network. To reach it away from home, sign in to Tailscale in Lantern on that Mac and here."
        }
        switch Tailnet.shared.state {
        case .connected: return "It answers at home and, through your tailnet, away from home too."
        case .unavailable: return "It answers at home, and away from home through the Tailscale app on this \(Device.name)."
        default: return "It answers at home. Sign in to Tailscale to reach it away from home too."
        }
    }

    @ViewBuilder private var tailnetButton: some View {
        let tailnet = Tailnet.shared
        if case .needsLogin(let url) = tailnet.state {
            Button("Open Tailscale Sign-In…") { openURL(url) }
                .buttonStyle(.bordered)
                .buttonBorderShape(.capsule)
        } else {
            Button {
                Task { await tailnet.signIn() }
            } label: {
                Label("Sign in with Tailscale", systemImage: "point.3.filled.connected.trianglepath.dotted")
                    .fontWeight(.semibold)
                    .padding(.horizontal, 6)
                    .modifier(ProminentLabel())
            }
            .buttonStyle(.borderedProminent)
            .buttonBorderShape(.capsule)
            .controlSize(.large)
            .disabled(tailnet.state == .starting)
            .padding(.top, 4)
        }
    }
}
