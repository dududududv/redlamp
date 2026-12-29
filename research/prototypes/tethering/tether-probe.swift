// What a camera offers through Apple's ImageCaptureCore with standard PTP alone, and how fast a capture arrives.
//
//   swiftc -O tether-probe.swift -o build/tether-probe
//   build/tether-probe                      reads one Sony USB camera’s PTP DeviceInfo
//   build/tether-probe watch [options]      keeps a session open: logs PTP events and new files,
//                                           downloads each new file and times it
//     --shoot N        asks the camera to take N pictures (requestTakePicture), 6 s apart
//     --minutes M      how long to watch (default 3)
//     --dir PATH       where downloads go (default /tmp/tether-probe)
//     --json PATH      also writes the DeviceInfo and the timings as JSON
//
// Only standard PTP is sent (GetDeviceInfo); its codes are named from the MTP 1.1 specification
// (USB-IF), which publishes PTP's operations, events and properties. Vendor codes are printed as
// numbers only. Serial numbers are never printed or written.

import Foundation
import ImageCaptureCore

// MARK: - Standard PTP names (MTP 1.1, sections 5 and Appendix B to D)

let operationNames: [UInt16: String] = [
    0x1001: "GetDeviceInfo", 0x1002: "OpenSession", 0x1003: "CloseSession", 0x1004: "GetStorageIDs",
    0x1005: "GetStorageInfo", 0x1006: "GetNumObjects", 0x1007: "GetObjectHandles", 0x1008: "GetObjectInfo",
    0x1009: "GetObject", 0x100A: "GetThumb", 0x100B: "DeleteObject", 0x100C: "SendObjectInfo",
    0x100D: "SendObject", 0x100E: "InitiateCapture", 0x100F: "FormatStore", 0x1010: "ResetDevice",
    0x1011: "SelfTest", 0x1012: "SetObjectProtection", 0x1013: "PowerDown", 0x1014: "GetDevicePropDesc",
    0x1015: "GetDevicePropValue", 0x1016: "SetDevicePropValue", 0x1017: "ResetDevicePropValue",
    0x1018: "TerminateOpenCapture", 0x1019: "MoveObject", 0x101A: "CopyObject", 0x101B: "GetPartialObject",
    0x101C: "InitiateOpenCapture",
    0x9801: "GetObjectPropsSupported", 0x9802: "GetObjectPropDesc", 0x9803: "GetObjectPropValue",
    0x9804: "SetObjectPropValue", 0x9805: "GetObjectPropList", 0x9806: "SetObjectPropList",
    0x9807: "GetInterdependentPropDesc", 0x9808: "SendObjectPropList", 0x9810: "GetObjectReferences",
    0x9811: "SetObjectReferences",
]

let eventNames: [UInt16: String] = [
    0x4001: "CancelTransaction", 0x4002: "ObjectAdded", 0x4003: "ObjectRemoved", 0x4004: "StoreAdded",
    0x4005: "StoreRemoved", 0x4006: "DevicePropChanged", 0x4007: "ObjectInfoChanged",
    0x4008: "DeviceInfoChanged", 0x4009: "RequestObjectTransfer", 0x400A: "StoreFull", 0x400B: "DeviceReset",
    0x400C: "StorageInfoChanged", 0x400D: "CaptureComplete", 0x400E: "UnreportedStatus",
]

let propertyNames: [UInt16: String] = [
    0x5001: "BatteryLevel", 0x5002: "FunctionalMode", 0x5003: "ImageSize", 0x5004: "CompressionSetting",
    0x5005: "WhiteBalance", 0x5006: "RGBGain", 0x5007: "FNumber", 0x5008: "FocalLength",
    0x5009: "FocusDistance", 0x500A: "FocusMode", 0x500B: "ExposureMeteringMode", 0x500C: "FlashMode",
    0x500D: "ExposureTime", 0x500E: "ExposureProgramMode", 0x500F: "ExposureIndex",
    0x5010: "ExposureBiasCompensation", 0x5011: "DateTime", 0x5012: "CaptureDelay",
    0x5013: "StillCaptureMode", 0x5014: "Contrast", 0x5015: "Sharpness", 0x5016: "DigitalZoom",
    0x5017: "EffectMode", 0x5018: "BurstNumber", 0x5019: "BurstInterval", 0x501A: "TimelapseNumber",
    0x501B: "TimelapseInterval", 0x501C: "FocusMeteringMode", 0x501D: "UploadURL", 0x501E: "Artist",
    0x501F: "CopyrightInfo",
]

