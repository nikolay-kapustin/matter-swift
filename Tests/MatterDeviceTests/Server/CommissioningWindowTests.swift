// CommissioningWindowTests.swift
// Copyright 2026 Monagle Pty Ltd

import Testing
import Foundation
@testable import MatterDevice
import MatterTypes
import MatterTransport
import MatterTestSupport

/// The commissioning window can be opened on demand, and the commissionable
/// advertisement exists only while it is open — a controller browsing for
/// `_matterc._udp` never finds a device that will not accept PASE.
@Suite("Commissioning window", .timeLimit(.minutes(5)))
struct CommissioningWindowTests {

    private let instanceName = "Test Bridge-3840"

    private func makeServer() -> (MatterDeviceServer, MockServerDiscovery) {
        let discovery = MockServerDiscovery()
        let server = MatterDeviceServer(
            bridge: MatterBridge(),
            transport: MockServerUDPTransport(),
            discovery: discovery,
            config: .init(discriminator: 3840, passcode: 20202021, port: 5540, deviceName: "Test Bridge")
        )
        return (server, discovery)
    }

    /// The most recent commissionable record for the instance, or nil when it
    /// is not currently advertised.
    private func commissionable(_ discovery: MockServerDiscovery) async -> MatterServiceRecord? {
        await discovery.services(ofType: .commissionable).last { $0.name == instanceName }
    }

    /// Outcome wait: polls until `condition` holds. No deadline: the suite's
    /// `.timeLimit` is the only hang guard.
    private func waitUntil(_ condition: () async -> Bool) async throws {
        try await pollUntil { await condition() }
    }

    @Test("A fresh device opens its window and advertises CM=1 with discriminator subtypes")
    func freshDeviceAdvertisesOpenWindow() async throws {
        let (server, discovery) = makeServer()
        try await server.start()
        try await waitUntil { await commissionable(discovery) != nil }

        let record = try #require(await commissionable(discovery))
        #expect(record.txtRecords["CM"] == "1")
        #expect(Set(record.subtypes) == ["_CM", "_L3840", "_S15"])
        let window = await server.commissioningWindow
        #expect(window.isOpen)
        #expect(window.expiresAt != nil)

        await server.stop()
    }

    @Test("Closing the window withdraws the commissionable advertisement")
    func closingWithdrawsAdvertisement() async throws {
        let (server, discovery) = makeServer()
        try await server.start()
        try await waitUntil { await commissionable(discovery) != nil }

        await server.closeCommissioningWindow()
        try await waitUntil { await commissionable(discovery) == nil }

        #expect(await commissionable(discovery) == nil)
        let window = await server.commissioningWindow
        #expect(!window.isOpen)
        #expect(window.expiresAt == nil)

        await server.stop()
    }

    @Test("Opening the window on demand re-advertises with CM=1")
    func openingOnDemandReadvertises() async throws {
        let (server, discovery) = makeServer()
        try await server.start()
        try await waitUntil { await commissionable(discovery) != nil }
        await server.closeCommissioningWindow()
        try await waitUntil { await commissionable(discovery) == nil }

        let before = Date()
        await server.openCommissioningWindow(timeout: 900)
        try await waitUntil { await commissionable(discovery) != nil }

        let record = try #require(await commissionable(discovery))
        #expect(record.txtRecords["CM"] == "1")
        #expect(record.subtypes.contains("_L3840"))
        let window = await server.commissioningWindow
        #expect(window.isOpen)
        let expiry = try #require(window.expiresAt)
        #expect(expiry >= before.addingTimeInterval(899))
        #expect(expiry <= Date().addingTimeInterval(901))

        await server.stop()
    }

    @Test("Window timeout is clamped to the spec range 180–900 s")
    func timeoutIsClamped() async throws {
        let (server, _) = makeServer()
        try await server.start()

        await server.openCommissioningWindow(timeout: 10)
        let short = try #require(await server.commissioningWindow.expiresAt)
        #expect(short.timeIntervalSinceNow > 170)
        #expect(short.timeIntervalSinceNow <= 180)

        await server.openCommissioningWindow(timeout: 5000)
        let long = try #require(await server.commissioningWindow.expiresAt)
        #expect(long.timeIntervalSinceNow > 890)
        #expect(long.timeIntervalSinceNow <= 900)

        await server.stop()
    }

    // MARK: - WindowStatus follows the window

    private func windowStatus(_ bridge: MatterBridge) -> UInt64? {
        bridge.store.get(
            endpoint: EndpointID(rawValue: 0),
            cluster: .adminCommissioning,
            attribute: AdminCommissioningHandler.Attribute.windowStatus
        )?.uintValue
    }

    @Test("WindowStatus follows every open and close, not only the cluster's commands")
    func windowStatusFollowsTheWindow() {
        let bridge = MatterBridge()
        let state = bridge.commissioningState
        let now = Date()
        #expect(windowStatus(bridge) == 0)

        state.openBasicWindow(timeout: 180, now: now)
        #expect(windowStatus(bridge) == 2)

        state.closeWindow()
        #expect(windowStatus(bridge) == 0)

        state.openBasicWindow(timeout: 180, now: now)
        #expect(state.checkWindowExpiry(now: now.addingTimeInterval(181)))
        #expect(windowStatus(bridge) == 0)

        let verifier = InjectedPAKEVerifier(
            w0: Data(repeating: 0x01, count: 32),
            L: Data([0x04] + Array(repeating: 0x02, count: 64)),
            discriminator: 3840,
            iterations: 1000,
            salt: Data(repeating: 0x03, count: 32)
        )
        state.openEnhancedWindow(timeout: 180, verifier: verifier, now: now)
        #expect(windowStatus(bridge) == 1)
        state.closeWindow()
        #expect(windowStatus(bridge) == 0)
    }

    @Test("A server start without fabrics reports the basic window it opens in WindowStatus")
    func windowStatusAfterStart() async throws {
        let bridge = MatterBridge()
        let server = MatterDeviceServer(
            bridge: bridge,
            transport: MockServerUDPTransport(),
            discovery: MockServerDiscovery(),
            config: .init(discriminator: 3840, passcode: 20202021, port: 5540, deviceName: "Test Bridge")
        )
        try await server.start()
        #expect(windowStatus(bridge) == 2)
        await server.closeCommissioningWindow()
        #expect(windowStatus(bridge) == 0)
        await server.openCommissioningWindow(timeout: 180)
        #expect(windowStatus(bridge) == 2)
        await server.stop()
    }

    @Test("CommissioningComplete with nothing staged leaves the window open")
    func noOpCommissioningCompleteKeepsTheWindow() {
        let bridge = MatterBridge()
        let state = bridge.commissioningState
        state.openBasicWindow(timeout: 180)
        state.armFailSafe(expiresAt: Date().addingTimeInterval(60))

        state.commitCommissioning()   // no NOC, RCAC, key or IPK staged

        #expect(state.fabrics.isEmpty)
        #expect(state.isWindowOpen)
        #expect(windowStatus(bridge) == 2)
    }
}
