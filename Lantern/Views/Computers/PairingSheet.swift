// SPDX-License-Identifier: GPL-3.0-or-later

import SwiftUI

/// Pairing with a Mac, from its QR code's link (`lantern://pair`) or a code typed here: connects,
/// gets this device's token, saves the Mac, and says so, including whether it answers away from
/// home (with Sign in with Tailscale when the Mac is on a tailnet and this device isn't). A link
/// opened from outside Lantern asks first (`asksFirst`): any web page or message can hold one, and
/// pairing hands this device's chats to that Mac, in place of the one it has.
struct PairingSheet: View {
    let request: Request
    /// Passed in, not read from the environment: a sheet from the Mac's Settings window crashed
    /// looking for it there (2.1.4).
    let mac: MacLink
    @Environment(\.dismiss) private var dismiss
    @Environment(\.openURL) private var openURL
    @State private var phase: Phase

    init(offer: PairOffer, mac: MacLink, asksFirst: Bool = false) {
        request = .link(offer)
        self.mac = mac
        _phase = State(initialValue: asksFirst ? .asking : .pairing)
    }
    init(code: String, bridges: [MacPairing.Advertised], mac: MacLink) {
        request = .code(code, bridges)
        self.mac = mac
        _phase = State(initialValue: .pairing)
    }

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
        case asking
        case pairing
        case paired(name: String, onTailnet: Bool)
        case failed(String)
    }

    private var name: String {
        if case .link(let offer) = request {  // the link's own word, on one line
            return String(offer.name.components(separatedBy: .controlCharacters.union(.newlines)).joined(separator: " ").prefix(60))
        }
        return "your Mac"
    }

    private var address: String? {
        if case .link(let offer) = request { return offer.addresses.first.map { String($0.prefix(80)) } }
        return nil
    }

    var body: some View {
        NavigationStack {
            // Scrolls rather than cutting a line short, at large text sizes and on small screens.
            ScrollView {
                VStack(spacing: 16) {
                    switch phase {
                    case .asking:
                        Image(systemName: "desktopcomputer").font(.system(size: 50)).foregroundStyle(.tint)
                            .accessibilityHidden(true)
                        Text("Pair with “\(name)”?").font(.title2.weight(.semibold)).multilineTextAlignment(.center)
                        // The name is whatever the link says; the address is where it leads.
                        if let address { Text(address).font(.subheadline.monospaced()).foregroundStyle(.secondary) }
                        Text(warning).multilineTextAlignment(.center).foregroundStyle(.secondary)
                        Button { phase = .pairing } label: {
                            Text("Pair").fontWeight(.semibold).frame(maxWidth: 280).modifier(ProminentLabel())
                }
                    .buttonStyle(.borderedProminent)
                    .buttonBorderShape(.capsule)
                    .controlSize(.large)
                    .padding(.top, 4)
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
                }
                .padding(28)
                .frame(maxWidth: .infinity)
            }
            .defaultScrollAnchor(.center)
            .scrollBounceBehavior(.basedOnSize)
            .toolbar {
                if case .asking = phase {
                    ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
                } else if !isPairing {
                    ToolbarItem(placement: .confirmationAction) { DoneButton { dismiss() } }
                }
            }
        }
        .presentationDetents([.medium, .large])
        .interactiveDismissDisabled(isPairing)
        .task(id: isPairing) { if isPairing { await pair() } }
        .onChange(of: Tailnet.shared.state) { _, state in
            if case .needsLogin(let url) = state { openURL(url) }
        }
    }

    private var isPairing: Bool { if case .pairing = phase { true } else { false } }

    /// What pairing means, for a link that came from outside.
    private var warning: String {
        let asks = "Only pair if you're scanning the code on your own Mac. It answers your chats, so it can read them."
        return mac.isConfigured ? asks + " It takes the place of \(mac.computerName)." : asks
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
