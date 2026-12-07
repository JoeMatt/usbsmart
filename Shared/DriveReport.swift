import Foundation

/// The raw pages a report was decoded from. Sent to a paired Mac, which decodes them with the
/// same code, so a remote drive's report is exactly what the Mac it is plugged into shows.
struct DrivePages: Codable, Equatable {
    var identify: Data
    var data: Data?
    var thresholds: Data?
    /// "passed", "failed" or "unknown".
    var health: String
    var healthDetail: String?
    var warnings: [String]
    var selfTestLog: Data?
    var errorLog: Data?
    /// An NVMe drive instead: `identify` is empty (so a version without NVMe support declines the
    /// report), and these hold the first 512 bytes of Identify Controller, the SMART / Health
    /// log, and the disk's size.
    var nvmeIdentify: Data? = nil
    var nvmeLog: Data? = nil
    var capacityBytes: UInt64? = nil
}

/// A value snapshot. No IOKit handles escape the background reader.
struct DriveReport {
    let pages: DrivePages
    let identity: Identity
    let table: SmartTable?
    let health: Health
    let warnings: [String]
    /// Self-test state and history. Nil when the drive returned no SMART data page.
    let selfTest: SelfTestInfo?
    /// The health log of an NVMe drive. Nil for a SATA drive, or when the log was not returned.
    let nvme: NVMeHealth?

    /// An NVMe drive. Either page may be missing; the verdict needs the log.
    init(nvmeIdentify: [UInt8]?, nvmeLog: [UInt8]?, capacityBytes: UInt64?, warnings: [String] = []) {
        precondition(nvmeIdentify == nil || nvmeIdentify?.count == 512)
        precondition(nvmeLog == nil || nvmeLog?.count == 512)
        nvme = nvmeLog.flatMap { NVMeHealth(log: $0) }
        identity = Identity(nvmeController: nvmeIdentify, capacityBytes: capacityBytes)
        table = nil
        selfTest = nil
        self.warnings = warnings
        var healthDetail: String?
        if let nvme {
            health = nvme.criticalWarning == 0 ? .passed : .failed
        } else {
            let why = nvmeLog == nil ? "The drive's health log was not returned." : "The bridge returned an empty health log."
            health = .unknown(why)
            healthDetail = why
        }
        pages = DrivePages(identify: Data(), data: nil, thresholds: nil,
                           health: nvme.map { $0.criticalWarning == 0 ? "passed" : "failed" } ?? "unknown",
                           healthDetail: healthDetail, warnings: warnings, selfTestLog: nil, errorLog: nil,
                           nvmeIdentify: nvmeIdentify.map { Data($0) }, nvmeLog: nvmeLog.map { Data($0) },
                           capacityBytes: capacityBytes)
    }

    init(identify: [UInt8], data: [UInt8]?, thresholds: [UInt8]?, health: Health,
         warnings: [String] = [], selfTestLog: [UInt8]? = nil, errorLog: [UInt8]? = nil) {
        precondition(identify.count == 512)
        precondition(data == nil || data?.count == 512)
        precondition(thresholds == nil || thresholds?.count == 512)
        var healthName = "unknown"
        var healthDetail: String?
        switch health {
        case .passed: healthName = "passed"
        case .failed: healthName = "failed"
        case .unknown(let why): healthDetail = why
        }
        pages = DrivePages(identify: Data(identify), data: data.map { Data($0) }, thresholds: thresholds.map { Data($0) },
                           health: healthName, healthDetail: healthDetail, warnings: warnings,
                           selfTestLog: selfTestLog.map { Data($0) }, errorLog: errorLog.map { Data($0) })
        identity = Identity(identify)
        table = data.map { SmartTable(data: $0, thresholds: thresholds) }
        self.health = health
        self.warnings = warnings
        selfTest = data.map { SelfTestInfo(data: $0, selfTestLog: selfTestLog, errorLog: errorLog) }
        nvme = nil
    }

