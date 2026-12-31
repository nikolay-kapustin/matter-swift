// ReportRetransmissionTests.swift
// Copyright 2026 Monagle Pty Ltd

import Testing
import Foundation
import MatterTypes
import MatterModel
import MatterProtocol
import MatterDevice
import MatterController
import MatterTestSupport

/// A subscription report the device server sends is reliable (MRP): a lost
/// one is retransmitted, and the subscriber's StatusResponse or ACK stops
/// the retransmissions.
@Suite("Subscription report retransmission", .serialized, .timeLimit(.minutes(3)))
struct ReportRetransmissionTests {

    /// Longer than several MRP retransmission intervals (the device's first
    /// is 300 ms, then backed off), far shorter than the maxInterval used.
    private static let settle: Duration = .seconds(3)

    @Test("A lost report is retransmitted, reaches the subscriber, and the subscription stays")
    func lostReportIsRetransmitted() async throws {
        let link = FaultInjectingLink(seed: 0x21)
        let (server, bridge, light) = try await startServerKeepingBridge(on: link)
        let controller = try makeController(on: link, maxRetransmissions: 4)
        do {
            let device = try await controller.commission(address: link.b.address, setupCode: passcode, mrp: patient)
            let watch = try await Watch.subscribe(controller, device: device, light: light)

            // maxInterval 60 s: the next keepalive is far away, so only a
            // retransmission can deliver the change in time.
            let before = link.sent(from: .b).count
            link.dropNext(1, from: .b)
            await light.setOnOff(true)

            #expect(try await within(.seconds(10)) { try await watch.seen.wait { $0.contains(true) } },
                    "the lost report was not retransmitted")

            let report = try #require(Self.repeated(in: Array(link.sent(from: .b).dropFirst(before))),
                                      "no datagram was sent twice")
            try await Task.sleep(for: Self.settle)
            let copies = link.sent(from: .b).filter { $0 == report }.count
            #expect(copies == 2, "the dropped send and one retransmission; the subscriber's answer stops the rest")

