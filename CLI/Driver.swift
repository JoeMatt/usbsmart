//
//  Driver.swift
//
//  Finds the USBSmart driver for a disk and asks it for pages. The structures here mirror
//  Driver/USBSmartShared.h.
//

import Foundation
import IOKit

/// The driver's whole command set (USBSmartCommand in the driver). All read-only except
/// selfTest, which starts or stops one of the drive's own background self-tests. The two NVMe
/// commands are for a drive behind a JMicron NVMe bridge, which takes none of the others.
enum SmartCommand: UInt32 {
    case identify = 0
    case readData = 1
    case readThresholds = 2
    case returnStatus = 3
    case readLog = 4
    case selfTest = 5
    case nvmeIdentify = 6
    case nvmeSmartLog = 7

    /// Bytes the bridge should hand over for a read (the driver returns the first 512).
    var transferBytes: UInt64 {
        switch self {
        case .returnStatus, .selfTest: return 0
        case .nvmeIdentify: return 4096
        default: return 512
        }
    }
}

/// The drive a command is for (USBSmartSlot in the driver). Two-bay ASMedia ASM1352R bridges
/// show one combined disk and pick a member drive from a reserved protocol value.
enum MemberSlot: UInt32, CaseIterable {
    case host = 0
    case asm1352r0 = 1
    case asm1352r1 = 2

    /// Member number shown to people, counting from 1; nil for the disk the Mac sees.
    var member: Int? {
        switch self {
        case .host: return nil
        case .asm1352r0: return 1
        case .asm1352r1: return 2
        }
    }

    static func member(_ number: Int) -> MemberSlot? {
        number == 1 ? .asm1352r0 : number == 2 ? .asm1352r1 : nil
    }

    /// Status and self-test commands can't name a member (the bridge has no form for them).
    func allows(_ command: SmartCommand) -> Bool {
        self == .host || [.identify, .readData, .readThresholds, .readLog].contains(command)
    }
}

/// USBSmartReply, decoded.
struct Reply {
    static let size = 592

    let sendResult: Int32
    let taskStatus: UInt32
    let serviceResponse: UInt32
    let realizedBytes: UInt64
    let senseValid: Bool
    let cdb: [UInt8]
    let sense: [UInt8]
    let refused: Bool
    /// 0 for ATA commands. For an NVMe command, which is three transfers to the bridge, the last
    /// one attempted (1 command, 2 data, 3 bridge reply); the fields above describe that one.
    let nvmePhase: UInt8
    let nvmeReplyValid: Bool
    let nvmeStatus: UInt16
    let data: [UInt8]

    init?(_ bytes: [UInt8]) {
        guard bytes.count >= Reply.size, bytes.le32(0) == 1 else { return nil }
        sendResult = Int32(bitPattern: bytes.le32(4))
        taskStatus = bytes.le32(8)
        serviceResponse = bytes.le32(12)
        realizedBytes = UInt64(bytes.le32(16)) | UInt64(bytes.le32(20)) << 32
        senseValid = bytes[24] != 0
        cdb = Array(bytes[26..<42])
        sense = Array(bytes[42..<74])
        refused = bytes[74] != 0
        nvmePhase = bytes[75]
        nvmeReplyValid = bytes[76] != 0
        nvmeStatus = bytes.le16(77)
        data = Array(bytes[80..<592])
    }

    /// kSCSIServiceResponse_TASK_COMPLETE with kSCSITaskStatus_GOOD.
    /// For an NVMe command, also the bridge's signed reply saying the drive reported success.
    var succeeded: Bool {
        guard !refused, sendResult == 0, serviceResponse == 2, taskStatus == 0 else { return false }
        return nvmePhase == 0 || (nvmePhase == 3 && nvmeReplyValid && nvmeStatus == 0)
    }

    /// One line for error messages.
    var failure: String {
        if refused {
            return "the driver's safety check refused the command (CDB " + cdb.hex + ")"
        }
        let transport = sendResult == 0 && serviceResponse == 2 && taskStatus == 0
        if nvmePhase == 3, transport {
            return nvmeReplyValid ? String(format: "the drive answered with NVMe status 0x%x", nvmeStatus)
                                  : "the bridge's reply was incomplete or did not carry its NVMe signature"
        }
        var text = String(format: "UserSendCDB 0x%08x, service response %u, task status %u",
                          UInt32(bitPattern: sendResult), serviceResponse, taskStatus)
        if nvmePhase != 0 {
            let names = ["", "sending the command", "reading the data", "reading the bridge's reply"]
            text = "transfer \(nvmePhase) of 3 (\(names[Int(min(nvmePhase, 3))])): " + text
        }
        if senseValid {
            text += ", sense " + sense.prefix(22).hex
        }
        return text
    }
}

enum DriverError: Error, CustomStringConvertible {
    case noSuchDisk(String)
    case notAttached(String, String)
    case openFailed(kern_return_t)
    case callFailed(kern_return_t)
    case badReply
    case notForMember(SmartCommand)

