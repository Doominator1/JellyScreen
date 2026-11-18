import Foundation

/// Wire format between JellyScreenSensorHelper (runs as root) and the app.
/// One 16-byte datagram per message over a Unix socket owned by the app.
enum IMUWire {
    static let helperName = "JellyScreenSensorHelper"
    static let logPath = "/tmp/jellyscreen-imu-helper.log"

    static func socketPath(uid: uid_t) -> String { "/tmp/jellyscreen-imu-\(uid).sock" }

    enum Kind: UInt32 {
        case accel = 1        // x, y, z in g
        case gyro = 2         // x, y, z in deg/s
        case heartbeat = 98   // x = accel devices, y = gyro devices, z = reports received so far
    }

    struct Packet {
        var kind: UInt32
        var x: Float
        var y: Float
        var z: Float
    }

    static let packetSize = MemoryLayout<Packet>.size

    static func address(_ path: String) -> sockaddr_un {
        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        withUnsafeMutablePointer(to: &addr.sun_path) { p in
            p.withMemoryRebound(to: CChar.self, capacity: 104) { _ = strncpy($0, path, 103) }
        }
        return addr
    }
}