func hex(_ code: UInt16) -> String {
    String(format: "0x%04X", code)
}

func describe(_ codes: [UInt16], _ names: [UInt16: String]) -> (standard: [String], vendor: [String]) {
    var standard: [String] = [], vendor: [String] = []
    for code in codes {
        if let name = names[code] {
            standard.append(name)
        } else {
            vendor.append(hex(code))
        }
    }
    return (standard, vendor)
}

// MARK: - PTP containers (little-endian)

struct Reader {
    let data: Data
    var offset = 0
    init(_ data: Data) {
        self.data = data
    }

    mutating func u8() -> UInt8? {
        guard offset + 1 <= data.count else { return nil }
        defer { offset += 1 }
        return data[data.startIndex + offset]
    }

    mutating func u16() -> UInt16? {
        guard let a = u8(), let b = u8() else { return nil }
        return UInt16(a) | UInt16(b) << 8
    }

    mutating func u32() -> UInt32? {
        guard let a = u16(), let b = u16() else { return nil }
        return UInt32(a) | UInt32(b) << 16
    }

    mutating func string() -> String? {
        guard let count = u8() else { return nil }
        var units: [UInt16] = []
        for _ in 0 ..< Int(count) {
            guard let unit = u16() else { return nil }
            if unit != 0 {
                units.append(unit)
            }
        }
        return String(decoding: units, as: UTF16.self)
    }

    mutating func u16Array() -> [UInt16]? {
        guard let count = u32(), count < 10000 else { return nil }
        var values: [UInt16] = []
        for _ in 0 ..< count {
            guard let value = u16() else { return nil }
            values.append(value)
        }
        return values
    }
}

func operationRequest(code: UInt16, transaction: UInt32, parameters: [UInt32] = []) -> Data {
    var data = Data()
    func put32(_ value: UInt32) {
        withUnsafeBytes(of: value.littleEndian) { data.append(contentsOf: $0) }
    }
    func put16(_ value: UInt16) {
        withUnsafeBytes(of: value.littleEndian) { data.append(contentsOf: $0) }
    }
    put32(UInt32(12 + 4 * parameters.count))
    put16(1) // command block
    put16(code)
    put32(transaction)
    parameters.forEach(put32)
    return data
}

/// The data phase, with its container header taken off if ImageCaptureCore left one on.
func payload(_ data: Data) -> Data {
    var reader = Reader(data)
    if data.count >= 12, let length = reader.u32(), Int(length) == data.count, reader.u16() == 2 {
        return data.dropFirst(12)
    }
    return data
}

struct DeviceInfo: Codable {
    var standardVersion: UInt16
    var vendorExtensionID: UInt32
    var vendorExtensionVersion: UInt16
    var vendorExtensionDescription: String
    var functionalMode: UInt16
    var operations: [UInt16]
    var events: [UInt16]
    var properties: [UInt16]
    var captureFormats: [UInt16]
    var imageFormats: [UInt16]
    var manufacturer: String
    var model: String
    var deviceVersion: String
}

func parseDeviceInfo(_ data: Data) -> DeviceInfo? {
    var r = Reader(payload(data))
    guard let standardVersion = r.u16(), let vendorID = r.u32(), let vendorVersion = r.u16(),
          let vendorDescription = r.string(), let functionalMode = r.u16(),
          let operations = r.u16Array(), let events = r.u16Array(), let properties = r.u16Array(),
          let captureFormats = r.u16Array(), let imageFormats = r.u16Array(),
          let manufacturer = r.string(), let model = r.string(), let deviceVersion = r.string()
    else { return nil }
    // The serial number follows; it is deliberately not read.
    return DeviceInfo(
        standardVersion: standardVersion, vendorExtensionID: vendorID, vendorExtensionVersion: vendorVersion,
        vendorExtensionDescription: vendorDescription, functionalMode: functionalMode, operations: operations,
        events: events, properties: properties, captureFormats: captureFormats, imageFormats: imageFormats,
        manufacturer: manufacturer, model: model, deviceVersion: deviceVersion,
    )
}

// MARK: - Options

struct Options {
    var watch = false
    var shoot = 0
    var minutes = 3.0
    var directory = URL(fileURLWithPath: "/tmp/tether-probe")
    var json: URL?

