// SPDX-License-Identifier: GPL-3.0-or-later

import SwiftUI
import UIKit

/// The welcome on first launch: what Lantern is, and one control that downloads the model this
/// device runs best (`CatalogModel.recommended`): get it, its progress with Pause, Resume, Try
/// Again. Other models, and removing them, are in Settings › Models.
struct ModelSetupView: View {
    @Environment(ModelStore.self) private var store
    @Environment(\.dismiss) private var dismiss
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    /// The welcome's points come in one after another.
    @State private var appeared = false

    private var device: String { Device.name }
    private let model = CatalogModel.recommended
    private var state: ModelStore.State { store.state(of: model) }

    var body: some View {
        ScrollView {
            VStack(spacing: 28) {
                hero
                points
            }
            .padding(.horizontal, 24)
            .padding(.top, 56)
            .padding(.bottom, 24)
            .frame(maxWidth: 520)
            .frame(maxWidth: .infinity)
        }
        .scrollBounceBehavior(.basedOnSize)
        .background(Color(.systemGroupedBackground))
        .safeAreaInset(edge: .bottom, spacing: 0) {
            controls
                .padding(.horizontal, 24)
                .padding(.top, 14)
                .padding(.bottom, 16)
                .frame(maxWidth: 520)
                .frame(maxWidth: .infinity)
                .background(.bar)
                .animation(reduceMotion ? nil : .snappy(duration: 0.3), value: phase)
        }
        .onChange(of: state == .ready) { _, ready in
            if ready {
                ModelSelection.shared.select(.device(model.id))
                UINotificationFeedbackGenerator().notificationOccurred(.success)
            }
        }
        .onAppear { appeared = true }
    }

    // MARK: - What it is

    private var hero: some View {
        VStack(spacing: 14) {
            Image(systemName: "flame.fill")
                .font(.system(size: 40, weight: .medium))
                .foregroundStyle(.tint)
                .frame(width: 88, height: 88)
                .background(.tint.opacity(colorScheme == .dark ? 0.18 : 0.12), in: .circle)
                .accessibilityHidden(true)
            Text("Welcome to Lantern")
                .font(.largeTitle.bold())
                .multilineTextAlignment(.center)
                .accessibilityAddTraits(.isHeader)
            Text("An assistant that runs on this \(device), and keeps working when the internet doesn't.")
                .font(.body)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
        }
    }

    private var points: some View {
        VStack(alignment: .leading, spacing: 22) {
            point(0, "lock.fill", "Private", "Your chats are answered and kept on this \(device).")
            point(1, "wifi.slash", "Always There", "Once its model is here, Lantern needs no connection at all.")
            point(2, "desktopcomputer", "Your Mac, Too", "Pair a Mac later to use its larger models from anywhere.")
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 4)
    }

    private func point(_ index: Int, _ symbol: String, _ title: String, _ text: String) -> some View {
        HStack(alignment: .top, spacing: 16) {
            Image(systemName: symbol)
                .font(.title2)
                .foregroundStyle(.tint)
                .frame(width: 36)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                Text(title).font(.headline)
                Text(text).font(.subheadline).foregroundStyle(.secondary)
            }
        }
        .accessibilityElement(children: .combine)
        // One after another, rising into place; with Reduce Motion they're simply there.
        .opacity(appeared || reduceMotion ? 1 : 0)
        .offset(y: appeared || reduceMotion ? 0 : 14)
        .animation(reduceMotion ? nil : .spring(duration: 0.55, bounce: 0.15).delay(0.25 + 0.12 * Double(index)), value: appeared)
    }

    // MARK: - The one control

    /// Which control shows; the progress within a phase doesn't animate the layout.
    private enum Phase { case missing, downloading, paused, failed, ready }

    private var phase: Phase {
        switch state {
        case .missing: .missing
        case .downloading: .downloading
        case .paused: .paused
        case .failed: .failed
        case .ready: .ready
        }
    }

    @ViewBuilder
    private var controls: some View {
        VStack(spacing: 12) {
            switch state {
            case .missing:
                primary("Download \(model.name)") { store.download(model) }
                caption("\(Self.size(model.bytes)), once. Wi‑Fi is best.")
            case .downloading(let fraction):
                progress(fraction, label: "Downloading \(model.name)")
                HStack {
                    caption("You can leave Lantern while it downloads.")
                    Spacer(minLength: 12)
                    Button("Pause") { store.pause(model) }
                        .buttonStyle(.bordered)
                        .buttonBorderShape(.capsule)
                        .tint(.primary)
                }
            case .paused(let fraction):
                progress(fraction, label: "Paused")
                primary("Resume Download") { store.download(model) }
            case .failed(let message):
                Label(message, systemImage: "exclamationmark.triangle.fill")
                    .symbolRenderingMode(.multicolor)
                    .font(.subheadline)
                    .multilineTextAlignment(.leading)
                    .frame(maxWidth: .infinity, alignment: .leading)
                primary("Try Again") { store.download(model) }
                caption("It carries on from where it stopped.")
            case .ready:
                Label {
                    Text("\(model.name) is ready")
                } icon: {
                    Image(systemName: "checkmark.circle.fill").foregroundStyle(.green)
                }
                .font(.headline)
                .symbolEffect(.bounce, value: state == .ready)
                primary("Start Chatting") { dismiss() }
            }
            if phase == .paused || phase == .failed {
                Button("Cancel Download", role: .destructive) { store.cancelDownload(model) }.frame(minHeight: 44)
            } else if phase != .ready {
                Button(phase == .downloading ? "Continue" : "Not Now") { dismiss() }
                    .font(.body.weight(.medium))
                    .frame(minHeight: 44)
            }
        }
    }

    private func primary(_ title: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title)
                .font(.headline)
                .frame(maxWidth: .infinity)
                .frame(minHeight: 30)
                .modifier(ProminentLabel())
        }
        .buttonStyle(.borderedProminent)
        .buttonBorderShape(.capsule)
        .controlSize(.large)
    }

    private func caption(_ text: String) -> some View {
        Text(text)
            .font(.footnote)
            .foregroundStyle(.secondary)
            .multilineTextAlignment(.center)
    }

    private func progress(_ fraction: Double, label: String) -> some View {
        VStack(spacing: 8) {
            ProgressView(value: fraction)
            HStack {
                Text(label)
                Spacer()
                Text("\(Self.size(Int64(fraction * Double(model.bytes)))) of \(Self.size(model.bytes))")
                    .monospacedDigit()
                    .contentTransition(.numericText())
            }
            .font(.footnote)
            .foregroundStyle(.secondary)
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(label)
        .accessibilityValue("\(Int(fraction * 100)) percent")
    }

    private static func size(_ bytes: Int64) -> String {
        ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)
    }
}