    var description: String {
        switch self {
        case .notForMember(let command):
            return "\(command) can't be sent to one member drive; the bridge only passes reads to a member."
        case .noSuchDisk(let name):
            return "\(name): no such disk."
        case .notAttached(let name, let stack):
            return """
                \(name): the USBSmart driver is not attached to this disk (\(stack)).
                Activate it in /Applications/USBSmart.app, then unplug and replug the dock. \
                Only bridges listed in the driver's Info.plist are matched.
                """
        case .openFailed(let code):
            return String(format: "Could not connect to the driver (0x%08x).", UInt32(bitPattern: code))
        case .callFailed(let code):
            return String(format: "The driver rejected the request (0x%08x).", UInt32(bitPattern: code))
        case .badReply:
            return "The driver's reply was not understood (version mismatch between usbsmart and the driver?)."
        }
    }
}

/// A disk the driver is attached to.
final class SmartDisk {
    /// The disk's BSD name, or for a disk macOS gave none, the driver's registry ID ("0x100036c34").
    /// `find` takes either.
    let bsdName: String
    /// True when macOS gave the disk no BSD name.
    var isUnnamed: Bool { bsdName.hasPrefix("0x") }
    let service: io_service_t
    /// Which drive behind the bridge to read (USBSmartSlot in the driver): .host for the disk the
    /// Mac sees, or one member of a two-bay ASMedia ASM1352R. Only reads may name a member.
    var slot: MemberSlot = .host
    /// True when the driver matched the bridge as a JMicron NVMe bridge (USBSmartBridge in the
    /// matched personality, kUSBSmartBridgeKey in the driver). Such a disk takes only the two
    /// NVMe commands; every other disk takes only the ATA ones.
    let isNVMe: Bool
    /// The disk's size as macOS sees it.
    let mediaBytes: UInt64?
    /// Called with each command and its reply (--debug).
    var trace: ((SmartCommand, Reply) -> Void)?

    init(bsdName: String, service: io_service_t, mediaBytes: UInt64? = nil) {
        self.bsdName = bsdName
        self.service = service
        self.mediaBytes = mediaBytes
        isNVMe = (SmartDisk.property(service, "USBSmartBridge") as? String) == "jmicron-nvme"
    }

    deinit { IOObjectRelease(service) }

    var registryID: UInt64 {
        var id: UInt64 = 0
        IORegistryEntryGetRegistryEntryID(service, &id)
        return id
    }

    /// Finds a disk by BSD name. A name starting with 0x is the driver's registry ID, for a disk
    /// without a BSD name.
    static func find(_ name: String, physicalOnly: Bool = false) throws -> SmartDisk {
        let bsdName = name.hasPrefix("/dev/") ? String(name.dropFirst(5)) : name
        if bsdName.lowercased().hasPrefix("0x") {
            guard let id = UInt64(bsdName.dropFirst(2), radix: 16),
                  let disk = all().first(where: { $0.registryID == id }) else {
                throw DriverError.noSuchDisk(bsdName)
            }
            return disk
        }
        guard let matching = IOBSDNameMatching(kIOMainPortDefault, 0, bsdName) else {
            throw DriverError.noSuchDisk(bsdName)
        }
        let media = IOServiceGetMatchingService(kIOMainPortDefault, matching)
        guard media != 0 else { throw DriverError.noSuchDisk(bsdName) }
        return try disk(on: media, bsdName: bsdName, physicalOnly: physicalOnly)
    }

    /// Walks up from the disk's IOMedia, whose reference it takes over, to the driver's service.
    private static func disk(on media: io_service_t, bsdName: String?, physicalOnly: Bool) throws -> SmartDisk {
        let mediaBytes = (property(media, "Size") as? NSNumber)?.uint64Value

        var entry = media
        var classes: [String] = []
        while true {
            let className = IOObjectCopyClass(entry)?.takeRetainedValue() as String? ?? "?"
            if isDriver(entry) {
                var id: UInt64 = 0
                IORegistryEntryGetRegistryEntryID(entry, &id)
                return SmartDisk(bsdName: bsdName ?? "0x" + String(id, radix: 16), service: entry, mediaBytes: mediaBytes)
            }
            if className.contains("SCSI") || className.contains("USB") {
                classes.append(className)
            }
            var parent: io_registry_entry_t = 0
            let result = IORegistryEntryGetParentEntry(entry, kIOServicePlane, &parent)
            IOObjectRelease(entry)
            guard result == KERN_SUCCESS, parent != 0 else { break }
            // A synthesized APFS container can advertise Whole=true, but its ancestry
            // passes through other media before reaching the actual disk's driver.
            if physicalOnly, IOObjectConformsTo(parent, "IOMedia") != 0 {
                IOObjectRelease(parent)
                throw DriverError.notAttached(bsdName ?? "disk", "a logical media layer")
            }
            entry = parent
        }
        let stack = classes.isEmpty ? "not a SCSI or USB disk" : "its driver stack is " + classes.prefix(4).joined(separator: " ← ")
        throw DriverError.notAttached(bsdName ?? "disk", stack)
    }