    init(_ arguments: [String]) {
        var rest = arguments.dropFirst()
        if rest.first == "watch" {
            watch = true; rest = rest.dropFirst()
        }
        var seen = Set<String>()
        while let flag = rest.popFirst() {
            guard seen.insert(flag).inserted, let value = rest.popFirst(),
                  !value.isEmpty, !value.hasPrefix("--") else { exit(2) }
            switch flag {
            case "--shoot":
                guard watch, let count = Int(value), (1 ... 30).contains(count) else { exit(2) }
                shoot = count
            case "--minutes":
                guard watch, let duration = Double(value), duration.isFinite,
                      duration > 0, duration <= 60 else { exit(2) }
                minutes = duration
            case "--dir":
                guard watch else { exit(2) }
                directory = URL(fileURLWithPath: value)
            case "--json": json = URL(fileURLWithPath: value)
            default:
                FileHandle.standardError.write(Data("unknown option \(flag)\n".utf8))
                exit(2)
            }
        }
    }
}

/// A reconnect gets a fresh generation. Explicit shutter requests apply only
/// to the original attachment, never to its replacement or a stale timer.
struct Connection {
    struct Request: Encodable {
        let sentAt: Double
        var filesObserved = 0
    }

    struct Session: Encodable {
        let generation: Int
        var model: String?
        var firmware: String?
        var canRequestShutter = false
        var requests: [Request] = []
        var published = 0
        var interrupted = 0
        var disconnected = false
        var failures: [String: Int] = [:]
    }

    private(set) var sessions: [Session] = []
    var generation: Int {
        sessions.count
    }

    var connected: Bool {
        sessions.last?.disconnected == false
    }

    var verified: Bool {
        connected && sessions.last?.model != nil
    }

    mutating func attach() {
        sessions.append(Session(generation: generation + 1))
    }

    mutating func identify(_ ticket: Int, model: String, firmware: String, capable: Bool) -> Bool {
        guard accepts(ticket), !model.isEmpty,
              sessions.first?.model.map({ $0 == model }) ?? true else { return false }
        sessions[ticket - 1].model = model
        sessions[ticket - 1].firmware = firmware
        sessions[ticket - 1].canRequestShutter = capable
        return true
    }

    mutating func remove(interrupted: Int = 0) {
        guard connected else { return }
        let index = generation - 1
        sessions[index].interrupted += interrupted
        sessions[index].disconnected = true
    }

    func accepts(_ ticket: Int) -> Bool {
        connected && generation == ticket
    }

    mutating func request(_ ticket: Int, capable: Bool, at time: Double) -> Bool {
        guard capable, ticket == 1, accepts(ticket), verified, sessions[0].canRequestShutter else { return false }
        sessions[0].requests.append(Request(sentAt: time))
        return true
    }

    /// Capture the request index at item arrival. A slow transfer can finish
    /// after another shutter request. RAW + JPEG may share one interval.
    mutating func published(_ ticket: Int, requestIndex: Int? = nil) {
        guard accepts(ticket), verified else { return }
        sessions[ticket - 1].published += 1
        if let requestIndex, sessions[ticket - 1].requests.indices.contains(requestIndex) {
            sessions[ticket - 1].requests[requestIndex].filesObserved += 1
        }
    }

    mutating func fail(_ reason: String) {
        guard connected else { return }
        let index = generation - 1
        sessions[index].failures[reason, default: 0] += 1
    }

    /// This describes the run, never a hardware compatibility verdict.
    func outcome(watch: Bool, requested: Int) -> String {
        guard let current = sessions.last else { return "no-camera" }
        guard verified else { return connected ? "not-identified" : "disconnected" }
        guard sessions.allSatisfy({ $0.model != nil && $0.failures.isEmpty && $0.interrupted == 0 })
        else { return "incomplete" }
        guard watch else { return "identified" }
        let requests = sessions[0].requests
        guard requests.count == requested else { return "requests-incomplete" }
        guard requests.allSatisfy({ $0.filesObserved > 0 }) else { return "files-incomplete" }
        guard current.published > 0 else { return "no-new-files" }
        return "files-received"
    }
}

struct Transfer {
    let directory: URL
    let name: String
    let size: Int64
    let ticket: Int

