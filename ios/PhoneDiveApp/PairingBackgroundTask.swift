@preconcurrency import BackgroundTasks
import Foundation
import UIKit

/// Keeps a user-initiated pairing session alive while the user switches to
/// Settings → Privacy & Security → Developer Mode using iOS 26/27's official
/// `BGContinuedProcessingTask` API, with `UIBackgroundTask` fallback.
@MainActor
final class PairingBackgroundTask {
    enum Phase: Int64 {
        case starting = 1
        case listed = 2
        case saving = 3
        case done = 4

        var subtitleKey: String {
            switch self {
            case .starting: "pair.bg.starting"
            case .listed: "pair.bg.open_settings"
            case .saving: "pair.bg.saving"
            case .done: "pair.bg.done"
            }
        }
    }

    private var identifier: String?
    private var task: BGContinuedProcessingTask?
    private var fallbackID: UIBackgroundTaskIdentifier = .invalid
    private var phase: Phase = .starting
    private var onExpired: (@MainActor () -> Void)?
    private var ticker: Task<Void, Never>?
    /// iOS ends a task that reports no progress, and the owner can need minutes in Settings.
    private static let waitSeconds: Int64 = 330

    var isRunning: Bool { task != nil || fallbackID != .invalid }

    func begin(onExpired: @escaping @MainActor () -> Void) {
        finish(success: false)
        phase = .starting

        // Short-term fallback lease in case iOS defers or declines continued processing.
        fallbackID = UIApplication.shared.beginBackgroundTask(withName: "PhoneDivePairing") { [weak self] in
            MainActor.assumeIsolated {
                guard let self else { return }
                if self.task != nil {
                    self.releaseFallback()
                } else {
                    // The end of the task can suspend the app, so record the result first.
                    onExpired()
                    self.finish(success: false)
                }
            }
        }

        // Submit the continued processing task immediately while foregrounded (or when leaving for Settings).
        self.onExpired = onExpired
        submitContinuedTask()
    }

    /// Asks for background time again when an attempt is running without it.
    func prepareForSettings() {
        submitContinuedTask()
    }

    func update(_ next: Phase) {
        phase = next
        guard let task else { return }
        task.updateTitle(L10n.t("pair.bg.title"), subtitle: L10n.t(next.subtitleKey))
        if next == .done { task.progress.completedUnitCount = task.progress.totalUnitCount }
    }

    private func reportProgress(of work: BGContinuedProcessingTask) {
        work.progress.totalUnitCount = Self.waitSeconds
        ticker?.cancel()
        ticker = Task { [weak self] in
            while !Task.isCancelled, let self, self.task === work,
                  work.progress.completedUnitCount < Self.waitSeconds - 1 {
                work.progress.completedUnitCount += 1
                try? await Task.sleep(for: .seconds(1))
            }
        }
    }

    func finish(success: Bool) {
        onExpired = nil
        endTask(success: success)
        releaseFallback()
    }

    private func endTask(success: Bool) {
        ticker?.cancel()
        ticker = nil
        if let id = identifier {
            identifier = nil
            if let work = task {
                task = nil
                work.expirationHandler = nil
                work.setTaskCompleted(success: success)
            } else {
                BGTaskScheduler.shared.cancel(taskRequestWithIdentifier: id)
            }
        }
    }

    private func releaseFallback() {
        guard fallbackID != .invalid else { return }
        UIApplication.shared.endBackgroundTask(fallbackID)
        fallbackID = .invalid
    }

    private func submitContinuedTask() {
        guard identifier == nil, onExpired != nil,
              UIApplication.shared.applicationState != .background,
              let bundle = Bundle.main.bundleIdentifier else { return }

        let id = bundle + ".pair." + UUID().uuidString
        let allowed = Bundle.main.object(forInfoDictionaryKey: "BGTaskSchedulerPermittedIdentifiers") as? [String] ?? []
        guard allowed.contains(bundle + ".pair.*") else { return }

        identifier = id
        let registered = BGTaskScheduler.shared.register(forTaskWithIdentifier: id, using: .main) { [weak self] received in
            MainActor.assumeIsolated {
                guard let self,
                      self.identifier == id,
                      self.task == nil,
                      let work = received as? BGContinuedProcessingTask else {
                    received.setTaskCompleted(success: false)
                    return
                }
                self.task = work
                DiagnosticsLog.shared.write("pair-background: running")
                self.reportProgress(of: work)
                self.update(self.phase)
                work.expirationHandler = { [weak self] in
                    Task { @MainActor in
                        guard let self, self.identifier == id else { return }
                        DiagnosticsLog.shared.write("pair-background: ended by iOS")
                        // PhoneDive is on screen, so the attempt can go on. Ask again for the next trip to Settings.
                        if UIApplication.shared.applicationState != .background {
                            self.endTask(success: false)
                            self.submitContinuedTask()
                            return
                        }
                        let expired = self.onExpired
                        expired?()
                        self.finish(success: false)
                    }
                }
                self.releaseFallback()
            }
        }
        guard registered else {
            identifier = nil
            return
        }

        let request = BGContinuedProcessingTaskRequest(
            identifier: id,
            title: L10n.t("pair.bg.title"),
            subtitle: L10n.t(phase.subtitleKey)
        )
        request.strategy = .fail
        Task { [weak self] in
            guard self?.identifier == id else { return }
            do {
                try await BGTaskScheduler.shared.submitTaskRequest(request)
                if self?.identifier != id {
                    BGTaskScheduler.shared.cancel(taskRequestWithIdentifier: id)
                }
            } catch {
                guard let self, self.identifier == id, self.task == nil else { return }
                DiagnosticsLog.shared.write("pair-background: declined by iOS (\((error as NSError).code))")
                self.identifier = nil
            }
        }
    }
}
