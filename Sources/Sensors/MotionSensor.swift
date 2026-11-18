import Foundation
import QuartzCore

/// The MacBook's hidden accelerometer + gyroscope, received from JellyScreenSensorHelper.
/// Socket reads happen on `queue`; everything else may be called from the main thread.
final class MotionSensor {
    struct Snapshot {
        var tilt: SIMD2<Float>         // gravity x/y relative to the resting pose (g)
        var linear: SIMD3<Float>       // shake / bumps (g)
        var gyro: SIMD3<Float>         // deg/s, with a small deadzone
    }

    private let path = IMUWire.socketPath(uid: getuid())
    private let queue = DispatchQueue(label: "jellyscreen.sensor")
    private let lock = NSLock()
    private var fd: Int32 = -1
    private var source: DispatchSourceRead?

    private var gravity = SIMD3<Float>(0, 0, 0)
    private var haveGravity = false
    private var restTilt = SIMD2<Float>(0, 0)
    private var linear = SIMD3<Float>(0, 0, 0)
    private var gyro = SIMD3<Float>(0, 0, 0)
    private var lastSample = 0.0
    private var lastHeartbeat = 0.0
    private var lastLaunch = -100.0

    func startListening() {
        unlink(path)
        fd = socket(AF_UNIX, SOCK_DGRAM, 0)
        guard fd >= 0 else { return }
        var addr = IMUWire.address(path)
        let r = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) }
        }
        guard r == 0 else { close(fd); fd = -1; Log.info("Sensor: couldn't bind \(path)"); return }
        chmod(path, 0o600)
        _ = fcntl(fd, F_SETFL, O_NONBLOCK)
        let s = DispatchSource.makeReadSource(fileDescriptor: fd, queue: queue)
        s.setEventHandler { [weak self] in self?.drain() }
        s.resume()
        source = s
    }

    func stopListening() {
        source?.cancel()
        if fd >= 0 { close(fd); fd = -1 }
        unlink(path)
    }

    /// Latest reading, or nil if no samples arrived in the last second.
    func snapshot() -> Snapshot? {
        lock.withLock {
            guard CACurrentMediaTime() - lastSample < 1 else { return nil }
            var g = gyro
            for i in 0..<3 where abs(g[i]) < 2 { g[i] = 0 }
            return Snapshot(tilt: SIMD2(gravity.x, gravity.y) - restTilt, linear: linear, gyro: g)
        }
    }

    private var isHelperAlive: Bool { lock.withLock { CACurrentMediaTime() - lastHeartbeat < 3 } }

    /// Starts the root helper through the standard admin prompt, unless it's already running.
    func launchHelperIfNeeded() {
        let now = CACurrentMediaTime()
        guard now - lastLaunch > 5, !isHelperAlive else { return }
        lastLaunch = now
        guard let helper = Bundle.main.url(forAuxiliaryExecutable: IMUWire.helperName)?.path,
              !helper.contains("'"), !helper.contains("\""), !helper.contains("\\") else {
            Log.info("Sensor: helper missing from the app bundle (or an unusual path)")
            return
        }
        let cmd = "'\(helper)' \(getpid()) \(getuid()) >/dev/null 2>&1 &"
        let script = "do shell script \"\(cmd)\" with prompt \"JellyScreen needs administrator access to read the motion sensor.\" with administrator privileges"
        DispatchQueue.global().async {
            let p = Process()
            p.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
            p.arguments = ["-e", script]
            p.standardError = FileHandle.nullDevice
            try? p.run()
            p.waitUntilExit()
        }
    }

    // MARK: - Receiving (sensor queue)

    private func drain() {
        var buf = [UInt8](repeating: 0, count: 64)
        while true {
            let n = recv(fd, &buf, buf.count, 0)
            if n < IMUWire.packetSize { break }
            let p = buf.withUnsafeBytes { $0.loadUnaligned(as: IMUWire.Packet.self) }
            if let kind = IMUWire.Kind(rawValue: p.kind) { handle(kind, SIMD3(p.x, p.y, p.z)) }
        }
    }

    private func handle(_ kind: IMUWire.Kind, _ v: SIMD3<Float>) {
        lock.withLock {
            let now = CACurrentMediaTime()
            switch kind {
            case .accel:
                lastSample = now
                if !haveGravity { gravity = v; restTilt = SIMD2(v.x, v.y); haveGravity = true }
                gravity += (v - gravity) * 0.06                       // low-pass at ~100 Hz input
                restTilt += (SIMD2(gravity.x, gravity.y) - restTilt) * 0.00033   // re-zero over ~30 s
                linear = linear * 0.6 + (v - gravity) * 0.4
            case .gyro:
                lastSample = now
                gyro = gyro * 0.5 + v * 0.5
            case .heartbeat:
                if lastHeartbeat == 0 { Log.debug("sensor helper: accel=\(Int(v.x)) gyro=\(Int(v.y))") }
                lastHeartbeat = now
            }
        }
    }
}