    init(_ root: URL, name: String, size: Int64, ticket: Int) throws {
        guard !name.isEmpty, !name.hasPrefix("."), !name.contains("/"), !name.contains(":"),
              !name.contains("\0"), size > 0 else { throw CocoaError(.fileReadInvalidFileName) }
        directory = root.appendingPathComponent(".incoming-" + UUID().uuidString, isDirectory: true)
        self.name = name
        self.size = size
        self.ticket = ticket
        try FileManager.default.createDirectory(
            at: directory,
            withIntermediateDirectories: false,
            attributes: [.posixPermissions: 0o700],
        )
    }

    var options: [ICDownloadOption: Any] {
        [
            .downloadsDirectoryURL: directory,
            .saveAsFilename: name,
            .overwrite: false,
            .deleteAfterSuccessfulDownload: false,
            .truncateAfterSuccessfulDownload: false,
            .sidecarFiles: false,
        ]
    }

    func discard() {
        try? FileManager.default.removeItem(at: directory)
    }

    func publish(_ connection: Connection, returned: String?) throws {
        guard connection.accepts(ticket), connection.verified,
              returned == name else { throw CocoaError(.fileReadUnknown) }
        let staged = directory.appendingPathComponent(name)
        let attrs = try FileManager.default.attributesOfItem(atPath: staged.path)
        guard attrs[.type] as? FileAttributeType == .typeRegular,
              (attrs[.size] as? NSNumber)?.int64Value == size else { throw CocoaError(.fileReadCorruptFile) }
        // Atomic, on the same volume. A collision or unsupported filesystem
        // is a failure, never an invitation to replace an existing original.
        try FileManager.default.linkItem(
            at: staged,
            to: directory.deletingLastPathComponent().appendingPathComponent(name),
        )
    }
}

func selfTest() throws {
    let fm = FileManager.default
    let root = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try fm.createDirectory(at: root, withIntermediateDirectories: false)
    defer { try? fm.removeItem(at: root) }
    var connection = Connection()
    connection.attach()
    let ticket = connection.generation
    precondition(Connection().outcome(watch: false, requested: 0) == "no-camera")
    precondition(!connection.request(ticket, capable: true, at: 2))
    precondition(connection.identify(ticket, model: "Sony test", firmware: "1", capable: true))
    precondition(connection.outcome(watch: false, requested: 0) == "identified")
    precondition(connection.request(ticket, capable: true, at: 2) && !connection.request(ticket, capable: false, at: 2))
    let name = "test.arw"
    let final = root.appendingPathComponent(name)
    let bytes = Data([1, 2, 3])
    func attempt(_ data: Data, _ expected: Bool, _ generation: Int) throws {
        let t = try Transfer(root, name: name, size: 3, ticket: generation)
        defer { t.discard() }
        for option: ICDownloadOption in [.overwrite, .deleteAfterSuccessfulDownload, .truncateAfterSuccessfulDownload] {
            precondition(t.options[option] as? Bool == false)
        }
        try data.write(to: t.directory.appendingPathComponent(name))
        let ok = (try? t.publish(connection, returned: name)) != nil
        precondition(ok == expected)
    }
    precondition((try? Transfer(root, name: "../test", size: 3, ticket: ticket)) == nil)
    try attempt(bytes.prefix(2), false, ticket)
    connection.remove(interrupted: 1)
    precondition(!connection.request(ticket, capable: true, at: 2))
    try attempt(bytes, false, ticket)
    connection.attach()
    let second = connection.generation
    precondition(!connection.verified && connection.outcome(watch: true, requested: 1) == "not-identified")
    precondition(!connection.identify(ticket, model: "Sony test", firmware: "1", capable: true))
    precondition(!connection.identify(second, model: "other", firmware: "1", capable: true))
    try attempt(bytes, false, second)
    precondition(connection.identify(second, model: "Sony test", firmware: "1", capable: true))
    precondition(!connection.request(second, capable: true, at: 2))
    connection.published(ticket)
    precondition(connection.sessions[1].published == 0)
    try attempt(bytes, false, ticket)
    try attempt(bytes, true, connection.generation)
    try attempt(Data([9, 9, 9]), false, connection.generation)
    connection.published(second)
    precondition(connection.sessions[0].requests.count == 1 && connection.sessions[1].requests.isEmpty)
    precondition(connection.sessions[0].interrupted == 1 && connection.sessions[1].published == 1)
    precondition(connection.outcome(watch: true, requested: 1) == "incomplete")
    var burst = Connection()
    burst.attach()
    precondition(burst.identify(1, model: "Sony test", firmware: "1", capable: true))
    precondition(burst.request(1, capable: true, at: 2))
    precondition(burst.request(1, capable: true, at: 8))
    burst.published(1, requestIndex: 0)
    burst.published(1, requestIndex: 0)
    precondition(burst.outcome(watch: true, requested: 2) == "files-incomplete")
    burst.published(1, requestIndex: 1)
    precondition(burst.outcome(watch: true, requested: 2) == "files-received")
    var clean = Connection()
    clean.attach()
    precondition(clean.identify(1, model: "Sony test", firmware: "1", capable: false))
    precondition(!clean.request(1, capable: true, at: 2))
    precondition(clean.outcome(watch: true, requested: 1) == "requests-incomplete")
    precondition(clean.outcome(watch: true, requested: 0) == "no-new-files")
    clean.published(1)
    clean.remove()
    clean.attach()
    precondition(clean.identify(2, model: "Sony test", firmware: "1", capable: true))
    precondition(clean.outcome(watch: true, requested: 0) == "no-new-files")
    clean.published(2)
    precondition(clean.outcome(watch: true, requested: 0) == "files-received")
    clean.fail("collision")
    precondition(clean.outcome(watch: true, requested: 0) == "incomplete")
    let contents = try Data(contentsOf: final)
    let remaining = try fm.contentsOfDirectory(atPath: root.path)
    precondition(contents == bytes && remaining == [name])
    print(
        "PASS: capability, disconnect, reconnect, stale callbacks, paths, short write, publish, collision, cleanup, source protection",
    )
}