    /// Decodes pages received from another Mac. Nil if any page is not the 512 bytes the
    /// decoders require, so nothing off the network can reach their preconditions.
    init?(pages: DrivePages) {
        func page(_ data: Data?) -> [UInt8]?? {
            guard let data else { return .some(nil) }
            return data.count == 512 ? .some(Array(data)) : nil
        }
        if pages.nvmeIdentify != nil || pages.nvmeLog != nil {
            guard let identify = page(pages.nvmeIdentify), let log = page(pages.nvmeLog) else { return nil }
            self.init(nvmeIdentify: identify, nvmeLog: log, capacityBytes: pages.capacityBytes, warnings: pages.warnings)
            return
        }
        guard pages.identify.count == 512, let data = page(pages.data), let thresholds = page(pages.thresholds),
              let selfTestLog = page(pages.selfTestLog), let errorLog = page(pages.errorLog) else { return nil }
        let health: Health
        switch pages.health {
        case "passed": health = .passed
        case "failed": health = .failed
        default: health = .unknown(pages.healthDetail ?? "The other Mac did not get the drive's own verdict.")
        }
        self.init(identify: Array(pages.identify), data: data, thresholds: thresholds, health: health,
                  warnings: pages.warnings, selfTestLog: selfTestLog, errorLog: errorLog)
    }

    /// An NVMe drive behind a JMicron bridge: Identify Controller and the SMART / Health log.
    private static func readNVMe(_ disk: SmartDisk) throws -> DriveReport {
        var warnings: [String] = []
        var failures: [String] = []
        func page(_ command: SmartCommand, label: String) -> [UInt8]? {
            do {
                let reply = try disk.run(command)
                guard reply.succeeded, reply.realizedBytes == command.transferBytes else {
                    failures.append(reply.succeeded ? "The bridge returned an incomplete page." : reply.failure)
                    warnings.append("\(label) could not be read. " + failures.last!)
                    return nil
                }
                return reply.data
            } catch {
                failures.append(String(describing: error))
                warnings.append("\(label) could not be read. \(error)")
                return nil
            }
        }
        let log = page(.nvmeSmartLog, label: "The NVMe health log")
        let identify = page(.nvmeIdentify, label: "The drive's identity")
        guard log != nil || identify != nil else {
            throw ReadError("Could not read the NVMe drive. " + failures[0])
        }
        return DriveReport(nvmeIdentify: identify, nvmeLog: log, capacityBytes: disk.mediaBytes, warnings: warnings)
    }

    static func read(_ disk: SmartDisk) throws -> DriveReport {
        if disk.isNVMe { return try readNVMe(disk) }
        let identify = try disk.run(.identify)
        guard identify.succeeded, identify.realizedBytes == 512 else {
            throw ReadError("Could not read the drive's identity. " +
                            (identify.succeeded ? "The bridge returned an incomplete page." : identify.failure))
        }
        var warnings: [String] = []
        func page(_ command: SmartCommand, label: String) -> [UInt8]? {
            do {
                let reply = try disk.run(command)
                guard reply.succeeded, reply.realizedBytes == 512 else {
                    warnings.append("\(label) could not be read. " +
                                    (reply.succeeded ? "The bridge returned an incomplete page." : reply.failure))
                    return nil
                }
                return reply.data
            } catch {
                warnings.append("\(label) could not be read. \(error)")
                return nil
            }
        }
        let data = page(.readData, label: "SMART attributes")
        let thresholds = page(.readThresholds, label: "Failure thresholds")
        let health: Health
        do { health = Health(try disk.run(.returnStatus)) }
        catch { health = .unknown(String(describing: error)) }
        // Optional extras: a bridge or drive that refuses a log is not worth a warning.
        func log(_ address: UInt32) -> [UInt8]? {
            guard data != nil, let reply = try? disk.run(.readLog, argument: address),
                  reply.succeeded, reply.realizedBytes == 512 else { return nil }
            return reply.data
        }
        return DriveReport(identify: identify.data, data: data, thresholds: thresholds,
                           health: health, warnings: warnings, selfTestLog: log(0x06), errorLog: log(0x01))
    }

    enum Verdict: String { case passed = "Passed", failed = "Failed", unknown = "Unknown" }

