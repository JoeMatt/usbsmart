import Foundation
import DiskArbitration
import SwiftUI

/// Reads run serially off the main thread. Disk Arbitration callbacks only schedule a scan;
/// they do not mount, unmount, repair or write to any disk.
/// Another Mac's drives, as its copy of USBSmart reports them.
struct RemoteGroup: Identifiable {
    let id: String
    var name: String
    var drives: [DriveReading] = []
    var history = ScanHistory()
    var lastRefresh: Date?
    var isReading = false
    /// Why there is nothing to show, when there is nothing.
    var status: String?
}

final class DrivesModel: ObservableObject {
    /// Which Macs the sidebar lists: "all", "local" or a Mac's id.
    @Published var machineFilter = "all" {
        didSet { selectVisibleDriveIfNeeded() }
    }
    /// Filled in by `RemoteCoordinator`. Empty unless other Macs are paired.
    @Published var remote: [RemoteGroup] = []
    /// Called on the main thread after each local scan, so connected Macs can be told.
    var onScan: (() -> Void)?

    var showsLocal: Bool { machineFilter == "all" || machineFilter == "local" || !remote.contains { $0.id == machineFilter } }
    var visibleRemote: [RemoteGroup] {
        machineFilter == "all" ? remote : remote.filter { $0.id == machineFilter }
    }
    /// Local drives first, then every other Mac's.
    var allDrives: [DriveReading] { drives + remote.flatMap(\.drives) }
    func reading(_ id: String?) -> DriveReading? { id.flatMap { id in shownDrives.first { $0.id == id } } }
    func selectVisibleDriveIfNeeded() {
        if reading(selectedID) == nil { selectedID = shownDrives.first?.id }
    }
    /// The history kept by the Mac the drive is plugged into.
    func history(for reading: DriveReading?) -> ScanHistory {
        guard let machine = historyMachine(for: reading) else { return history }
        return remote.first { $0.id == machine }?.history ?? ScanHistory()
    }
    /// Whose history that is: nil for this Mac. A sidebar showing one other Mac means that Mac,
    /// so its history can still be read when it has no drive plugged in to select.
    func historyMachine(for reading: DriveReading?) -> String? {
        remote.contains { $0.id == machineFilter } ? machineFilter : reading?.machine
    }
    /// The drives the sidebar lists now, and when the newest of their scans finished.
    var shownDrives: [DriveReading] { (showsLocal ? drives : []) + visibleRemote.flatMap(\.drives) }
    var shownScanDate: Date? {
        ([showsLocal ? lastRefresh : nil] + visibleRemote.map(\.lastRefresh)).compactMap { $0 }.max()
    }

    @Published var drives: [DriveReading] = []
    @Published var selectedID: String?
    @Published var isReading = false
    @Published var isSample = false
    @Published private(set) var lastRefresh: Date?
    @Published private(set) var history = ScanHistory()
    @Published private(set) var historyError: String?
    private let historyURL = URL.applicationSupportDirectory
        .appendingPathComponent("com.joemattiello.USBSmart", isDirectory: true)
        .appendingPathComponent("history-v1.json")
    /// Each read sets its own QoS: Refresh and a new drive are userInitiated, scheduled scans utility.
    private let reader = DispatchQueue(label: "com.joemattiello.USBSmart.reader")
    private var session: DASession?
    private var pending: DispatchWorkItem?
    private var mediaWatcher: MediaWatcher?
    private var pendingUnnamedCheck: DispatchWorkItem?
    private var refreshAgain = false
    /// Whether the scan queued behind the current one must read sleeping drives too.
    private var refreshAgainWakes = false
    private static let scanInterval: TimeInterval = 5 * 60
    private var scanTimer: Timer?
    @Published var automaticScans = UserDefaults.standard.object(forKey: "automaticScans") as? Bool ?? true {
        didSet {
            UserDefaults.standard.set(automaticScans, forKey: "automaticScans")
            scheduleAutomaticScans()
        }
    }

    init() {
        if let index = CommandLine.arguments.firstIndex(of: "--report-folder"),
           CommandLine.arguments.indices.contains(index + 1) {
            isSample = true
            loadSample(CommandLine.arguments[index + 1])
            return
        }
        if let session = DASessionCreate(kCFAllocatorDefault) {
            self.session = session
            let context = Unmanaged.passUnretained(self).toOpaque()
            DARegisterDiskAppearedCallback(session, nil, { _, context in
                guard let context else { return }
                Unmanaged<DrivesModel>.fromOpaque(context).takeUnretainedValue().scheduleRefresh()
            }, context)
            DARegisterDiskDisappearedCallback(session, nil, { disk, context in
                guard let context else { return }
                let model = Unmanaged<DrivesModel>.fromOpaque(context).takeUnretainedValue()
                if let name = DADiskGetBSDName(disk) {
                    let id = String(cString: name)
                    model.drives.removeAll { $0.id == id }
                }
                model.scheduleRefresh()
            }, context)
            DASessionSetDispatchQueue(session, .main)
        }
        mediaWatcher = MediaWatcher { [weak self] in self?.scheduleUnnamedCheck() }
        // Disk Arbitration replays existing disks on registration. Coalesce that replay with
        // startup so the first scan doesn't immediately become its own comparison baseline.
        scheduleRefresh()
        scheduleAutomaticScans()
    }