// MARK: - Probe

struct Timing: Codable {
    var generation: Int
    var file: String
    var bytes: Int
    var requestedAt: Double? // seconds since the session opened: requestTakePicture
    var firstEventAt: Double? // the first PTP event after it
    var itemAddedAt: Double // didAddItems
    var downloadedAt: Double // the file complete on disk
}

final class Probe: NSObject, ICDeviceBrowserDelegate, ICCameraDeviceDelegate {
    let options: Options
    let browser = ICDeviceBrowser()
    var cameras: [ICCameraDevice] = []
    var sessionStart = ProcessInfo.processInfo.systemUptime
    var ready = false
    var connection = Connection()
    var pending = [URL: Transfer]()
    var transfers = [URL: Progress]()
    var earlyFiles = [ICCameraFile]()
    var productID: Int32?
    var deviceID: String?
    var finished = false
    var transaction: UInt32 = 1
    var report: [String: Any] = [:]
    var timings: [Timing] = []
    var firstEventAfterRequest: Double?
    var known = Set<String>()

    init(options: Options) {
        self.options = options
        super.init()
    }

    func now() -> Double {
        ProcessInfo.processInfo.systemUptime - sessionStart
    }

    func log(_ message: String) {
        print(String(format: "[%8.3f] ", now()) + message)
        fflush(stdout)
    }

    func start() {
        browser.delegate = self
        browser.browsedDeviceTypeMask = ICDeviceTypeMask(
            rawValue: ICDeviceTypeMask.camera.rawValue
                | ICDeviceLocationTypeMask.local.rawValue,
        )!
        browser.start()
        if options.watch {
            DispatchQueue.main.asyncAfter(deadline: .now() + options.minutes * 60) { self.finish() }
        }
        log("browsing for a Sony USB camera")
        DispatchQueue.main.asyncAfter(deadline: .now() + 12) {
            if self.connection.generation == 0 {
                self.log("no camera found in 12 s; is it on, connected, and in PC Remote or MTP/PTP USB mode?")
                self.finish()
            }
        }
    }

    // MARK: ICDeviceBrowserDelegate

    func deviceBrowser(_: ICDeviceBrowser, didAdd device: ICDevice, moreComing _: Bool) {
        guard let camera = device as? ICCameraDevice, !finished, cameras.isEmpty,
              camera.usbVendorID == 0x054C,
              camera.transportType == ICDeviceTransport.transportTypeUSB.rawValue else { return }
        // Keep the device identifier only in memory. Don't switch bodies during a watch.
        if let productID, productID != camera.usbProductID {
            return
        }
        if let deviceID, deviceID != camera.uuidString {
            return
        }
        productID = camera.usbProductID
        deviceID = camera.uuidString
        connection.attach()
        cameras.append(camera)
        report = [:]
        report["connections"] = connection.generation
        let ticket = connection.generation
        DispatchQueue.main.asyncAfter(deadline: .now() + 60) {
            guard self.connection.accepts(ticket), !self.connection.verified else { return }
            self.log("session, catalog or device info timed out")
            self.finish()
        }
        let transport = camera.transportType ?? "?"
        log("found \(camera.name ?? "camera") (\(camera.productKind ?? "?"), transport \(transport), "
            +
            "usb vendor \(String(format: "0x%04X", camera.usbVendorID)) product \(String(format: "0x%04X", camera.usbProductID)))")
        report["name"] = camera.name
        report["transport"] = transport
        report["usbVendorID"] = camera.usbVendorID
        report["usbProductID"] = camera.usbProductID
        camera.delegate = self
        sessionStart = ProcessInfo.processInfo.systemUptime

        camera.requestOpenSession()
    }