    var verdict: Verdict {
        if identity.isNVMe {
            // The drive's own verdict is its critical warning, as smartctl reads it.
            guard let nvme else { return .unknown }
            return nvme.criticalWarning == 0 ? .passed : .failed
        }
        if case .failed = health { return .failed }
        // Never infer a pass from corrupt pages, an empty table or absent thresholds.
        if let table, table.dataChecksumValid, table.thresholdChecksumValid == true,
           table.attributes.contains(where: { $0.whenFailed == "FAILING_NOW" }) { return .failed }
        guard let table, table.dataChecksumValid, !table.attributes.isEmpty else { return .unknown }
        if case .passed = health { return .passed }
        guard table.thresholdChecksumValid == true,
              table.attributes.contains(where: { ($0.threshold ?? 0) > 0 }),
              table.attributes.allSatisfy({ $0.threshold != nil }) else { return .unknown }
        return .passed
    }

    var verdictDetail: String {
        if identity.isNVMe {
            guard let nvme else { return "There is not enough valid SMART data to judge this drive's health." }
            return nvme.criticalWarning == 0
                ? "The drive reports no critical warning. SMART cannot predict every failure."
                : "The drive reports a critical warning: " + nvme.criticalWarnings.joined(separator: "; ")
                    + ". Copy important data to another drive."
        }
        switch (verdict, health) {
        case (.failed, .failed):
            return "The drive reports a failure. Copy important data to another drive."
        case (.failed, _):
            return "An attribute has reached its failure threshold. Copy important data to another drive."
        case (.passed, .passed):
            return "The drive returned a passing SMART status. SMART cannot predict every failure."
        case (.passed, _):
            return "No attribute has reached its failure threshold. This verdict is calculated from the attributes; the bridge did not return the drive's own verdict."
        case (.unknown, .unknown):
            if let table, table.dataChecksumValid, table.thresholdChecksumValid == true,
               !table.attributes.isEmpty, table.attributes.allSatisfy({ $0.threshold == 0 }) {
                return "The drive's own SMART verdict was unavailable, and all reported thresholds are zero."
            }
            return "There is not enough valid SMART data to judge this drive's health."
        case (.unknown, _):
            return "There is not enough valid SMART data to judge this drive's health."
        }
    }

    var issues: [String] {
        var result = warnings
        if identity.isNVMe {
            // A log that was read but came back empty has no warning from the read itself.
            if nvme == nil, pages.nvmeLog != nil { result.append("The bridge returned an empty health log.") }
        } else if let table {
            if !table.dataChecksumValid { result.append("The attribute page has an invalid checksum. Its values may be corrupt.") }
            if table.thresholdChecksumValid == false { result.append("The threshold page has an invalid checksum. Its values may be corrupt.") }
            if table.attributes.isEmpty { result.append("The drive returned an empty attribute table.") }
            if table.thresholdChecksumValid == nil { result.append("Failure thresholds are unavailable.") }
        } else {
            result.append(identity.smartSupported && !identity.smartEnabled
                          ? "SMART is switched off. USBSmart will not change the drive's settings."
                          : "No SMART attribute page was returned.")
        }
        return result
    }

    var concerns: [String] {
        if let nvme {
            var result: [String] = []
            if nvme.mediaErrors > 0 {
                result.append("Media and Data Integrity Errors: \(nvme.mediaErrors) — data the drive could not read back correctly")
            }
            if nvme.percentageUsed >= 100 {
                result.append("Percentage Used: \(nvme.percentageUsed)% — the drive has passed its rated endurance")
            }
            return result
        }
        guard let table, table.dataChecksumValid else { return [] }
        return table.attributes.compactMap { attribute in
            guard let meaning = countersToWatch[attribute.id] else { return nil }
            let count = [5, 188, 196].contains(attribute.id) ? attribute.raw48 & 0xFFFF : attribute.raw48
            guard count > 0 else { return nil }
            return "\(attributeNames[attribute.id] ?? "Attribute \(attribute.id)"): \(count) — \(meaning)"
        }
    }

    func metric(_ id: UInt8) -> String? {
        if let nvme {
            // The two ATA attributes with a direct NVMe counterpart.
            switch id {
            case 194: return nvme.temperatureCelsius.map(String.init)
            case 9: return String(nvme.powerOnHours)
            default: return nil
            }
        }
        guard let table, table.dataChecksumValid else { return nil }
        return table.attributes.first(where: { $0.id == id })?.rawText
    }

    struct ReadError: Error, CustomStringConvertible {
        let description: String
        init(_ description: String) { self.description = description }
    }
}