    deinit {
        scanTimer?.invalidate()
        pending?.cancel()
        pendingUnnamedCheck?.cancel()
        if let session { DASessionSetDispatchQueue(session, nil) }
    }

    private func scheduleAutomaticScans() {
        scanTimer?.invalidate()
        scanTimer = nil
        guard automaticScans, !isSample else { return }
        // Scheduled scans leave a drive macOS has put to sleep alone: reading it would spin it
        // up every five minutes. Refresh and a newly connected drive still read every drive.
        let timer = Timer(timeInterval: Self.scanInterval, repeats: true) { [weak self] _ in
            guard let self, !self.isReading, !self.drives.isEmpty else { return }
            // Every drive asleep and none added or removed: nothing to read, so no thread, no
            // history file and no redraw. A registry read, no drive I/O.
            let disks = SmartDisk.all()
            if disks.allSatisfy(\.isAsleep), disks.map(\.bsdName) == self.drives.map(\.id) { return }
            self.refresh(skipAsleep: true)
        }
        timer.tolerance = 30
        RunLoop.main.add(timer, forMode: .common)
        scanTimer = timer
    }

    private func scheduleRefresh() {
        pending?.cancel()
        let work = DispatchWorkItem { [weak self] in self?.refresh() }
        pending = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.8, execute: work)
    }

    /// Disk Arbitration never announces a disk without a BSD name, so look for one that came or went
    /// whenever the registry's media change. The wait lets an ordinary disk get its name first. Only
    /// a difference from what is listed starts a scan; the check itself is a registry read.
    private func scheduleUnnamedCheck() {
        pendingUnnamedCheck?.cancel()
        let work = DispatchWorkItem { [weak self] in
            guard let self else { return }
            // A scan under way may predate the change; look again once it is done.
            guard !self.isReading else { return self.scheduleUnnamedCheck() }
            let present = Set(SmartDisk.all().filter(\.isUnnamed).map(\.bsdName))
            let listed = Set(self.drives.map(\.id).filter { $0.hasPrefix("0x") })
            if present != listed { self.refresh() }
        }
        pendingUnnamedCheck = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 2, execute: work)
    }

    /// Set by `RemoteCoordinator`: asks every connected Mac to scan again.
    var refreshRemote: (() -> Void)?

    /// What the Refresh buttons do: this Mac and every connected Mac.
    func refreshAll() {
        refresh()
        refreshRemote?()
    }

    func refresh(skipAsleep: Bool = false) {
        guard !isSample else { return }
        guard !isReading else {
            refreshAgain = true
            refreshAgainWakes = refreshAgainWakes || !skipAsleep
            return
        }
        isReading = true
        reader.async(qos: skipAsleep ? .utility : .userInitiated, flags: .enforceQoS) { [weak self, historyURL] in
            let scan = DriveScan.readConnected(skipAsleep: skipAsleep)
            var history = ScanHistory()
            var historyError: String?
            do {
                history = try ScanHistory.load(from: historyURL)
                if history.record(scan.readings) {
                    try history.save(to: historyURL)
                }
            } catch {
                historyError = "Scan history could not be saved or opened. \(error.localizedDescription)"
            }
            DispatchQueue.main.async {
                guard let self else { return }
                self.history = history
                self.historyError = historyError
                if self.refreshAgain {
                    let wakes = self.refreshAgainWakes
                    self.refreshAgain = false
                    self.refreshAgainWakes = false
                    self.isReading = false
                    self.refresh(skipAsleep: !wakes)
                    return
                }
                self.drives = scan.readings(keepingEarlierFrom: self.drives)
                self.lastRefresh = scan.completedAt
                self.selectVisibleDriveIfNeeded()
                self.isReading = false
                self.onScan?()
            }
        }
    }

    func exportJSON() throws -> Data? {
        // What is on screen, so another Mac's drives are exported when they are what is shown.
        guard !isSample, !isReading, let shownScanDate else { return nil }
        return try DriveScan(readings: shownDrives, completedAt: shownScanDate).json()
    }

    private func loadSample(_ directory: String) {
        func page(_ name: String) -> [UInt8]? {
            guard let data = FileManager.default.contents(atPath: directory + "/" + name), data.count == 512 else { return nil }
            return Array(data)
        }
        guard let identify = page("identify.bin") else {
            drives = [DriveReading(id: "sample", report: nil, error: "No 512-byte identify.bin in the sample folder.", readAt: Date())]
            selectedID = "sample"
            return
        }
        let report = DriveReport(identify: identify, data: page("smart-data.bin"),
                                 thresholds: page("smart-thresholds.bin"), health: .unknown("Sample pages"))
        drives = [DriveReading(id: "sample", report: report, error: nil, readAt: Date())]
        selectedID = "sample"
        lastRefresh = Date()
    }
}
