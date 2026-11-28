@preconcurrency import Foundation
import Combine
import UIKit

@MainActor
class BatterySaverService: ObservableObject {
    @Published var isLowPowerModeActive = false
    @Published var manualSaverEnabled = UserDefaults.standard.bool(forKey: "medio.performance.manualSaver") {
        didSet { UserDefaults.standard.set(manualSaverEnabled, forKey: "medio.performance.manualSaver"); updateEffectiveMode() }
    }
    @Published var disableBackgroundInLowPower = (UserDefaults.standard.object(forKey: "medio.performance.lowPowerMediaOnly") as? Bool) ?? true {
        didSet { UserDefaults.standard.set(disableBackgroundInLowPower, forKey: "medio.performance.lowPowerMediaOnly"); updateEffectiveMode() }
    }
    var backgroundActivityRestricted: Bool {
        manualSaverEnabled || (isLowPowerModeActive && disableBackgroundInLowPower) || MediaBackgroundPolicy.isThermallyRestricted
    }

    private var powerStateObserver: NSObjectProtocol?
    private var thermalStateObserver: NSObjectProtocol?

    var effectiveSaver: Bool {
        manualSaverEnabled || isLowPowerModeActive
    }

    init() {
        powerStateObserver = NotificationCenter.default.addObserver(
            forName: .NSProcessInfoPowerStateDidChange,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor in
                self?.powerStateChanged()
            }
        }
        thermalStateObserver = NotificationCenter.default.addObserver(
            forName: ProcessInfo.thermalStateDidChangeNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor in self?.updateEffectiveMode() }
        }
        isLowPowerModeActive = ProcessInfo.processInfo.isLowPowerModeEnabled
        updateEffectiveMode()
    }

    deinit {
        if let powerStateObserver {
            NotificationCenter.default.removeObserver(powerStateObserver)
        }
        if let thermalStateObserver {
            NotificationCenter.default.removeObserver(thermalStateObserver)
        }
    }

    private func powerStateChanged() {
        isLowPowerModeActive = ProcessInfo.processInfo.isLowPowerModeEnabled
        updateEffectiveMode()
    }

    func updateEffectiveMode() {
        objectWillChange.send()
        ArtworkCache.shared.setLowPowerMode(effectiveSaver)
        if backgroundActivityRestricted {
            MusicAnalysisCoordinator.shared.stop()
            SmartLibrarySearch.shared.stopBackgroundWork()
            IdleVocalPreparation.shared.cancel()
        }
    }
}


/// Shared policy for automatic work; foreground media controls remain available.
enum MediaBackgroundPolicy {
    static var isThermallyRestricted: Bool {
        ProcessInfo.processInfo.thermalState.rawValue >= ProcessInfo.ThermalState.serious.rawValue
    }
    static var isRestricted: Bool {
        isThermallyRestricted || UserDefaults.standard.bool(forKey: "medio.performance.manualSaver") ||
        (ProcessInfo.processInfo.isLowPowerModeEnabled && ((UserDefaults.standard.object(forKey: "medio.performance.lowPowerMediaOnly") as? Bool) ?? true))
    }
}

@MainActor enum MedioHaptics {
    static func selection() {
        guard (UserDefaults.standard.object(forKey: "medio.haptics.enabled") as? Bool) ?? true else { return }
        UISelectionFeedbackGenerator().selectionChanged()
    }
    static func impact() {
        guard (UserDefaults.standard.object(forKey: "medio.haptics.enabled") as? Bool) ?? true else { return }
        UIImpactFeedbackGenerator(style: .light).impactOccurred()
    }
}
