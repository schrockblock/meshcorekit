import Foundation

public struct MeshCoreRadioInfo: Equatable, Sendable {
    public var publicKey: Data
    public var name: String
    public var frequencyKHz: UInt32
    public var bandwidthHz: UInt32
    public var spreadingFactor: UInt8
    public var codingRate: UInt8
    public var firmwareCode: UInt8
    public var maxChannels: UInt8

    public init(
        publicKey: Data,
        name: String,
        frequencyKHz: UInt32,
        bandwidthHz: UInt32,
        spreadingFactor: UInt8,
        codingRate: UInt8,
        firmwareCode: UInt8,
        maxChannels: UInt8
    ) {
        self.publicKey = publicKey
        self.name = name
        self.frequencyKHz = frequencyKHz
        self.bandwidthHz = bandwidthHz
        self.spreadingFactor = spreadingFactor
        self.codingRate = codingRate
        self.firmwareCode = firmwareCode
        self.maxChannels = maxChannels
    }
}

public struct MeshCoreChannel: Equatable, Sendable {
    public var index: UInt8
    public var name: String
    public var secret: Data

    public init(index: UInt8, name: String, secret: Data) {
        self.index = index
        self.name = name
        self.secret = secret
    }
}

public enum MeshCoreConnectionState: Equatable, Sendable {
    case disconnected(reason: String?)
    case connecting
    case configuring
    case connected
    case reconnecting(attempt: Int)
}

public enum MeshCoreSessionError: Error, Equatable, Sendable {
    case notConnected
    case frameTooLarge
    case firmwareTooOld
    case timedOut
    case radioError(code: UInt8?)
}

public enum MeshCoreAdapterUnavailable: Equatable, Sendable {
    case poweredOff, unauthorized, unsupported, other(String?)

    public var isTerminal: Bool {
        switch self {
        case .unauthorized, .unsupported: return true
        case .poweredOff, .other: return false
        }
    }
}

/// Every decoded frame also arrives as `.frame`: a consumer maps EITHER `.frame`
/// OR the typed cases, never both.
public enum MeshCoreEvent: Equatable, Sendable {
    case connection(MeshCoreConnectionState)
    /// Once per completed handshake, so again after every reconnect.
    case configured(MeshCoreRadioInfo)
    case frame(MeshCoreFrame)
    case channelData(channelIndex: UInt8, dataType: UInt16, payload: Data)
    case rawData(payload: Data)
    case adapterUnavailable(MeshCoreAdapterUnavailable)
}

public struct DiscoveredMeshCoreRadio: Equatable, Sendable, Identifiable {
    public var id: UUID
    public var name: String?
    public var rssi: Int

    public init(id: UUID, name: String?, rssi: Int) {
        self.id = id
        self.name = name
        self.rssi = rssi
    }
}