            #expect(await bridge.subscriptions.count == 1)
            #expect(watch.log.value == ["established"])
            await watch.stop()
        } catch {
            await controller.stop(); await server.stop()
            throw error
        }
        await controller.stop(); await server.stop()
    }

    @Test("When the subscriber's StatusResponse is lost, its ACK of the retransmitted report stops the retransmissions")
    func lostStatusResponseIsCoveredByTheAck() async throws {
        let link = FaultInjectingLink(seed: 0x22)
        let (server, bridge, light) = try await startServerKeepingBridge(on: link)
        let controller = try makeController(on: link, maxRetransmissions: 4)
        do {
            let device = try await controller.commission(address: link.b.address, setupCode: passcode, mrp: patient)
            let watch = try await Watch.subscribe(controller, device: device, light: light)

            let before = link.sent(from: .b).count
            link.dropNext(1, from: .a)   // the StatusResponse to the next report
            await light.setOnOff(true)
            try await watch.seen.wait { $0.contains(true) }

            // The report reached the subscriber but its answer did not reach
            // the device: the device retransmits the report, and the
            // subscriber's ACK of the duplicate stops it. (The device also
            // acks the subscriber's own retransmitted StatusResponse; that
            // is a different datagram.)
            try await Task.sleep(for: Self.settle)
            let report = try #require(Self.repeated(in: Array(link.sent(from: .b).dropFirst(before))),
                                      "the unanswered report was not retransmitted")
            let copies = link.sent(from: .b).filter { $0 == report }.count
            #expect(copies == 2)
            try await Task.sleep(for: Self.settle)
            #expect(link.sent(from: .b).filter { $0 == report }.count == copies,
                    "the report kept being retransmitted after it was acknowledged")

            #expect(await bridge.subscriptions.count == 1)
            #expect(watch.log.value == ["established"])
            await watch.stop()
        } catch {
            await controller.stop(); await server.stop()
            throw error
        }
        await controller.stop(); await server.stop()
    }

    @Test("On a lossless link every report is sent once: the StatusResponse acknowledges it")
    func answeredReportsAreNotRepeated() async throws {
        let link = FaultInjectingLink(seed: 0x23)
        let (server, _, light) = try await startServerKeepingBridge(on: link)
        let controller = try makeController(on: link, maxRetransmissions: 4)
        do {
            let device = try await controller.commission(address: link.b.address, setupCode: passcode, mrp: patient)
            let watch = try await Watch.subscribe(controller, device: device, light: light, maxInterval: 1)

            let before = link.sent(from: .b).count
            try await Task.sleep(for: Self.settle)   // three keepalive reports
            await light.setOnOff(true)
            try await watch.seen.wait { $0.contains(true) }
            try await Task.sleep(for: .seconds(1))

            let sent = Array(link.sent(from: .b).dropFirst(before))
            #expect(sent.count >= 3)
            #expect(Self.repeated(in: sent) == nil, "an acknowledged report was retransmitted")
            await watch.stop()
        } catch {
            await controller.stop(); await server.stop()
            throw error
        }
        await controller.stop(); await server.stop()
    }

    // MARK: - Helpers

    /// A subscription to the light's OnOff, with the values and lifecycle seen.
    private struct Watch {
        let subscription: ControllerSubscription
        let seen: LockedValue<[Bool]>
        let log: LockedValue<[String]>
        let reader: Task<Void, Never>

        static func subscribe(
            _ controller: MatterController,
            device: CommissionedDevice,
            light: BridgedEndpoint,
            maxInterval: UInt16 = 60
        ) async throws -> Watch {
            let path = AttributePath(endpointID: light.endpointID, clusterID: .onOff, attributeID: OnOffCluster.Attribute.onOff)
            let subscription = try await controller.subscribe(
                nodeID: device.nodeID,
                SubscriptionRequest(attributePaths: [path], minInterval: 0, maxInterval: maxInterval)
            )
            let seen = LockedValue<[Bool]>([])
            let log = LockedValue<[String]>([])
            let reader = Task {
                for await event in subscription.events {
                    switch event {
                    case .established: log.withLock { $0.append("established") }
                    case .lost: log.withLock { $0.append("lost") }
                    case .report(let report):
                        for attribute in report.attributes {
                            if let value = attribute.attributeData?.data.boolValue { seen.withLock { $0.append(value) } }
                        }
                    }
                }
            }
            try await log.wait { $0 == ["established"] }
            try await seen.wait { $0.first == false }   // the priming report
            return Watch(subscription: subscription, seen: seen, log: log, reader: reader)
        }

        func stop() async {
            await subscription.cancel()
            reader.cancel()
        }
    }

    /// The first datagram that occurs more than once (a retransmission is
    /// byte-identical: same message counter).
    private static func repeated(in datagrams: [Data]) -> Data? {
        var seen: Set<Data> = []
        for datagram in datagrams where !seen.insert(datagram).inserted {
            return datagram
        }
        return nil
    }

    /// Whether `body` finishes within `limit`.
    private func within(_ limit: Duration, _ body: @escaping @Sendable () async throws -> Void) async throws -> Bool {
        try await withThrowingTaskGroup(of: Bool.self) { group in
            group.addTask { try await body(); return true }
            group.addTask { try await Task.sleep(for: limit); return false }
            let first = try await group.next() ?? false
            group.cancelAll()
            return first
        }
    }

    /// As `startServer(on:toggles:)`, keeping the bridge so a test can read the
    /// device's own subscription table.
    private func startServerKeepingBridge(on link: FaultInjectingLink) async throws -> (MatterDeviceServer, MatterBridge, BridgedEndpoint) {
        let bridge = MatterBridge()
        bridge.commissioningState.attestationCredentials = try LinkAttestation.credentials()
        let light = bridge.addDimmableLight(name: "Retransmit Light", uniqueID: "retransmit-light")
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
