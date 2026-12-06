// SPDX-License-Identifier: GPL-3.0-or-later

import SwiftUI

/// The first row of a Mac's section in Settings › Models: nothing when its models can answer, else
/// what's wrong, with the one thing that fixes it (Open Login Items, Restart Helper, Try Again).
/// The model rows have their own Download buttons, and this Mac's Splash its own row (`SplashRow`):
/// another Mac's section says here that Splash needs installing there.
struct MacSectionStatus: View {
    let link: MacLink
    @Environment(\.openURL) private var openURL
    @State private var working = false
    @State private var failure: String?

    private var isOwn: Bool { link.slot == .own }

    /// This Mac's Splash has a row of its own (`SplashRow`), with its Install or Update button.
    private func shown(_ problem: MacProblem) -> Bool {
        switch problem {
        case .notPaired: false
        case .splashMissing, .splashOutdated, .installingSplash: !isOwn
        default: true
        }
    }

    var body: some View {
        if let problem = link.problem, shown(problem) {
            HStack(alignment: .center, spacing: 12) {
                icon(problem)
                VStack(alignment: .leading, spacing: 2) {
                    Text(title(problem)).foregroundStyle(Color(.label))
                    if let detail = failure ?? detail(problem) {
                        Text(detail)
                            .font(.footnote)
                            .foregroundStyle(Color(.secondaryLabel))
                            .lineLimit(3)
                            .textSelection(.enabled)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                if let action = action(problem) {
                    // The amber takes black text, set on the label: the style draws over a
                    // foreground style on the button (Try Again showed white).
                    Button { run(action.run) } label: {
                        Text(action.title).fontWeight(.semibold).modifier(ProminentLabel())
                    }
                        .buttonStyle(.borderedProminent)
                        .buttonBorderShape(.capsule)
                        .controlSize(.small)
                        .disabled(working)
                }
            }
            .padding(.vertical, 4)
            .accessibilityElement(children: .combine)
        }
    }

    @ViewBuilder private func icon(_ problem: MacProblem) -> some View {
        switch problem {
        case .starting, .installingSplash, .downloading:
            ProgressView().frame(width: 28)
        case .notDownloaded:
            Image(systemName: "arrow.down.circle.fill").font(.title2).foregroundStyle(.tint).frame(width: 28)
        case .noModel:
            Image(systemName: "pause.circle.fill").font(.title2).foregroundStyle(.secondary).frame(width: 28)
        case .helperOutdated:
            Image(systemName: "arrow.clockwise.circle.fill").font(.title2).foregroundStyle(.tint).frame(width: 28)
        default:
            Image(systemName: "exclamationmark.triangle.fill").font(.title3).foregroundStyle(.orange).frame(width: 28)
        }
    }

    private func title(_ problem: MacProblem) -> String {
        switch problem {
        case .unreachable: "Can't reach \(link.computerName)"
        case .starting: isOwn ? "Starting Lantern's helper…" : "Starting…"
        case .failed: isOwn ? "Splash stopped" : "\(link.computerName) can't run its model"
        default: problem.title
        }
    }

    private func detail(_ problem: MacProblem) -> String? {
        switch problem {
        case .splashMissing(let homebrew), .splashOutdated(let homebrew):
            let what = problem == .splashMissing(homebrew: homebrew) ? "install" : "update"
            if !isOwn { return "Open Lantern on \(link.computerName) to \(what) Splash." }
            if let failed = link.splashInstallError { return failed }
            if !homebrew { return "Splash installs with Homebrew. Get it, then come back here." }
            return "Splash runs the models on this Mac. It installs with Homebrew."
        case .installingSplash(let line): return line.isEmpty ? "This takes a few minutes." : line
        case .loginItems: return "Lantern's helper runs your models while Lantern is closed."
        case .helperOutdated: return "The one running is from an older Lantern. Restart it to run this version."
        case .unreachable: return "Check that it's on, and on your network or your tailnet."
        case .noModel: return isOwn ? "Pick a model below to run it on this Mac." : "Pick one of its models below."
        case .failed(let message): return message
        case .notDownloaded:
            return "It downloads on \(isOwn ? "this Mac" : link.computerName) once, then runs with no connection."
        case .downloading: return "It starts as soon as it's here."
        case .starting, .notPaired: return nil
        }
    }

    private struct Action {
        let title: String
        let run: () async throws -> Void
    }

    private func action(_ problem: MacProblem) -> Action? {
        switch problem {
        case .splashMissing(let homebrew), .splashOutdated(let homebrew):
            guard isOwn else { return nil }
            #if targetEnvironment(macCatalyst)
            if !homebrew { return Action(title: "Get Homebrew") { openURL(URL(string: "https://brew.sh")!) } }
            let title = problem == .splashMissing(homebrew: homebrew) ? "Install Splash" : "Update Splash"
            return Action(title: title) { try await MacServer.shared.installSplash() }
            #else
            return nil
            #endif
        case .loginItems:
            #if targetEnvironment(macCatalyst)
            return Action(title: "Open Login Items…") { MacServer.shared.openLoginItems() }
            #else
            return nil
            #endif
        case .helperOutdated:
            #if targetEnvironment(macCatalyst)
            return Action(title: "Restart Helper") { await MacServer.shared.restartHelper() }
            #else
            return nil
            #endif
        case .unreachable, .failed:
            return Action(title: "Try Again") {
                #if targetEnvironment(macCatalyst)
                if isOwn { await MacServer.shared.restartSplash() }
                #endif
                await link.resolve()
            }
        default:
            return nil
        }
    }

    private func run(_ action: @escaping () async throws -> Void) {
        working = true
        failure = nil
        Task {
            do { try await action() } catch { failure = error.localizedDescription }
            working = false
        }
    }
}