    /// Every whole disk the driver is attached to: those with a BSD name, then those without. The
    /// driver sits below the disk's media, so it can read a disk macOS never gave a /dev node.
    /// This starts from the media because the driver's own service is not registered, and matching
    /// only returns registered services.
    static func all() -> [SmartDisk] {
        var iterator: io_iterator_t = 0
        guard IOServiceGetMatchingServices(kIOMainPortDefault, IOServiceMatching("IOMedia"), &iterator) == KERN_SUCCESS else {
            return []
        }
        defer { IOObjectRelease(iterator) }
        var named: [SmartDisk] = []
        var unnamed: [SmartDisk] = []
        while case let media = IOIteratorNext(iterator), media != 0 {
            guard let whole = property(media, "Whole") as? Bool, whole else {
                IOObjectRelease(media)
                continue
            }
            let name = property(media, "BSD Name") as? String
            guard let disk = try? disk(on: media, bsdName: name, physicalOnly: true) else { continue }
            if name == nil { unnamed.append(disk) } else { named.append(disk) }
        }
        return named.sorted { $0.bsdName.localizedStandardCompare($1.bsdName) == .orderedAscending }
            + unnamed.sorted { $0.registryID < $1.registryID }
    }

    /// macOS's power state for the disk, from IOPowerManagement on the driver's service. A registry
    /// read: nothing is sent to the drive. Nil when the registry doesn't say.
    var powerState: (current: Int, max: Int)? {
        guard let power = Self.property(service, "IOPowerManagement") as? [String: Any],
              let current = (power["CurrentPowerState"] as? NSNumber)?.intValue,
              let max = (power["MaxPowerState"] as? NSNumber)?.intValue else { return nil }
        return (current, max)
    }

    /// True when macOS has spun the drive down. An idle disk steps down in 20-second stages:
    /// Active (4), Idle (3), Standby (2), Sleep (1); kSBCPowerState* in IOSCSIBlockCommandsDevice.h.
    /// Measured on a Seagate Portable: a read at Idle took 0.4 s with no spin-up, at Standby 2.4 s
    /// and at Sleep 3.8 s, each with one. Any command sent at Standby or below, even IDENTIFY
    /// DEVICE, makes macOS spin the drive up first, so a scan that must not wake drives skips it.
    var isAsleep: Bool { powerState.map { $0.current <= Self.standbyPowerState } ?? false }
    private static let standbyPowerState = 2

    private static func isDriver(_ entry: io_registry_entry_t) -> Bool {
        (property(entry, "IOUserClass") as? String) == "USBSmartDevice"
    }

    private static func property(_ entry: io_registry_entry_t, _ key: String) -> Any? {
        IORegistryEntryCreateCFProperty(entry, key as CFString, kCFAllocatorDefault, 0)?.takeRetainedValue()
    }

    /// Sends one command and returns the driver's reply, whatever the drive answered.
    func run(_ command: SmartCommand, argument: UInt32 = 0) throws -> Reply {
        guard slot.allows(command) else { throw DriverError.notForMember(command) }
        var connection: io_connect_t = 0
        let opened = IOServiceOpen(service, mach_task_self_, 0, &connection)
        guard opened == KERN_SUCCESS else { throw DriverError.openFailed(opened) }
        defer { IOServiceClose(connection) }

        var input = [UInt8](repeating: 0, count: 8)
        let wire = command.rawValue | slot.rawValue << 8
        withUnsafeBytes(of: wire.littleEndian) { input.replaceSubrange(0..<4, with: $0) }
        withUnsafeBytes(of: argument.littleEndian) { input.replaceSubrange(4..<8, with: $0) }
        var output = [UInt8](repeating: 0, count: Reply.size)
        var outputSize = output.count
        let result = IOConnectCallStructMethod(connection, 0, input, input.count, &output, &outputSize)
        guard result == KERN_SUCCESS else { throw DriverError.callFailed(result) }
        guard outputSize >= Reply.size, let reply = Reply(output) else { throw DriverError.badReply }
        trace?(command, reply)
        return reply
    }
}

extension Array where Element == UInt8 {
    func le16(_ offset: Int) -> UInt16 { UInt16(self[offset]) | UInt16(self[offset + 1]) << 8 }
    func le32(_ offset: Int) -> UInt32 { UInt32(le16(offset)) | UInt32(le16(offset + 2)) << 16 }
    var hex: String { map { String(format: "%02x", $0) }.joined(separator: " ") }
}

extension ArraySlice where Element == UInt8 {
    var hex: String { map { String(format: "%02x", $0) }.joined(separator: " ") }
}
