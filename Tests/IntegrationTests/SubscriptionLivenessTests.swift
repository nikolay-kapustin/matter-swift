// SubscriptionLivenessTests.swift
// Copyright 2026 Monagle Pty Ltd

import Testing
import Foundation
import MatterTypes
import MatterModel
import MatterProtocol
import MatterDevice
import MatterController
import MatterTestSupport

/// The device server keeps a subscription while its subscriber answers the
/// reports, and drops it once the subscriber falls silent for longer than
/// maxInterval plus the expiry margin (10 s in `SubscriptionManager`).
@Suite("Subscription liveness on the device server", .serialized, .timeLimit(.minutes(3)))
struct SubscriptionLivenessTests {

    /// The expiry margin `SubscriptionManager.expireStale` adds to maxInterval.
    private static let expiryMargin: Duration = .seconds(10)

    @Test("A subscriber that answers every report keeps its subscription past maxInterval + the expiry margin")
    func answeredSubscriptionOutlivesTheMargin() async throws {
        let link = FaultInjectingLink(seed: 0x15)
        let (server, bridge, light) = try await startServerKeepingBridge(on: link)
        let controller = try makeController(on: link, maxRetransmissions: 4)
        do {
            let device = try await controller.commission(address: link.b.address, setupCode: passcode, mrp: patient)
            let path = AttributePath(endpointID: light.endpointID, clusterID: .onOff, attributeID: OnOffCluster.Attribute.onOff)
            // maxInterval 1 s: a keepalive report every second, each answered
            // with a StatusResponse.
            let subscription = try await controller.subscribe(nodeID: device.nodeID, SubscriptionRequest(attributePaths: [path], minInterval: 0, maxInterval: 1))
            let log = LockedValue<[String]>([])
            let reports = LockedValue(0)
            let reader = Task {
                for await event in subscription.events {
                    switch event {
                    case .established: log.withLock { $0.append("established") }
                    case .lost: log.withLock { $0.append("lost") }
                    case .report: reports.withLock { $0 += 1 }
                    }
                }
            }
            try await log.wait { $0 == ["established"] }
            #expect(await bridge.subscriptions.count == 1)
            let firstID = await subscription.currentSubscriptionID

            try await Task.sleep(for: .seconds(1) + Self.expiryMargin + .seconds(2))

            #expect(await bridge.subscriptions.count == 1, "the device dropped a subscription whose reports were all answered")
            #expect(await subscription.currentSubscriptionID == firstID)
            #expect(log.value == ["established"])
            #expect(reports.value >= 10, "keepalive reports kept arriving")

            await subscription.cancel()
            reader.cancel()
        } catch {
            await controller.stop(); await server.stop()
            throw error
        }
        await controller.stop(); await server.stop()
    }

    @Test("A subscriber that stops answering loses its subscription on the device")
    func silentSubscriberIsExpired() async throws {
        let link = FaultInjectingLink(seed: 0x16)
        let (server, bridge, light) = try await startServerKeepingBridge(on: link)
        let controller = try makeController(on: link, maxRetransmissions: 4)
        do {
            let device = try await controller.commission(address: link.b.address, setupCode: passcode, mrp: patient)
            let path = AttributePath(endpointID: light.endpointID, clusterID: .onOff, attributeID: OnOffCluster.Attribute.onOff)
            let subscription = try await controller.subscribe(nodeID: device.nodeID, SubscriptionRequest(attributePaths: [path], minInterval: 0, maxInterval: 1))
            #expect(await bridge.subscriptions.count == 1)

            link.setDropProbability(1.0, from: .a)   // no StatusResponse reaches the device any more

            try await pollUntil { await bridge.subscriptions.count == 0 }
            #expect(await bridge.subscriptions.count == 0)

            await subscription.cancel()
        } catch {
            await controller.stop(); await server.stop()
            throw error
        }
        await controller.stop(); await server.stop()
    }

    // MARK: - Helpers

    /// As `startServer(on:toggles:)`, keeping the bridge so a test can read the
    /// device's own subscription table.
    private func startServerKeepingBridge(on link: FaultInjectingLink) async throws -> (MatterDeviceServer, MatterBridge, BridgedEndpoint) {
        let bridge = MatterBridge()
        bridge.commissioningState.attestationCredentials = try LinkAttestation.credentials()
        let light = bridge.addDimmableLight(name: "Liveness Light", uniqueID: "liveness-light")
        let server = MatterDeviceServer(
            bridge: bridge,
            transport: link.b,
            discovery: FaultyLinkDiscovery(),
            config: .init(
                discriminator: 3840,
                passcode: passcode,
                port: 5540,
                salt: Data(repeating: 0xAB, count: 32),
                iterations: 1000
            )
        )
        try await server.start()
        return (server, bridge, light)
    }
}