    func deviceBrowser(_: ICDeviceBrowser, didRemove device: ICDevice, moreGoing _: Bool) {
        disconnect(device)
    }

    func disconnect(_ device: ICDevice) {
        guard device === cameras.first else { return }
        connection.remove(interrupted: pending.count)
        earlyFiles.removeAll()
        ready = false
        known.removeAll()
        firstEventAfterRequest = nil
        cameras.removeAll()
        device.delegate = nil
        cancelTransfers()
        log("camera disconnected, cancelled all pending requests")
        if !options.watch {
            finish()
        }
    }

    func cancelTransfers() {
        for progress in transfers.values {
            progress.cancel()
        }
        transfers.removeAll()
        for transfer in pending.values {
            transfer.discard()
        }
        pending.removeAll()
    }

    // MARK: ICDeviceDelegate

    func device(_ device: ICDevice, didOpenSessionWithError error: Error?) {
        guard device === cameras.first else { return }
        if let error {
            log("open session failed: \(error)")
            finish()
            return
        }
        log("session open; capabilities: \(device.capabilities.sorted().joined(separator: ", "))")
        report["capabilities"] = device.capabilities.sorted()
    }

    func deviceDidBecomeReady(withCompleteContentCatalog device: ICCameraDevice) {
        guard device === cameras.first, !ready else { return }
        ready = true
        let files = device.mediaFiles?.count ?? 0
        known = Set(device.mediaFiles?.compactMap { ($0 as? ICCameraFile)?.name } ?? [])
        log("catalog complete: \(files) files on the camera; tetheredCaptureEnabled \(device.tetheredCaptureEnabled); "
            + "battery \(device.batteryLevelAvailable ? "\(device.batteryLevel)%" : "n/a")")
        report["filesOnCamera"] = files
        report["tetheredCaptureEnabled"] = device.tetheredCaptureEnabled
        report["catalogSeconds"] = now()
        getDeviceInfo(device)
    }

    func getDeviceInfo(_ camera: ICCameraDevice) {
        let command = operationRequest(code: 0x1001, transaction: transaction)
        transaction += 1
        let sent = now()
        let ticket = connection.generation
        camera.requestSendPTPCommand(command, outData: nil) { data, response, error in
            DispatchQueue.main.async {
                guard self.connection.accepts(ticket), camera === self.cameras.first else { return }
                self.deviceInfo(camera, data, response, error, sent)
            }
        }
    }

    func deviceInfo(_ camera: ICCameraDevice, _ data: Data, _ response: Data, _ error: Error?, _ sent: Double) {
        var r = Reader(response)
        _ = r.u32(); _ = r.u16()
        let code = r.u16() ?? 0
        log(String(
            format: "GetDeviceInfo: %d bytes, response %@ in %.0f ms%@",
            data.count,
            hex(code),
            (now() - sent) * 1000,
            error.map { ", error \($0)" } ?? "",
        ))
        guard error == nil, code == 0x2001, let info = parseDeviceInfo(data),
              connection.identify(
                  connection.generation,
                  model: info.model,
                  firmware: info.deviceVersion,
                  capable: camera.capabilities
                      .contains(ICDeviceCapability.cameraDeviceCanTakePicture.rawValue),
              )
        else {
            log("DeviceInfo unavailable or camera changed")
            return finish()
        }
        let ops = describe(info.operations, operationNames)
        let events = describe(info.events, eventNames)
        let props = describe(info.properties, propertyNames)
        print("""
        ---- DeviceInfo
        manufacturer   \(info.manufacturer)
        model          \(info.model)
        version        \(info.deviceVersion)
        PTP version    \(info.standardVersion)
        vendor ext.    ID \(info.vendorExtensionID), version \(info.vendorExtensionVersion), "\(info
            .vendorExtensionDescription)"
        functional     \(info.functionalMode)
        operations     \(info.operations.count): standard \(ops.standard.joined(separator: " "))
                       vendor (\(ops.vendor.count)): \(ops.vendor.joined(separator: " "))
        events         \(info.events.count): standard \(events.standard.joined(separator: " "))
                       vendor (\(events.vendor.count)): \(events.vendor.joined(separator: " "))
        properties     \(info.properties.count): standard \(props.standard.joined(separator: " "))
                       vendor (\(props.vendor.count)): \(props.vendor.joined(separator: " "))
        capture fmts   \(info.captureFormats.map(hex).joined(separator: " "))
        image fmts     \(info.imageFormats.map(hex).joined(separator: " "))
        ----
        """)
        if let encoded = try? JSONEncoder().encode(info),
           let object = try? JSONSerialization.jsonObject(with: encoded) {
            report["deviceInfo"] = object
        }
        afterInfo(camera)
    }

