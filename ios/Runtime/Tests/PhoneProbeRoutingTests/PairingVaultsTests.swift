import DeviceHubCore
import DeviceHubPersistence
import Foundation
import Testing
@testable import PhoneProbeRouting

/// One Keychain item for each service, in memory.
private final class Items: KeychainDriving, @unchecked Sendable {
    private let lock = NSLock()
    private var data: [String: Data] = [:]
    private var active: String?

    var names: Set<String> { lock.withLock { Set(data.keys) } }

    func read(_ descriptor: KeychainItemDescriptor) throws -> Data? { lock.withLock { data[descriptor.service] } }
    func add(_ value: Data, for descriptor: KeychainItemDescriptor) throws {
        lock.withLock { data[descriptor.service] = value }
    }
    func delete(_ descriptor: KeychainItemDescriptor) throws {
        lock.withLock { data[descriptor.service] = nil }
    }
    func update(_ value: Data, for descriptor: KeychainItemDescriptor) throws {
        lock.withLock { data[descriptor.service] = value }
    }

    func vaults() -> PairingVaults {
        PairingVaults(service: "pairing", storage: .init(
            open: { service in
                let store = KeychainPairingStore(driver: self, descriptor: .pairingVault(service: service),
                                                 generateControllerIdentity: SystemControllerIdentityGenerator.generate)
                return PairingPersistenceClient(
                    commitM6: { try await store.commitM6(for: $0, committedAt: $1) },
                    enrichFromAuthenticatedRSD: { try await store.enrichFromAuthenticatedRSD($0, for: $1) },
                    forgetTarget: { try await store.forgetTarget($0) },
                    loadOrCreateControllerIdentity: { try await store.loadOrCreateControllerIdentity() },
                    pairingRecords: { try await store.pairingRecords() },
                    recoveryDecisions: { try await store.recoveryDecisions() },
                    saveVerifiedM5: { try await store.saveVerifiedM5($0) })
            },
            erase: { service in self.lock.withLock { self.data[service] = nil } },
            loadActive: { self.lock.withLock { self.active } },
            saveActive: { service in self.lock.withLock { self.active = service } }))
    }
}

private let phone = DeviceID(rawValue: "00008140-PHONE")
private let start = Date(timeIntervalSince1970: 1_800_000_000)

private func save(_ client: PairingPersistenceClient, commit: Bool = true) async throws {
    _ = try await client.saveVerifiedM5(VerifiedM5Pairing(
        deviceID: phone, accountIdentifier: PairingAccountIdentifier(rawValue: "account"),
        peerIdentifier: PeerPairingIdentifier(rawValue: "peer"),
        peerPublicKey: Ed25519PublicKey(data: Data(repeating: 3, count: 32)),
        peerAlternateIRK: PeerAlternateIRK(data: Data(repeating: 4, count: 16)),
        displayName: "Fixture", productType: "iPhone18,1", verifiedAt: start))
    if commit { _ = try await client.commitM6(phone, start.addingTimeInterval(1)) }
}

private func identity(_ client: PairingPersistenceClient) async throws -> String {
    try await client.loadOrCreateControllerIdentity().identifier.rawValue.uuidString
}

@Test func everyPairingAttemptUsesANewIdentity() async throws {
    let vaults = Items().vaults()
    var seen: Set<String> = [try await identity(vaults.client)]
    for _ in 0..<3 {
        await vaults.beginAttempt()
        seen.insert(try await identity(vaults.client))
        #expect(await vaults.endAttempt())
    }
    #expect(seen.count == 4)
}

@Test func aFailedAttemptKeepsTheWorkingPairing() async throws {
    let items = Items(), vaults = items.vaults()
    let old = try await identity(vaults.client)
    try await save(vaults.client)

    await vaults.beginAttempt()
    #expect(try await vaults.client.pairingRecords().isEmpty)
    #expect(try await identity(vaults.client) != old)
    // Saved but not confirmed: it does not replace a pairing that works.
    try await save(vaults.client, commit: false)
    #expect(await vaults.endAttempt())

    #expect(try await identity(vaults.client) == old)
    #expect(try await vaults.client.pairingRecords().map(\.deviceID) == [phone])
    #expect(items.names == ["pairing"])
    #expect(!(await vaults.endAttempt()))
}

@Test func aSavedPairingReplacesTheOldOneAndSurvivesALaunch() async throws {
    let items = Items(), vaults = items.vaults()
    let old = try await identity(vaults.client)
    try await save(vaults.client)

    await vaults.beginAttempt()
    let new = try await identity(vaults.client)
    try await save(vaults.client)
    #expect(items.names == ["pairing.2"])
    #expect(!(await vaults.endAttempt()))

    let relaunched = items.vaults()
    #expect(try await identity(relaunched.client) == new)
    #expect(new != old)
    #expect(try await relaunched.client.pairingRecords().count == 1)

    // The next one goes back to the first item.
    await relaunched.beginAttempt()
    try await save(relaunched.client)
    #expect(items.names == ["pairing"])
    #expect(try await identity(items.vaults().client) != new)
}

@Test func anInterruptedAttemptChangesNothingAfterALaunch() async throws {
    let items = Items(), vaults = items.vaults()
    let old = try await identity(vaults.client)
    try await save(vaults.client)
    await vaults.beginAttempt()
    try await save(vaults.client, commit: false)
    #expect(try await identity(items.vaults().client) == old)
}

@Test func anUnconfirmedFirstPairingIsKept() async throws {
    let items = Items(), vaults = items.vaults()
    _ = try await identity(vaults.client)
    await vaults.beginAttempt()
    let new = try await identity(vaults.client)
    try await save(vaults.client, commit: false)
    #expect(!(await vaults.endAttempt()))
    #expect(try await identity(items.vaults().client) == new)
    #expect(try await vaults.client.recoveryDecisions().count == 1)
}

@Test func aNewAttemptEndsTheOneBefore() async throws {
    let vaults = Items().vaults()
    let old = try await identity(vaults.client)
    try await save(vaults.client)
    await vaults.beginAttempt()
    await vaults.beginAttempt()
    #expect(await vaults.endAttempt())
    #expect(try await identity(vaults.client) == old)
}
