@preconcurrency import CoreBluetooth
import Foundation

/// MeshCore BLE GATT — the Nordic UART Service (NUS) profile.
public enum MeshCoreGATT {
    public static let serviceUUID = CBUUID(string: "6E400001-B5A3-F393-E0A9-E50E24DCCA9E")
    /// RX: App → Firmware (write, one companion command per write).
    public static let rxUUID = CBUUID(string: "6E400002-B5A3-F393-E0A9-E50E24DCCA9E")
    /// TX: Firmware → App (notify, one companion frame per notification).
    public static let txUUID = CBUUID(string: "6E400003-B5A3-F393-E0A9-E50E24DCCA9E")
    /// Advertised-name prefix used to disambiguate NUS peripherals.
    public static let namePrefix = "MeshCore"
    /// The well-known public-channel PSK (base64 "izOH6cXN6mrJ5e26oRXNcg==").
    public static let publicChannelSecret = Data([
        0x8b, 0x33, 0x87, 0xe9, 0xc5, 0xcd, 0xea, 0x6a,
        0xc9, 0xe5, 0xed, 0xba, 0xa1, 0x15, 0xcd, 0x72,
    ])
}