    func afterInfo(_ camera: ICCameraDevice) {
        guard options.watch else { return finish() }
        do { try FileManager.default.createDirectory(at: options.directory, withIntermediateDirectories: true) }
        catch { connection.fail("destination"); log("destination unavailable"); return finish() }
        let queued = earlyFiles
        earlyFiles.removeAll()
        cameraDevice(camera, didAdd: queued)
        let ticket = connection.generation
        guard ticket == 1 else { log("reconnected in receive-only mode"); return }
        log("watching for \(options.minutes) min; press the shutter on the camera"
            + (options.shoot > 0 ? ", or wait for \(options.shoot) requested pictures" : ""))
        for index in 0 ..< options.shoot {
            DispatchQueue.main.asyncAfter(deadline: .now() + 2 + 6 * Double(index)) {
                guard !self.finished, camera === self.cameras.first, self.connection.accepts(ticket) else { return }
                guard self.connection.request(
                    ticket,
                    capable: camera.capabilities
                        .contains(ICDeviceCapability.cameraDeviceCanTakePicture.rawValue),
                    at: self.now(),
                )
                else {
                    self.log("requestTakePicture skipped: camera does not advertise this capability")
                    return
                }
                self.firstEventAfterRequest = nil
                self.log("requestTakePicture")
                camera.requestTakePicture()
            }
        }
    }

    func event(_ data: Data) {
        var r = Reader(data)
        _ = r.u32(); _ = r.u16()
        let code = r.u16() ?? 0
        _ = r.u32()
        var parameters: [String] = []
        while let value = r.u32() {
            parameters.append(String(format: "0x%08X", value))
        }
        let ticket = connection.generation
        DispatchQueue.main.async {
            guard self.connection.accepts(ticket) else { return }
            if self.connection.sessions.last?.requests.last != nil, self.firstEventAfterRequest == nil {
                self.firstEventAfterRequest = self.now()
            }
            self.log("event \(eventNames[code] ?? hex(code)) \(parameters.joined(separator: " "))")
        }
    }

    // MARK: ICCameraDeviceDelegate

    func cameraDevice(_ camera: ICCameraDevice, didAdd items: [ICCameraItem]) {
        guard options.watch, camera === cameras.first, ready, !finished else { return }
        guard connection.verified else {
            earlyFiles.append(contentsOf: items.compactMap { $0 as? ICCameraFile })
            return
        }
        for case let file as ICCameraFile in items where !known.contains(file.name ?? "") {
            known.insert(file.name ?? "")
            let added = now()
            log("new file \(file.name ?? "?") (\(file.fileSize) bytes, \(file.uti ?? "?"))")
            let requestIndex = connection.sessions.last?.requests.indices.last
            let requested = connection.sessions.last?.requests.last?.sentAt, firstEvent = firstEventAfterRequest
            guard let filename = file.name, let transfer = try? Transfer(
                options.directory,
                name: filename,
                size: Int64(file.fileSize),
                ticket: connection.generation,
            ) else { connection.fail("staging"); log("unsafe or unavailable destination"); continue }
            pending[transfer.directory] = transfer
            transfers[transfer.directory] = file.requestDownload(options: transfer.options) { name, error in
                DispatchQueue.main.async {
                    defer { transfer.discard() }
                    guard self.pending.removeValue(forKey: transfer.directory) != nil else { return }
                    self.transfers[transfer.directory] = nil
                    let done = self.now()
                    if let error {
                        self.connection.fail("download")
                        self.log("download of \(file.name ?? "?") failed: \(error)")
                        return
                    }
                    do { try transfer.publish(self.connection, returned: name) }
                    catch { self.connection.fail("publish"); self.log("not published: \(error)"); return }
                    self.connection.published(transfer.ticket, requestIndex: requestIndex)
                    let timing = Timing(
                        generation: transfer.ticket,
                        file: name ?? file.name ?? "?",
                        bytes: Int(file.fileSize),
                        requestedAt: requested,
                        firstEventAt: firstEvent,
                        itemAddedAt: added,
                        downloadedAt: done,
                    )
                    self.timings.append(timing)
                    let mbps = Double(file.fileSize) / 1_000_000 / max(done - added, 0.001)
                    self.log(String(
                        format: "downloaded %@: %.2f s after it appeared (%.0f MB/s)%@",
                        timing.file,
                        done - added,
                        mbps,
                        requested.map { String(format: "; %.2f s after requestTakePicture", done - $0) } ?? "",
                    ))
                }
            }
        }
    }

