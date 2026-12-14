import Foundation

@main
struct ReportTests {
    static func main() throws {
        let directory = CommandLine.arguments[1]
        func page(_ name: String) throws -> [UInt8] {
            Array(try Data(contentsOf: URL(fileURLWithPath: directory + "/" + name)))
        }
        let identify = try page("identify.bin")
        let data = try page("smart-data.bin")
        let thresholds = try page("smart-thresholds.bin")
        func report(_ data: [UInt8]?, _ thresholds: [UInt8]?, _ health: Health = .unknown("No registers")) -> DriveReport {
            DriveReport(identify: identify, data: data, thresholds: thresholds, health: health)
        }
        func check(_ condition: Bool, _ message: String) {
            guard condition else { fatalError(message) }
        }
        check(report(data, thresholds).verdict == .passed, "Valid thresholds should allow a derived pass")
        check(report(data, nil).verdict == .unknown, "Missing thresholds must not produce a pass")
        check(report(nil, nil).verdict == .unknown, "Missing attributes must not produce a pass")
        check(report(data, thresholds, .failed).verdict == .failed, "Keep the drive's failure verdict")
        var corrupt = data
        corrupt[100] ^= 1
        check(report(corrupt, thresholds).verdict == .unknown, "Bad checksum must not produce a pass")
        check(report(corrupt, thresholds).concerns.isEmpty, "Do not interpret corrupt counters")
        var corruptThresholds = thresholds
        corruptThresholds[100] ^= 1
        check(report(data, corruptThresholds).verdict == .unknown, "Bad thresholds must not produce a derived pass")
        let empty = [UInt8](repeating: 0, count: 512)
        check(report(empty, thresholds).verdict == .unknown, "Empty attributes must not produce a pass")
        check(report(data, empty).verdict == .unknown, "Unmatched thresholds must not produce a pass")
        var failing = data
        failing[5] = 1 // First attribute's normalized value, below threshold 16.
        failing[511] = 0
        failing[511] = 0 &- failing.reduce(UInt8(0), &+)
        check(report(failing, thresholds).verdict == .failed, "Threshold failure must be visible")
        check(report(failing, thresholds, .passed).verdict == .failed, "An attribute failure must not be hidden by a passing drive status")
        check(report(data, thresholds).concerns.contains(where: { $0.contains("24") }), "Remapped sectors should be called out")
        check(report(data, thresholds).metric(194)?.hasPrefix("35") == true, "Temperature must come from raw data")
        // A garbled IDENTIFY page (all 0xFF) claims 2^64-1 sectors. Decoding it, printing its
        // capacity and exporting it must not trap on the capacity multiply.
        let garbled = DriveReport(identify: [UInt8](repeating: 0xFF, count: 512), data: data, thresholds: thresholds,
                                  health: .unknown("No registers"))
        check(garbled.identity.capacityBytes == 0, "An overflowing capacity must read as 0")
        check(garbled.identity.capacityText.hasPrefix("0 bytes"), "An overflowing capacity must print as 0 bytes")
        check(DriveSnapshot(report: garbled, readAt: Date(), driveId: nil).capacityBytes == 0,
              "An overflowing capacity must export as 0")
        // Self-tests: status byte, capability bits, times, and the log read newest first.
        var testing = data
        testing[363] = 0xF6            // in progress, 60% remaining
        testing[367] = 0x31            // self-test and conveyance supported
        testing[372] = 2               // short: 2 minutes
        testing[373] = 0xFF            // long: in the 16-bit field
        testing[375] = 0x2C; testing[376] = 0x01   // 300 minutes
        var testLog = [UInt8](repeating: 0, count: 512)
        func entry(_ slot: Int, type: UInt8, status: UInt8, hours: UInt16, lba: UInt32) {
            let o = 2 + slot * 24
            testLog[o] = type; testLog[o + 1] = status
            testLog[o + 2] = UInt8(hours & 0xFF); testLog[o + 3] = UInt8(hours >> 8)
            for i in 0..<4 { testLog[o + 5 + i] = UInt8((lba >> (8 * UInt32(i))) & 0xFF) }
        }
        entry(0, type: 1, status: 0x00, hours: 100, lba: 0)             // oldest: short, passed
        entry(1, type: 2, status: 0x79, hours: 200, lba: 123_456)       // newest: long, read failure
        testLog[508] = 2
        var errorLog = [UInt8](repeating: 0, count: 512)
        errorLog[452] = 7
        let tested = DriveReport(identify: identify, data: testing, thresholds: thresholds, health: .passed,
                                 selfTestLog: testLog, errorLog: errorLog).selfTest!
        check(tested.supported && tested.conveyanceSupported, "Capability bits should be decoded")
        check(tested.running && tested.percentRemaining == 60, "A running test should report what remains")
        check(tested.shortMinutes == 2 && tested.longMinutes == 300, "Long test time comes from the 16-bit field")
        check(tested.log.count == 2 && tested.log[0].type == "long" && tested.log[1].type == "short", "Log must be newest first")
        check(!tested.log[0].passed && tested.log[0].firstFailingLBA == 123_456 && tested.log[0].lifetimeHours == 200, "A read failure keeps its LBA")
        check(tested.log[1].passed && tested.log[1].firstFailingLBA == nil, "A pass has no failing LBA")
        check(tested.ataErrorCount == 7, "Error count comes from the summary error log")
        let untested = report(data, thresholds).selfTest!
        check(!untested.running && untested.log.isEmpty && untested.ataErrorCount == nil && untested.status == "no test has been run", "No logs means no history")
        check(SelfTestKind(name: "extended") == .long && SelfTestKind(name: "captive") == nil, "Only background tests have names")
        check(!SelfTestKind.allCases.contains { $0.rawValue & 0x80 != 0 }, "Captive self-tests must never be offered")

        // Return status unavailable, but SMART disabled: there should be an explanation.
        var disabled = identify
        disabled[170] &= 0xfe
        let off = DriveReport(identify: disabled, data: nil, thresholds: nil, health: .unknown("No data"))
        check(off.issues.contains(where: { $0.contains("switched off") }), "Explain disabled SMART")
        let first = Date(timeIntervalSince1970: 1000)
        let second = Date(timeIntervalSince1970: 2000)
        func scan(_ rows: [(String, DriveReport?)], at date: Date) -> DriveScan {
            DriveScan(readings: rows.map {
                DriveReading(id: $0.0, report: $0.1, error: $0.1 == nil ? "Drive stopped responding" : nil, readAt: date)
            }, completedAt: date)
        }
        let initial = scan([("disk9", report(data, thresholds))], at: first)
        let id = initial.readings[0].snapshot!.driveId!
        let historyFile = URL(fileURLWithPath: directory).appendingPathComponent("history-v1.json")
        var history = try ScanHistory.load(from: historyFile)
        check(history.drives.isEmpty, "A missing history file must open an empty history")
        history.record(initial.readings)
        let invalid = scan([("disk12", report(corrupt, thresholds))], at: second)
        check(!history.record(invalid.readings), "A corrupt read must not supplant a valid baseline")
        let current = scan([("disk12", report(failing, thresholds)), ("disk13", nil)], at: second)
        history.record(current.readings)
        try history.save(to: historyFile)
        let saved = try ScanHistory.load(from: historyFile)
        let snapshots = saved.drives[id]!
        check(snapshots.count == 2 && snapshots[0].readAt == second && snapshots[1].readAt == first,
              "Record both valid scans under one drive ID despite the BSD rename")
        let changes = ScanChange.between(snapshots[1], snapshots[0])
        check(changes.contains { $0.id == "1-value" && $0.before == "100" && $0.after == "1" },
              "Compare normalized attribute values across persisted scans")
        check(changes.contains { $0.id == "verdict" && $0.after == "Failed" }, "Show health transitions")
        check(ScanChange.between(snapshots[0], snapshots[0]).isEmpty, "Identical scans should show no changes")

        let json = try current.json()
        let jsonText = String(decoding: json, as: UTF8.self)
        let document = try JSONSerialization.jsonObject(with: json) as! [String: Any]
        let rows = document["drives"] as! [[String: Any]]
        check(document["schemaVersion"] as? Int == 1 && rows.count == 2, "Export each connected drive")
        check(rows[1]["status"] as? String == "error" && rows[1]["error"] as? String == "Drive stopped responding",
              "Preserve failed reads in the export")
        check(!jsonText.contains("TESTSERIAL0001") && !jsonText.contains("5000cca212345678"),
              "Omit the raw serial and WWN")
        check(current.exitStatus == 4 && invalid.exitStatus == 1, "Preserve health and read-error exit codes")
        check(invalid.readings[0].snapshot?.attributes.isEmpty == true, "Do not export corrupt attribute values")
        let noThresholds = scan([("disk12", report(data, corruptThresholds))], at: second)
        check(noThresholds.readings[0].snapshot?.attributes.allSatisfy { $0.threshold == nil } == true,
              "Do not export a threshold from a corrupt page")
        let duplicate = scan([("disk9", report(data, thresholds)), ("disk12", report(data, thresholds))], at: first)
        check(!history.record(duplicate.readings), "Do not merge two connected drives with the same identity")
        var zeroThresholds = thresholds
        for slot in 0..<30 { zeroThresholds[3 + 12 * slot] = 0 }
        zeroThresholds[511] = 0
        zeroThresholds[511] = 0 &- zeroThresholds.reduce(UInt8(0), &+)
        let unknown = scan([("disk12", report(data, zeroThresholds))], at: second)
        let metrics = unknown.prometheusMetrics()
        let labels = "drive_id=\"\(id)\""
        check(metrics.contains("usbsmart_drive_health{\(labels),state=\"unknown\"} 1\n") &&
              metrics.contains("usbsmart_drive_health{\(labels),state=\"failed\"} 0\n"),
              "Keep an unknown verdict separate from failure")
        check(metrics.contains("usbsmart_drive_temperature_celsius{\(labels)} 35\n") &&
              metrics.contains("usbsmart_drive_power_on_seconds{\(labels)} 155556000\n"),
              "Decode temperature and convert hours to seconds")
        check(!metrics.contains("TESTSERIAL0001") && !metrics.contains("5000cca212345678") &&
              !metrics.contains("usbsmart_drive_temperature_celsius{\(labels),disk="),
              "Stable samples omit changing BSD names and raw drive identifiers")
        let mixedMetrics = current.prometheusMetrics()
        check(mixedMetrics.contains("usbsmart_drive_health{\(labels),state=\"failed\"} 1\n") &&
              mixedMetrics.contains("usbsmart_drive_read_status{drive_id=\"bsd:disk13\",state=\"error\"} 1\n"),
              "Report failures and read errors independently")
        check(!invalid.prometheusMetrics().contains("usbsmart_attribute_raw_value") &&
              !noThresholds.prometheusMetrics().contains("usbsmart_attribute_threshold"),
              "Omit metrics from corrupt SMART pages")
        let duplicates = duplicate.prometheusMetrics()
        check(duplicates.contains("drive_id=\"bsd:disk9\"") && duplicates.contains("drive_id=\"bsd:disk12\"") &&
              !duplicates.contains(labels), "Use distinct fallback IDs when a drive identity is duplicated")
        var quotedModel = identify
        let modelBytes = Array(("Drive \"A\\B\"" + String(repeating: " ", count: 29)).utf8)
        for offset in 0..<40 { quotedModel[54 + offset] = modelBytes[offset ^ 1] }
        let quoted = DriveReport(identify: quotedModel, data: data, thresholds: thresholds, health: .passed)
        let quotedMetrics = scan([("disk9", quoted)], at: first).prometheusMetrics()
        check(quotedMetrics.contains("model=\"Drive \\\"A\\\\B\\\"\""), "Escape labels for Prometheus")
        let emptyMetrics = scan([], at: first).prometheusMetrics()
        check(emptyMetrics.contains("usbsmart_connected_drives 0\n") &&
              emptyMetrics.contains("usbsmart_scan_timestamp_seconds 1000\n") &&
              !emptyMetrics.contains("usbsmart_drive_health"), "An empty scan still reports count and freshness")
        // A drive skipped because macOS had put it to sleep (--no-wake, the app's scheduled scans).
        let dozing = DriveScan(readings: [
            DriveReading(id: "disk9", report: report(data, thresholds), error: nil, readAt: first),
            DriveReading(id: "disk12", report: nil, error: nil, readAt: second, asleep: true)
        ], completedAt: second)
        check(dozing.readings[1].status == .asleep && dozing.exitStatus == 0, "A sleeping drive is not a read error")
        let dozingRows = (try JSONSerialization.jsonObject(with: try dozing.json()) as! [String: Any])["drives"] as! [[String: Any]]
        check(dozingRows[1]["status"] as? String == "asleep" && dozingRows[1]["error"] == nil && dozingRows[1]["report"] == nil,
              "Export a sleeping drive as asleep, with no report and no error")
        let dozingMetrics = dozing.prometheusMetrics()
        check(dozingMetrics.contains("usbsmart_drive_read_status{drive_id=\"bsd:disk12\",state=\"asleep\"} 1\n") &&
              !dozingMetrics.contains("usbsmart_drive_health{drive_id=\"bsd:disk12\""),
              "A sleeping drive has a read status but no health samples")
        var dozingHistory = ScanHistory()
        check(!dozingHistory.record([dozing.readings[1]]), "A skipped drive adds nothing to history")
        // The app keeps a skipped drive's last report on screen, marked asleep, with its own read time.
        let skipped = DriveScan(readings: [DriveReading(id: "disk12", report: nil, error: nil, readAt: second, asleep: true)],
                                completedAt: second)
        let kept = skipped.readings(keepingEarlierFrom: scan([("disk12", report(data, thresholds))], at: first).readings)
        check(kept[0].asleep && kept[0].report != nil && kept[0].readAt == first && kept[0].status == .ok,
              "Keep the last report of a sleeping drive")
        let failedBefore = skipped.readings(keepingEarlierFrom: scan([("disk12", nil)], at: first).readings)[0]
        check(failedBefore.asleep && failedBefore.status == .error && failedBefore.error == "Drive stopped responding" &&
              failedBefore.readAt == first, "A failed read stays a failure while the drive sleeps")
        check(skipped.readings(keepingEarlierFrom: [])[0].status == .asleep, "With no earlier reading, the drive stays asleep")
        // Disks named on the command line: each name once, an unknown one as an error row.
        let named = DriveScan.read(named: ["disk999999", "/dev/disk999999"])
        check(named.readings.count == 1 && named.readings[0].id == "disk999999" && named.readings[0].status == .error &&
              named.readings[0].error?.contains("no such disk") == true && named.exitStatus == 1,
              "A named disk that does not exist is one error row, not a skipped one")
        check(DriveScan.read(named: []).readings.isEmpty, "No names, no rows")
        let perDisk = current.prometheusMetrics(scanWide: false)
        check(!perDisk.contains("usbsmart_scan_timestamp_seconds") && !perDisk.contains("usbsmart_connected_drives") &&
              perDisk.contains("usbsmart_drive_health{\(labels),state=\"failed\"} 1\n"),
              "Per-disk metrics leave out the unlabeled scan-wide samples and keep the drive's own")
        for _ in 0..<ScanHistory.scansPerDrive { history.record(initial.readings) }
        check(history.drives[id]?.count == ScanHistory.scansPerDrive, "Cap retained history for each drive")

        // NVMe: the health log and the start of Identify Controller, as a JMicron bridge returns them.
        var nvmeIdentify = [UInt8](repeating: 0, count: 512)
        func text(_ value: String, at offset: Int, length: Int) {
            let bytes = Array(value.utf8) + [UInt8](repeating: 0x20, count: length - value.utf8.count)
            nvmeIdentify.replaceSubrange(offset..<(offset + length), with: bytes)
        }
        text("NVMESERIAL0001", at: 4, length: 20)
        text("TESTNVME FIXTURE 2TB", at: 24, length: 40)
        text("FW2", at: 64, length: 8)
        var nvmeLog = [UInt8](repeating: 0, count: 512)
        func counter(_ offset: Int, _ value: UInt64) {
            for i in 0..<8 { nvmeLog[offset + i] = UInt8((value >> (8 * UInt64(i))) & 0xFF) }
        }
        nvmeLog[1] = UInt8(315 & 0xFF); nvmeLog[2] = UInt8(315 >> 8)    // 315 K = 42 C
        nvmeLog[3] = 100; nvmeLog[4] = 10; nvmeLog[5] = 3
        counter(32, 1_000_000); counter(48, 23_437_500)                 // 23,437,500 units = 12.00 TB
        counter(112, 250); counter(128, 8941); counter(144, 93)
        let capacity: UInt64 = 2_000_398_934_016
        let healthy = DriveReport(nvmeIdentify: nvmeIdentify, nvmeLog: nvmeLog, capacityBytes: capacity)
        check(healthy.identity.isNVMe && healthy.identity.model == "TESTNVME FIXTURE 2TB" &&
              healthy.identity.serial == "NVMESERIAL0001" && healthy.identity.firmware == "FW2" &&
              healthy.identity.capacityBytes == capacity, "Decode the NVMe identity and keep the disk's size")
        check(healthy.verdict == .passed && healthy.issues.isEmpty && healthy.concerns.isEmpty,
              "No critical warning is the drive's own pass")
        check(healthy.nvme?.temperatureCelsius == 42 && healthy.nvme?.powerOnHours == 8941 &&
              healthy.nvme?.unsafeShutdowns == 93 && healthy.nvme?.percentageUsed == 3 &&
              healthy.metric(194) == "42" && healthy.metric(9) == "8941", "Decode the NVMe health log")
        check(healthy.nvme?.rows.contains { $0.id == "data-units-written" && $0.value == "23437500 [12.00 TB]" } == true,
              "Data units are 512,000 bytes each")
        var warned = nvmeLog
        warned[0] = 0x05
        counter(160, 0)
        warned[160] = 2
        let failed = DriveReport(nvmeIdentify: nvmeIdentify, nvmeLog: warned, capacityBytes: capacity)
        check(failed.verdict == .failed && failed.verdictDetail.contains("spare") && failed.verdictDetail.contains("reliability") &&
              failed.concerns.contains { $0.contains("Media") }, "A critical warning is a failure, with its reasons")
        let blank = DriveReport(nvmeIdentify: nvmeIdentify, nvmeLog: [UInt8](repeating: 0, count: 512), capacityBytes: capacity)
        check(blank.verdict == .unknown && !blank.issues.isEmpty, "An all-zero log must not produce a pass")
        let noLog = DriveReport(nvmeIdentify: nvmeIdentify, nvmeLog: nil, capacityBytes: capacity,
                                warnings: ["The NVMe health log could not be read."])
        check(noLog.verdict == .unknown && noLog.issues.count == 1, "A missing log must not produce a pass")
        let anonymous = DriveReport(nvmeIdentify: nil, nvmeLog: nvmeLog, capacityBytes: nil)
        check(anonymous.verdict == .passed && DriveSnapshot.stableID(for: anonymous.identity) == nil,
              "The health log stands without an identity, but gets no history ID")
        var huge = nvmeLog
        huge[48 + 8] = 1
        check(NVMeHealth(log: huge)?.dataUnitsWritten == .max, "A counter past 64 bits is shown at the limit")
        let relayed = DriveReport(pages: healthy.pages)
        check(relayed?.nvme == healthy.nvme && relayed?.identity.serial == "NVMESERIAL0001" &&
              relayed?.identity.capacityBytes == capacity, "NVMe pages survive the trip to a paired Mac")
        var short = healthy.pages
        short.nvmeLog = Data(count: 100)
        check(DriveReport(pages: short) == nil, "Reject NVMe pages of the wrong size from the network")
        check(healthy.pages.identify.isEmpty, "A version without NVMe support must decline the report, not misread it")
        let nvmeScan = scan([("disk9", report(data, thresholds)), ("disk14", healthy)], at: first)
        let nvmeSnapshot = nvmeScan.readings[1].snapshot!
        check(nvmeScan.exitStatus == 0 && nvmeSnapshot.verdict == "passed" && nvmeSnapshot.verdictSource == "drive" &&
              nvmeSnapshot.driveId != nil && nvmeSnapshot.driveId != nvmeScan.readings[0].snapshot?.driveId,
              "An NVMe drive scans as ok with the drive's verdict")
        let nvmeJSON = String(decoding: try nvmeScan.json(), as: UTF8.self)
        check(nvmeJSON.contains("\"percentageUsed\" : 3") && !nvmeJSON.contains("NVMESERIAL0001"),
              "Export the NVMe log without the serial")
        let nvmeMetrics = nvmeScan.prometheusMetrics()
        let nvmeLabel = "{drive_id=\"\(nvmeSnapshot.driveId!)\"}"
        check(nvmeMetrics.contains("usbsmart_drive_temperature_celsius\(nvmeLabel) 42\n") &&
              nvmeMetrics.contains("usbsmart_drive_power_on_seconds\(nvmeLabel) 32187600\n") &&
              nvmeMetrics.contains("usbsmart_nvme_percentage_used\(nvmeLabel) 3\n") &&
              nvmeMetrics.contains("usbsmart_nvme_media_errors\(nvmeLabel) 0\n"), "NVMe health reaches Prometheus")
        var nvmeHistory = ScanHistory()
        check(nvmeHistory.record([nvmeScan.readings[1]]), "An NVMe scan has no attribute table but still belongs in history")
        let later = scan([("disk14", failed)], at: second).readings[0].snapshot!
        let nvmeChanges = ScanChange.between(nvmeSnapshot, later)
        check(nvmeChanges.contains { $0.id == "nvme-media-errors" && $0.before == "0" && $0.after == "2" } &&
              nvmeChanges.contains { $0.id == "verdict" && $0.after == "Failed" }, "Compare NVMe logs across scans")
        print("Report, scan history, JSON export, Prometheus, and NVMe checks passed")
    }
}
