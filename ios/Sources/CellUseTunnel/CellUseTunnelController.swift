#if os(iOS)
import Foundation
@preconcurrency import NetworkExtension

/// Host-app controller. Retain one instance per embedded provider identifier.
/// Starting the VPN does not establish pairing or a developer-service session.
@MainActor
public final class CellUseTunnelController {
    public let providerBundleIdentifier: String
    private var manager: NETunnelProviderManager?
    private var leaseTask: Task<Void, Never>?
    private var busy = false
    private var cancelled = false

    public init(providerBundleIdentifier: String) {
        self.providerBundleIdentifier = providerBundleIdentifier
    }

    public var status: NEVPNStatus { manager?.connection.status ?? .invalid }

    /// Saves the profile (iOS can ask for consent), starts it, and waits for connected.
    /// The timeout covers tunnel startup, not time spent in the system consent dialog.
    public func connect(configuration: TunnelConfiguration = .standard,
                        displayName: String = "cell-use local connection") async throws {
        guard !busy else { throw TunnelError.operationInProgress }
        guard !providerBundleIdentifier.isEmpty else { throw TunnelError.invalidConfiguration }
        busy = true
        cancelled = false
        defer { busy = false }

        // A running tunnel that this process did not start is left from an earlier run of the app, which
        // iOS closed. iOS can stop it seconds later, so a new connection through it fails. Replace it.
        let inherited = self.manager == nil
        let known = try await ownManager()
        try checkCancellation()
        let isNew = known == nil
        let manager = known ?? NETunnelProviderManager()
        self.manager = manager
        if inherited, Self.isActive(manager.connection.status) {
            manager.connection.stopVPNTunnel()
            try await waitUntilStopped(manager)
        }
        let existing = manager.protocolConfiguration as? NETunnelProviderProtocol
        let existingConfiguration = try? TunnelConfiguration(providerValues: existing?.providerConfiguration)
        // A previous connection can still be stopping when the host retries.
        // Wait for that same profile rather than asking the user to retry again.
        if manager.connection.status == .disconnecting {
            try await waitUntilStopped(manager)
        }
        let state = manager.connection.status
        if Self.isActive(state) {
            guard existingConfiguration == configuration else { throw TunnelError.configurationInUse }
            try await waitUntilConnected(manager)
            startLeaseRenewal()
            return
        }
        guard state != .disconnecting else { throw TunnelError.operationInProgress }

        let tunnel = NETunnelProviderProtocol()
        tunnel.providerBundleIdentifier = providerBundleIdentifier
        tunnel.serverAddress = configuration.deviceAddress
        tunnel.providerConfiguration = configuration.providerValues
        tunnel.disconnectOnSleep = false
        manager.protocolConfiguration = tunnel
        manager.localizedDescription = displayName
        manager.isEnabled = true
        manager.isOnDemandEnabled = false
        do {
            try await manager.saveToPreferences()
        } catch {
            // For a new profile, iOS asks the owner here.
            if isNew {
                self.manager = nil
                let detail = error as NSError
                throw TunnelError.profileNotSaved(domain: detail.domain, code: detail.code)
            }
            throw error
        }
        try checkCancellation()
        // Reload the saved configuration before requesting its connection.
        try await manager.loadFromPreferences()
        try checkCancellation()
        try manager.connection.startVPNTunnel()
        do {
            try await waitUntilConnected(manager)
            startLeaseRenewal()
        } catch {
            manager.connection.stopVPNTunnel()
            throw error
        }
    }

    /// True when this app already has its VPN profile in Settings. Other apps' profiles do not count.
    public func hasProfile() async throws -> Bool {
        try await ownManager() != nil
    }

    /// True when this app's tunnel runs, also one that an earlier run of the app started.
    public func ownTunnelRuns() async -> Bool {
        guard let own = try? await ownManager() else { return false }
        return Self.isActive(own.connection.status)
    }

    private func ownManager() async throws -> NETunnelProviderManager? {
        let own = try await NETunnelProviderManager.loadAllFromPreferences().filter {
            ($0.protocolConfiguration as? NETunnelProviderProtocol)?.providerBundleIdentifier
                == providerBundleIdentifier
        }
        return own.first { Self.isActive($0.connection.status) } ?? own.first
    }

    private static func isActive(_ status: NEVPNStatus) -> Bool {
        status == .connected || status == .connecting || status == .reasserting
    }

    private func waitUntilStopped(_ manager: NETunnelProviderManager) async throws {
        let deadline = ContinuousClock.now.advanced(by: .seconds(15))
        while Self.isActive(manager.connection.status) || manager.connection.status == .disconnecting {
            try checkCancellation()
            guard ContinuousClock.now < deadline else { throw TunnelError.connectionTimedOut }
            try await Task.sleep(for: .milliseconds(150))
        }
    }

    /// Stops only the profile selected by this controller, including pending startup.
    public func disconnect() {
        cancelled = true
        leaseTask?.cancel()
        leaseTask = nil
        manager?.connection.stopVPNTunnel()
    }

    /// Sends an immediate lease renewal pulse to the running tunnel extension.
    public func renewLease() {
        guard let session = manager?.connection as? NETunnelProviderSession,
              session.status == .connected else { return }
        try? session.sendProviderMessage(TunnelLease.renewMessage) { _ in }
    }

    private func startLeaseRenewal() {
        leaseTask?.cancel()
        renewLease()
        leaseTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: TunnelLease.renewInterval)
                guard !Task.isCancelled, let self else { break }
                let state = self.manager?.connection.status ?? .invalid
                switch state {
                case .connected:
                    self.renewLease()
                case .connecting, .reasserting:
                    // Survive transient Wi-Fi <-> 5G reassertion blips without terminating renewal.
                    continue
                case .disconnected, .disconnecting, .invalid:
                    return
                @unknown default:
                    return
                }
            }
        }
    }

    private func checkCancellation() throws {
        try Task.checkCancellation()
        if cancelled { throw CancellationError() }
    }

    private func waitUntilConnected(_ manager: NETunnelProviderManager) async throws {
        let clock = ContinuousClock()
        let deadline = clock.now.advanced(by: .seconds(15))
        var sawStarting = false
        while clock.now < deadline {
            try checkCancellation()
            switch manager.connection.status {
            case .connected: return
            case .connecting, .reasserting: sawStarting = true
            case .invalid, .disconnecting: throw TunnelError.connectionStopped
            case .disconnected:
                if sawStarting { throw TunnelError.connectionStopped }
            @unknown default: throw TunnelError.connectionStopped
            }
            try await Task.sleep(for: .milliseconds(150))
        }
        throw TunnelError.connectionTimedOut
    }
}
#endif
