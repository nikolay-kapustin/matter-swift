// CommissioningWindowLifecycleTests.swift
// Copyright 2026 Monagle Pty Ltd

import Testing
import Foundation
import MatterTypes
import MatterModel
import MatterProtocol
import MatterTransport
import MatterDevice
import MatterController
import MatterTestSupport

/// The commissioning window closes once commissioning completes, and PASE
/// is accepted only while a window is open.
@Suite("Commissioning window lifecycle", .serialized, .timeLimit(.minutes(1)))
struct CommissioningWindowLifecycleTests {

    private static let deviceName = "Window Test"
    private static let instanceName = "\(deviceName)-3840"

    @Test("After CommissioningComplete the window is closed, WindowStatus is 0 and _matterc._udp is withdrawn")
    func commissioningCompleteClosesTheWindow() async throws {
        let link = FaultInjectingLink(seed: 0x31)
        let deviceAddress = link.b.address
        let discovery = InMemoryDiscovery { _ in deviceAddress }
        let server = try await startWindowServer(on: link, discovery: discovery)
        let controller = try makeController(on: link, maxRetransmissions: 4)
        do {
            try await pollUntil { await Self.isAdvertised(discovery) }
            #expect(await server.commissioningWindow.isOpen)

            // commission(...) returns only once the CommissioningComplete
            // response has reached the controller.
            let device = try await controller.commission(address: link.b.address, setupCode: passcode, mrp: patient)

            #expect(await server.commissioningWindow.isOpen == false)
            try await pollUntil { await !Self.isAdvertised(discovery) }
            #expect(try await Self.readWindowStatus(controller, device) == 0)
        } catch {
            await controller.stop(); await server.stop()
            throw error
        }
        await controller.stop(); await server.stop()
    }

    @Test("PASE is refused while the window is closed and accepted again after openCommissioningWindow; a repeated request is answered as before")
    func paseFollowsTheWindow() async throws {
        let link = FaultInjectingLink(seed: 0x32)
        let server = try await startWindowServer(on: link, discovery: FaultyLinkDiscovery())
        let controller = try makeController(on: link, maxRetransmissions: 2)
        do {
            let device = try await controller.commission(address: link.b.address, setupCode: passcode, mrp: patient)
            #expect(await server.commissioningWindow.isOpen == false)
            let answeredWhileOpen = Self.pbkdfParamResponses(link).count

            // Window closed: a PBKDFParamRequest gets no PBKDFParamResponse,
            // and a full commissioning attempt fails at PASE.
            try await link.a.send(Self.pbkdfParamRequest(exchangeID: 0x7101, counter: 0x1001), to: link.b.address)
            await #expect(throws: (any Error).self) {
                _ = try await controller.commission(address: link.b.address, setupCode: passcode, mrp: fast)
            }
            #expect(Self.pbkdfParamResponses(link).count == answeredWhileOpen, "the device answered PASE with its window closed")
            #expect(try await Self.readWindowStatus(controller, device) == 0)

            // Window open again: the same request is answered, and a repeat of
            // that exchange gets the same response (the handshake is not restarted).
            await server.openCommissioningWindow(timeout: 180)
            #expect(try await Self.readWindowStatus(controller, device) == 2)
            try await link.a.send(Self.pbkdfParamRequest(exchangeID: 0x7102, counter: 0x2001), to: link.b.address)
            try await pollUntil { Self.pbkdfParamResponses(link, exchangeID: 0x7102).count == 1 }
            try await link.a.send(Self.pbkdfParamRequest(exchangeID: 0x7102, counter: 0x2002), to: link.b.address)
            try await pollUntil { Self.pbkdfParamResponses(link, exchangeID: 0x7102).count == 2 }
            let responses = Self.pbkdfParamResponses(link, exchangeID: 0x7102)
            #expect(responses[0].payload == responses[1].payload)

            // And a whole commissioning passes PASE again; its
            // CommissioningComplete closes the window once more.
            let second = try await controller.commission(address: link.b.address, setupCode: passcode, mrp: patient)
            #expect(second.fabricIndex == FabricIndex(rawValue: 2))
            #expect(await server.commissioningWindow.isOpen == false)
        } catch {
            await controller.stop(); await server.stop()
            throw error
        }
        await controller.stop(); await server.stop()
    }

    // MARK: - Helpers

    private func startWindowServer(on link: FaultInjectingLink, discovery: any MatterDiscovery) async throws -> MatterDeviceServer {
        let bridge = MatterBridge()
        bridge.commissioningState.attestationCredentials = try LinkAttestation.credentials()
        _ = bridge.addDimmableLight(name: "Window Light", uniqueID: "window-light")
        let server = MatterDeviceServer(
            bridge: bridge,
            transport: link.b,
            discovery: discovery,
            config: .init(
                discriminator: 3840,
                passcode: passcode,
                port: 5540,
                deviceName: Self.deviceName,
                salt: Data(repeating: 0xAB, count: 32),
                iterations: 1000
            )
        )
        try await server.start()
        return server
    }

    /// Whether the device's commissionable instance is advertised now.
    private static func isAdvertised(_ discovery: InMemoryDiscovery) async -> Bool {
        let probe = MatterServiceRecord(name: instanceName, serviceType: .commissionable, host: "", port: 0, txtRecords: [:])
        return (try? await discovery.resolveService(probe)) != nil
    }

    private static func readWindowStatus(_ controller: MatterController, _ device: CommissionedDevice) async throws -> UInt64? {
        try await controller.readAttribute(
            nodeID: device.nodeID, endpointID: .root,
            clusterID: .adminCommissioning, attributeID: AttributeID(rawValue: 0x0000)
        ).uintValue
    }

    /// An unsecured PBKDFParamRequest as an initiator sends it.
    private static func pbkdfParamRequest(exchangeID: UInt16, counter: UInt32) -> Data {
        let request = PASEMessages.PBKDFParamRequest(
            initiatorRandom: Data(repeating: 0x5A, count: 32),
            initiatorSessionID: 0x4242
        )
        return ScriptedPeer.unsecured(
            exchangeID: exchangeID,
            initiator: true,
            protocolID: .secureChannel,
            opcode: SecureChannelOpcode.pbkdfParamRequest.rawValue,
            payload: request.tlvEncode(),
            counter: counter,
            sourceNodeID: NodeID(rawValue: 0x0B0B_0B0B_0B0B_0B0B)
        )
    }

    /// PBKDFParamResponses the device sent, on one exchange or on any.
    private static func pbkdfParamResponses(_ link: FaultInjectingLink, exchangeID: UInt16? = nil) -> [PeerFrame] {
        link.sent(from: .b).compactMap { data in
            guard let frame = try? ScriptedPeer.decodeUnsecured(data),
                  frame.exchangeHeader.protocolID == MatterProtocolID.secureChannel.rawValue,
                  frame.exchangeHeader.protocolOpcode == SecureChannelOpcode.pbkdfParamResponse.rawValue,
                  exchangeID.map({ $0 == frame.exchangeHeader.exchangeID }) ?? true else { return nil }
            return frame
        }
    }
}
