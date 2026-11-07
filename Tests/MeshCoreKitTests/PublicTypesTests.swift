import CoreBluetooth
import Foundation
import Testing
@testable import MeshCoreKit

@Suite struct PublicTypesTests {
    @Test func onlyUnauthorizedAndUnsupportedAreTerminal() {
        #expect(MeshCoreAdapterUnavailable.unauthorized.isTerminal)
        #expect(MeshCoreAdapterUnavailable.unsupported.isTerminal)
        #expect(!MeshCoreAdapterUnavailable.poweredOff.isTerminal)
        #expect(!MeshCoreAdapterUnavailable.other(nil).isTerminal)
    }

    @Test func meshCoreGATTUUIDsMatchFirmware() {
        #expect(MeshCoreGATT.serviceUUID == CBUUID(string: "6E400001-B5A3-F393-E0A9-E50E24DCCA9E"))
        #expect(MeshCoreGATT.rxUUID == CBUUID(string: "6E400002-B5A3-F393-E0A9-E50E24DCCA9E"))
        #expect(MeshCoreGATT.txUUID == CBUUID(string: "6E400003-B5A3-F393-E0A9-E50E24DCCA9E"))
        #expect(MeshCoreGATT.namePrefix == "MeshCore")
    }

    @Test func publicChannelSecretMatchesFirmware() {
        #expect(MeshCoreGATT.publicChannelSecret.count == 16)
        #expect(MeshCoreGATT.publicChannelSecret.first == 0x8b)
        #expect(MeshCoreGATT.publicChannelSecret.last == 0x72)
    }

    @Test func radioInfoInitStoresEveryField() {
        let key = Data(repeating: 0x42, count: 32)
        let info = MeshCoreRadioInfo(
            publicKey: key, name: "Radio", frequencyKHz: 910_525, bandwidthHz: 62_500,
            spreadingFactor: 7, codingRate: 5, firmwareCode: 14, maxChannels: 8)
        #expect(info.publicKey == key)
        #expect(info.name == "Radio")
        #expect(info.frequencyKHz == 910_525)
        #expect(info.bandwidthHz == 62_500)
        #expect(info.spreadingFactor == 7)
        #expect(info.codingRate == 5)
        #expect(info.firmwareCode == 14)
        #expect(info.maxChannels == 8)
    }

    @Test func channelInitStoresEveryField() {
        let secret = Data(repeating: 0x07, count: 16)
        let channel = MeshCoreChannel(index: 3, name: "Chan", secret: secret)
        #expect(channel.index == 3)
        #expect(channel.name == "Chan")
        #expect(channel.secret == secret)
    }

    @Test func discoveredRadioInitStoresEveryField() {
        let id = UUID()
        let radio = DiscoveredMeshCoreRadio(id: id, name: "MeshCore-ab", rssi: -61)
        #expect(radio.id == id)
        #expect(radio.name == "MeshCore-ab")
        #expect(radio.rssi == -61)
    }
}
