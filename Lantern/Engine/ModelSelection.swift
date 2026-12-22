// SPDX-License-Identifier: GPL-3.0-or-later

import Foundation
import Observation

/// The one model that answers every chat on this device, picked in Settings › Models. Per device
/// and never synced (UserDefaults `model.selection`): one of this device's Gemmas, the paired Mac
/// (whatever it serves), or on a Mac, this Mac's own Splash.
///
/// What's stored is the pick (`choice`); what answers is `resolved`: the paired Mac with no Mac
/// paired falls back to the default on-device model (on a Mac, to this Mac), this Mac on one that
/// can't run models to the Mac it's paired with, and a Gemma this device doesn't offer to the
/// default one. Never one downloaded Gemma for another.
@Observable
final class ModelSelection {
    static let shared = ModelSelection()
    nonisolated static let key = "model.selection"

    enum Choice: Hashable, Sendable {
        case device(String)
        case pairedMac
        case thisMac

        var raw: String {
            switch self {
            case .device(let id): "device:\(id)"
            case .pairedMac: "mac"
            case .thisMac: "thisMac"
            }
        }

        init?(raw: String) {
            if raw == "mac" { self = .pairedMac }
            else if raw == "thisMac" { self = .thisMac }
            else if raw.hasPrefix("device:") { self = .device(String(raw.dropFirst("device:".count))) }
            else { return nil }
        }

        var place: ModelPlace {
            switch self {
            case .device: .device
            case .pairedMac: .pairedMac
            case .thisMac: .thisMac
            }
        }

        var mode: Mode { self == .pairedMac || self == .thisMac ? .mac : .device }
    }

    /// As stored (or, for a Debug run, as `-model`/`-e2e -mac` asked).
    private(set) var choice: Choice
    /// Bumped when a Mac's pairing or what it serves changes, so what reads `resolved` and the
    /// titles is drawn again.
    private(set) var revision = 0
    /// The Macs, attached by the engine: for the titles of their models.
    @ObservationIgnored private(set) weak var pairedLink: MacLink?
    @ObservationIgnored private(set) weak var ownLink: MacLink?
    /// Called after the pick changes, so the engine lets go of a model that no longer answers.
    @ObservationIgnored var didChange: () -> Void = {}

    private init() {
        let defaults = UserDefaults.standard
        if let stored = defaults.string(forKey: Self.key).flatMap(Choice.init(raw:)) {
            choice = stored
        } else {
            // First run of this version: carry on where the last chat was. A Mac (whose own
            // pairing has moved out of the paired slot by now: `MacServer.moveOwnPairing`) keeps
            // to the Mac it was paired with, else answers on its own.
            let lastMac = defaults.string(forKey: ChatDefaults.modeKey) == Mode.mac.rawValue
            if Device.isMac {
                choice = MacLink.isConfigured ? .pairedMac : .thisMac
            } else if lastMac, MacLink.isConfigured {
                choice = .pairedMac
            } else {
                choice = .device(Self.defaultDevice.id)
            }
            defaults.set(choice.raw, forKey: Self.key)
            defaults.removeObject(forKey: ChatDefaults.modeKey)
        }
        #if DEBUG
        let args = ProcessInfo.processInfo.arguments
        if args.contains("-e2e") || args.contains("-ask"), args.contains("-mac") {
            choice = Device.isMac && !MacLink.isConfigured ? .thisMac : .pairedMac
        } else if let model = CatalogModel.launchModel {
            choice = .device(model.id)
        }
        #endif
    }

    func attach(paired: MacLink, own: MacLink?) {
        pairedLink = paired
        ownLink = own
    }

    /// Settings › Models: this answers every chat from now on. A Debug run's pick is stored too.
    func select(_ new: Choice) {
        guard new != choice else { return }
        choice = new
        UserDefaults.standard.set(new.raw, forKey: Self.key)
        didChange()
    }

    func linkChanged() { revision &+= 1 }

    /// What answers now (decision 4 of the plan): the pick, unless it can't be.
    var resolved: Choice {
        _ = revision
        switch choice {
        case .pairedMac where !MacLink.isConfigured:
            return Device.isMac ? .thisMac : .device(Self.defaultDevice.id)
        case .thisMac where !Device.isMac:
            return .device(Self.defaultDevice.id)
        case .thisMac where !Self.thisMacCanServe && MacLink.isConfigured:
            return .pairedMac  // this Mac can't run models: the Mac it's paired with answers
        case .device where Device.isMac:
            return !Self.thisMacCanServe && MacLink.isConfigured ? .pairedMac : .thisMac
        case .device(let id) where !CatalogModel.offered.contains(where: { $0.id == id }) && CatalogModel.launchModel?.id != id:
            return .device(Self.defaultDevice.id)
        default:
            return choice
        }
    }

    var mode: Mode { resolved.mode }
    var place: ModelPlace { resolved.place }

    /// The on-device model that answers, or would if a Gemma were picked.
    var deviceModel: CatalogModel {
        if case .device(let id) = resolved, let model = CatalogModel.with(id: id) { return model }
        return Self.defaultDevice
    }

    /// The Mac that answers, when one does.
    var link: MacLink? {
        switch resolved {
        case .pairedMac: pairedLink
        case .thisMac: ownLink
        case .device: nil
        }
    }

    /// What answers, by name: "Gemma 4 E4B", "Inkling 2 Mini" ("Mac" until the Mac names its model).
    var title: String { title(of: resolved) }

    func title(of choice: Choice) -> String {
        _ = revision
        switch choice {
        case .device(let id): return CatalogModel.with(id: id)?.name ?? Self.defaultDevice.name
        case .pairedMac:
            let id = pairedLink?.modelName ?? UserDefaults.standard.string(forKey: MacLink.modelKey) ?? ""
            return id.isEmpty ? "Mac" : pairedLink?.catalog?.models.first { $0.id == id }?.name ?? MacLink.displayName(id)
        case .thisMac:
            let id = ownLink?.modelName ?? ""
            return id.isEmpty ? "This Mac" : ownLink?.catalog?.models.first { $0.id == id }?.name ?? MacLink.displayName(id)
        }
    }

    /// The model id the Mac serves, for `choice` (empty for a Gemma).
    func macModel(of choice: Choice) -> String {
        switch choice {
        case .pairedMac: pairedLink?.modelName ?? ""
        case .thisMac: ownLink?.modelName ?? ""
        case .device: ""
        }
    }

    /// Whether this Mac's own Splash can run models (false off a Mac).
    static var thisMacCanServe: Bool {
        #if targetEnvironment(macCatalyst)
        MacServer.canServe
        #else
        false
        #endif
    }

    /// With nothing picked: the first downloaded Gemma this device offers, else the recommended one.
    static var defaultDevice: CatalogModel {
        if let launch = CatalogModel.launchModel { return launch }
        return CatalogModel.offered.first { ModelStore.shared.isDownloaded($0) } ?? CatalogModel.recommended
    }
}
