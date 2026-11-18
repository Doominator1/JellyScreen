// JellyScreenSensorHelper <appPid> <uid>
//
// Started as root by JellyScreen (through the standard admin prompt). Reads the MacBook's hidden
// SPU accelerometer and gyroscope — an undocumented IOKit path that only root may wake — and
// forwards ~100 Hz averages to the app over its Unix socket. Exits when the app goes away.
//
// Sequence (matches the open-source readers olvvier/apple-silicon-accelerometer and its Go port):
//   1. set SensorPropertyReportingState=1, SensorPropertyPowerState=1, ReportInterval=1000 µs
//      as SInt32 numbers on every AppleSPUHIDDriver service
//   2. open each AppleSPUHIDDevice with usage page 0xFF00, usage 3 (accel) / 9 (gyro)
//   3. register an input-report callback, schedule it on this run loop, run the loop
//   Reports are 22 bytes; x, y, z are little-endian Int32 at offsets 6, 10, 14, scaled by 1/65536.

import Foundation
import IOKit
import IOKit.hid

func log(_ s: String) {
    guard let f = fopen(IMUWire.logPath, "a") else { return }
    fputs(String(format: "%.3f ", Date().timeIntervalSince1970) + s + "\n", f)
    fclose(f)
}

let args = CommandLine.arguments
guard args.count >= 3, let appPid = pid_t(args[1]), let uid = uid_t(args[2]) else {
    log("bad arguments: \(args)")
    exit(2)
}
log("helper start pid=\(getpid()) euid=\(geteuid()) app=\(appPid)")

// MARK: - Socket to the app

let sock = socket(AF_UNIX, SOCK_DGRAM, 0)
var appAddress = IMUWire.address(IMUWire.socketPath(uid: uid))
let connected = withUnsafePointer(to: &appAddress) {
    $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
        connect(sock, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
    }
}
guard connected == 0 else {
    log("connect failed errno=\(errno)")
    exit(1)
}

func sendPacket(_ kind: IMUWire.Kind, _ v: SIMD3<Float>) {
    var p = IMUWire.Packet(kind: kind.rawValue, x: v.x, y: v.y, z: v.z)
    _ = withUnsafeBytes(of: &p) { send(sock, $0.baseAddress, IMUWire.packetSize, 0) }
}

// MARK: - IOKit helpers

func forEachService(_ className: String, _ body: (io_service_t) -> Void) {
    var it: io_iterator_t = 0
    guard IOServiceGetMatchingServices(kIOMainPortDefault, IOServiceMatching(className), &it) == KERN_SUCCESS else { return }
    var s = IOIteratorNext(it)
    while s != 0 {
        body(s)
        IOObjectRelease(s)
        s = IOIteratorNext(it)
    }
    IOObjectRelease(it)
}

func intProperty(_ s: io_service_t, _ key: String) -> Int? {
    IORegistryEntryCreateCFProperty(s, key as CFString, kCFAllocatorDefault, 0)?.takeRetainedValue() as? Int
}

func int32Number(_ value: Int32) -> CFNumber {
    var v = value
    return CFNumberCreate(kCFAllocatorDefault, .sInt32Type, &v)
}

func wakeDrivers() {
    var count = 0
    forEachService("AppleSPUHIDDriver") { s in
        for (key, value) in [("SensorPropertyReportingState", Int32(1)),
                             ("SensorPropertyPowerState", Int32(1)),
                             ("ReportInterval", Int32(1000))] {
            let r = IORegistryEntrySetCFProperty(s, key as CFString, int32Number(value))
            if r != KERN_SUCCESS { log("set \(key) failed: \(r)") }
        }
        count += 1
    }
    log("woke \(count) SPU drivers")
}

// MARK: - Reports (the sensor runs at ~800 Hz; forward 8-sample averages)

struct Average { var sum = SIMD3<Float>(0, 0, 0); var count = 0 }
var accelAvg = Average()
var gyroAvg = Average()
var reportCount = 0

let onReport: IOHIDReportWithTimeStampCallback = { context, _, _, _, _, report, length, _ in
    guard length >= 18 else { return }
    let raw = UnsafeRawPointer(report)
    let v = SIMD3<Float>(Float(raw.loadUnaligned(fromByteOffset: 6, as: Int32.self)),
                         Float(raw.loadUnaligned(fromByteOffset: 10, as: Int32.self)),
                         Float(raw.loadUnaligned(fromByteOffset: 14, as: Int32.self))) / 65536
    reportCount += 1
    if reportCount == 1 { log("first report, length \(length)") }
    if UInt(bitPattern: context) == 1 {
        accelAvg.sum += v; accelAvg.count += 1
        if accelAvg.count == 8 { sendPacket(.accel, accelAvg.sum / 8); accelAvg = Average() }
    } else {
        gyroAvg.sum += v; gyroAvg.count += 1
        if gyroAvg.count == 8 { sendPacket(.gyro, gyroAvg.sum / 8); gyroAvg = Average() }
    }
}

// MARK: - Open the sensors

// Every IOHIDDevice must stay referenced for the life of the process. They're ARC-managed CF
// objects: one that goes out of scope is released, closes, and silently stops reporting.
var devices: [IOHIDDevice] = []
var reportBuffers: [UnsafeMutablePointer<UInt8>] = []
var accelDevices = 0
var gyroDevices = 0

wakeDrivers()

forEachService("AppleSPUHIDDevice") { s in
    let page = intProperty(s, "PrimaryUsagePage"), usage = intProperty(s, "PrimaryUsage")
    let kind: Int
    switch (page, usage) {
    case (0xFF00, 3): kind = 1
    case (0xFF00, 9): kind = 2
    default: return
    }
    guard let dev = IOHIDDeviceCreate(kCFAllocatorDefault, s) else { log("create failed kind=\(kind)"); return }
    let r = IOHIDDeviceOpen(dev, IOOptionBits(kIOHIDOptionsTypeNone))
    guard r == kIOReturnSuccess else { log("open failed kind=\(kind) r=\(r)"); return }
    let buf = UnsafeMutablePointer<UInt8>.allocate(capacity: 4096)
    IOHIDDeviceRegisterInputReportWithTimeStampCallback(dev, buf, 4096, onReport, UnsafeMutableRawPointer(bitPattern: kind))
    IOHIDDeviceScheduleWithRunLoop(dev, CFRunLoopGetCurrent(), CFRunLoopMode.defaultMode.rawValue)
    devices.append(dev)
    reportBuffers.append(buf)
    if kind == 1 { accelDevices += 1 } else { gyroDevices += 1 }
}
log("opened accel=\(accelDevices) gyro=\(gyroDevices)")

func heartbeat() {
    sendPacket(.heartbeat, SIMD3(Float(accelDevices), Float(gyroDevices), Float(reportCount)))
}

heartbeat()
if devices.isEmpty { exit(0) }

// MARK: - Run

let started = Date()
var rewakes = 0
while true {
    CFRunLoopRunInMode(.defaultMode, 0.5, false)
    heartbeat()
    if kill(appPid, 0) != 0 {
        log("app gone; exiting after \(reportCount) reports")
        exit(0)
    }
    // If nothing has arrived, the drivers may have been put back to sleep: wake them again.
    if reportCount == 0, rewakes < 3, Date().timeIntervalSince(started) > Double(rewakes + 1) * 2 {
        rewakes += 1
        log("no reports yet; waking drivers again")
        wakeDrivers()
    }
}
