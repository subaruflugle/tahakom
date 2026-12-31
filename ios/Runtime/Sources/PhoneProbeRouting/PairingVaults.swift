import DeviceHubCore
import DeviceHubPersistence
import Foundation

/// Gives each pairing attempt a new controller identity in its own Keychain item.
///
/// iOS remembers the identity of an older pairing. When it sees that identity again, it can ask to verify the old
/// pairing, which the pairing host refuses, so one half-finished attempt would block every later attempt.
/// The pairing that works now stays in its own item until the new one is saved.
public actor PairingVaults {
    public struct Storage: Sendable {
        let open: @Sendable (String) -> PairingPersistenceClient
        let erase: @Sendable (String) -> Void
        let loadActive: @Sendable () -> String?
        let saveActive: @Sendable (String) -> Void

        public init(
            open: @escaping @Sendable (String) -> PairingPersistenceClient,
            erase: @escaping @Sendable (String) -> Void,
            loadActive: @escaping @Sendable () -> String?,
            saveActive: @escaping @Sendable (String) -> Void
        ) {
            self.open = open
            self.erase = erase
            self.loadActive = loadActive
            self.saveActive = saveActive
        }
    }

    private struct Vault {
        let service: String
        let client: PairingPersistenceClient
    }

    private let services: [String]
    private let storage: Storage
    private var active: Vault
    /// The vault to return to when the running attempt fails.
    private var previous: Vault?

    /// `service` names the item that earlier versions used, so an update keeps its pairing.
    public init(service: String, storage: Storage) {
        services = Self.services(service)
        self.storage = storage
        let saved = storage.loadActive()
        let name = services.first { $0 == saved } ?? service
        active = Vault(service: name, client: storage.open(name))
    }

    public static func services(_ service: String) -> [String] { [service, "\(service).2"] }

    /// Follows the active vault, so it stays valid when an attempt replaces it.
    public nonisolated var client: PairingPersistenceClient {
        PairingPersistenceClient(
            commitM6: { try await self.commit($0, $1) },
            enrichFromAuthenticatedRSD: { try await self.current.enrichFromAuthenticatedRSD($0, $1) },
            forgetTarget: { try await self.current.forgetTarget($0) },
            loadOrCreateControllerIdentity: { try await self.current.loadOrCreateControllerIdentity() },
            pairingRecords: { try await self.current.pairingRecords() },
            recoveryDecisions: { try await self.current.recoveryDecisions() },
            saveVerifiedM5: { try await self.current.saveVerifiedM5($0) }
        )
    }

    private var current: PairingPersistenceClient { active.client }

    public func beginAttempt() async {
        await endAttempt()
        guard let service = services.first(where: { $0 != active.service }) else { return }
        storage.erase(service)
        previous = active
        active = Vault(service: service, client: storage.open(service))
    }

    /// Returns true when the attempt left no pairing and the earlier vault is active again.
    @discardableResult
    public func endAttempt() async -> Bool {
        guard let old = previous else { return false }
        // iOS can hold a pairing that was saved here and not confirmed yet. The next connection confirms it.
        // It never replaces a pairing that works.
        let unconfirmed = (try? await active.client.pairingRecords().isEmpty) == false
        let hadPairing = (try? await old.client.pairingRecords().isEmpty) != true
        guard previous?.service == old.service else { return false }
        if unconfirmed, !hadPairing {
            keepNew()
            return false
        }
        storage.erase(active.service)
        active = old
        previous = nil
        return true
    }

    private func commit(_ device: DeviceID, _ date: Date) async throws -> TargetPairingRecord {
        let record = try await active.client.commitM6(device, date)
        keepNew()
        return record
    }

    private func keepNew() {
        guard let old = previous else { return }
        storage.saveActive(active.service)
        previous = nil
        storage.erase(old.service)
    }
}
