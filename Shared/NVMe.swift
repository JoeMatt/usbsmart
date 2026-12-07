//
//  NVMe.swift
//
//  Decoders for what an NVMe drive behind a JMicron USB bridge returns: the SMART / Health
//  Information log (Get Log Page 02h) and the identity fields at the start of Identify Controller.
//

import Foundation

/// The SMART / Health Information log, the NVMe counterpart of the ATA attribute table. The
/// names follow the NVMe specification; the counters are the drive's own lifetime totals.
struct NVMeHealth: Codable, Equatable {
    let criticalWarning: UInt8
    /// Composite temperature. Nil when the drive reports 0 kelvin (not implemented).
    let temperatureCelsius: Int?
    let availableSparePercent: UInt8
    let spareThresholdPercent: UInt8
    /// The drive's estimate of rated endurance used. Can pass 100.
    let percentageUsed: UInt8
    /// Units of 1000 sectors of 512 bytes.
    let dataUnitsRead: UInt64
    let dataUnitsWritten: UInt64
    let hostReadCommands: UInt64
    let hostWriteCommands: UInt64
    let controllerBusyMinutes: UInt64
    let powerCycles: UInt64
    let powerOnHours: UInt64
    let unsafeShutdowns: UInt64
    let mediaErrors: UInt64
    let errorLogEntries: UInt64
    let warningTemperatureMinutes: UInt32
    let criticalTemperatureMinutes: UInt32

    /// Nil unless `log` is the 512-byte page with something in it. The log has no checksum, and a
    /// bridge that returns zeros must not read as a healthy drive.
    init?(log: [UInt8]) {
        guard log.count == 512, log.contains(where: { $0 != 0 }) else { return nil }
        // The counters are 128-bit. No drive reaches 2^64; one that claims to is shown at the limit.
        func counter(_ offset: Int) -> UInt64 {
            log[(offset + 8)..<(offset + 16)].contains { $0 != 0 }
                ? .max : UInt64(log.le32(offset)) | UInt64(log.le32(offset + 4)) << 32
        }
        criticalWarning = log[0]
        let kelvin = Int(log.le16(1))
        temperatureCelsius = kelvin == 0 ? nil : kelvin - 273
        availableSparePercent = log[3]
        spareThresholdPercent = log[4]
        percentageUsed = log[5]
        dataUnitsRead = counter(32)
        dataUnitsWritten = counter(48)
        hostReadCommands = counter(64)
        hostWriteCommands = counter(80)
        controllerBusyMinutes = counter(96)
        powerCycles = counter(112)
        powerOnHours = counter(128)
        unsafeShutdowns = counter(144)
        mediaErrors = counter(160)
        errorLogEntries = counter(176)
        warningTemperatureMinutes = log.le32(192)
        criticalTemperatureMinutes = log.le32(196)
    }

    /// What each set bit of the critical warning means.
    var criticalWarnings: [String] {
        let meanings = ["available spare is below its threshold", "temperature is outside its limits",
                        "reliability is degraded by media or internal errors", "the drive has gone read-only",
                        "the volatile memory backup has failed", "the persistent memory region is unreliable"]
        var result = meanings.enumerated().filter { criticalWarning & (1 << UInt8($0.offset)) != 0 }.map(\.element)
        if criticalWarning & 0xC0 != 0 { result.append("a reserved warning bit is set") }
        return result
    }

    static func bytesText(units: UInt64) -> String {
        let (bytes, overflow) = units.multipliedReportingOverflow(by: 512_000)
        guard !overflow else { return "" }
        let scales: [(String, Double)] = [("TB", 1e12), ("GB", 1e9), ("MB", 1e6)]
        guard let (unit, scale) = scales.first(where: { Double(bytes) >= $0.1 }) else { return " [\(bytes) bytes]" }
        return String(format: " [%.2f %@]", Double(bytes) / scale, unit)
    }

    /// Every field as a labelled line, in the log's order. `id` is stable, for comparing scans.
    var rows: [(id: String, name: String, value: String)] {
        [("critical-warning", "Critical Warning", String(format: "0x%02x", criticalWarning)),
         ("temperature", "Temperature", temperatureCelsius.map { "\($0) Celsius" } ?? "Not reported"),
         ("available-spare", "Available Spare", "\(availableSparePercent)%"),
         ("spare-threshold", "Available Spare Threshold", "\(spareThresholdPercent)%"),
         ("percentage-used", "Percentage Used", "\(percentageUsed)%"),
         ("data-units-read", "Data Units Read", "\(dataUnitsRead)" + Self.bytesText(units: dataUnitsRead)),
         ("data-units-written", "Data Units Written", "\(dataUnitsWritten)" + Self.bytesText(units: dataUnitsWritten)),
         ("host-reads", "Host Read Commands", "\(hostReadCommands)"),
         ("host-writes", "Host Write Commands", "\(hostWriteCommands)"),
         ("busy-time", "Controller Busy Time", "\(controllerBusyMinutes)"),
         ("power-cycles", "Power Cycles", "\(powerCycles)"),
         ("power-on-hours", "Power On Hours", "\(powerOnHours)"),
         ("unsafe-shutdowns", "Unsafe Shutdowns", "\(unsafeShutdowns)"),
         ("media-errors", "Media and Data Integrity Errors", "\(mediaErrors)"),
         ("error-log-entries", "Error Information Log Entries", "\(errorLogEntries)"),
         ("warning-temperature-time", "Warning Comp. Temperature Time", "\(warningTemperatureMinutes)"),
         ("critical-temperature-time", "Critical Comp. Temperature Time", "\(criticalTemperatureMinutes)")]
    }
}

extension Identity {
    /// From the first 512 bytes of NVMe Identify Controller. `capacityBytes` is the disk's size as
    /// macOS sees it; without it, the controller's total capacity field (which a drive may leave
    /// at zero). Without the page, a placeholder: the health log is still worth showing.
    init(nvmeController page: [UInt8]?, capacityBytes: UInt64?) {
        func string(_ range: Range<Int>) -> String {
            guard let page else { return "" }
            let text = String(bytes: page[range].map { (0x20...0x7E).contains($0) ? $0 : 0x20 }, encoding: .ascii) ?? ""
            return text.trimmingCharacters(in: .whitespaces)
        }
        var capacity = capacityBytes ?? 0
        if capacity == 0, let page, !page[288..<296].contains(where: { $0 != 0 }) {
            capacity = UInt64(page.le32(280)) | UInt64(page.le32(284)) << 32
        }
        self.init(model: page == nil ? "NVMe drive" : string(24..<64), serial: string(4..<24), firmware: string(64..<72),
                  wwn: nil, sectors: capacity / 512, logicalSectorSize: 512, physicalSectorSize: 512,
                  rotation: "Solid State Device", smartSupported: true, smartEnabled: true, isNVMe: true)
    }
}