    func cameraDevice(_: ICCameraDevice, didRemove items: [ICCameraItem]) {
        log("removed \(items.count) items")
    }

    func cameraDevice(_: ICCameraDevice, didReceiveThumbnail _: CGImage?, for _: ICCameraItem, error _: Error?) {}
    func cameraDevice(
        _: ICCameraDevice,
        didReceiveMetadata _: [AnyHashable: Any]?,
        for _: ICCameraItem,
        error _: Error?,
    ) {}
    func cameraDevice(_: ICCameraDevice, didRenameItems _: [ICCameraItem]) {}
    func cameraDeviceDidChangeCapability(_ camera: ICCameraDevice) {
        log("capabilities changed: \(camera.capabilities.sorted().joined(separator: ", "))")
    }

    func cameraDevice(_ camera: ICCameraDevice, didReceivePTPEvent eventData: Data) {
        guard camera === cameras.first else { return }
        event(eventData)
    }

    func cameraDeviceDidRemoveAccessRestriction(_: ICDevice) {}
    func cameraDeviceDidEnableAccessRestriction(_: ICDevice) {}
    func didRemove(_ device: ICDevice) {
        disconnect(device)
    }

    func device(_ device: ICDevice, didCloseSessionWithError _: Error?) {
        if !finished {
            disconnect(device)
        }
    }

    func device(_ device: ICDevice, didEncounterError error: Error?) {
        guard device === cameras.first else { return }
        if error != nil {
            connection.fail("device")
        }
        log("device error: \(error.map { "\($0)" } ?? "?")")
    }

    func finish() {
        guard !finished else { return }
        finished = true
        if !pending.isEmpty {
            connection.fail("unfinished-transfers")
        }
        let outcome = connection.outcome(watch: options.watch, requested: options.shoot)
        report["outcome"] = outcome
        report["sessions"] = try? JSONSerialization.jsonObject(with: JSONEncoder().encode(connection.sessions))
        report["requestedShots"] = options.shoot
        log("probe outcome: \(outcome)")
        var status: Int32 = (outcome == "identified" || outcome == "files-received") ? 0 : 3
        connection.remove()
        cancelTransfers()
        report["timings"] = timings.map { timing -> [String: Any] in
            var entry: [String: Any] = [
                "generation": timing.generation,
                "file": timing.file,
                "bytes": timing.bytes,
                "itemAddedAt": timing.itemAddedAt,
                "downloadedAt": timing.downloadedAt,
            ]
            entry["requestedAt"] = timing.requestedAt
            entry["firstEventAt"] = timing.firstEventAt
            return entry
        }
        report["macOS"] = ProcessInfo.processInfo.operatingSystemVersionString
        if let url = options.json {
            do {
                let data = try JSONSerialization.data(withJSONObject: report, options: [.prettyPrinted, .sortedKeys])
                try data.write(to: url, options: .withoutOverwriting)
                log("wrote \(url.path)")
            } catch {
                log("report not saved: \(error)")
                status = 4
            }
        }
        cameras.first?.requestCloseSession()
        let code = status
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { exit(code) }
    }
}

if CommandLine.arguments.dropFirst() == ["--self-test"] {
    try selfTest(); exit(0)
}

let options = Options(CommandLine.arguments)
let probe = Probe(options: options)
probe.start()
RunLoop.main.run()
