//
//  Remote.swift
//
//  Showing another Mac's drives, and letting a paired Mac show this one's. The other Mac's copy
//  of USBSmart does the reading; this side receives the raw pages and decodes them with the
//  same code. Nothing here sends a command to a drive: the requests are "what did you last
//  read" and "read again".
//

import Combine
import DriveLink
import Foundation

/// One drive as sent between Macs.
struct RemoteReading: Codable {
    var disk: String
    var pages: DrivePages?
    var error: String?
    var readAt: Date
    /// Skipped by a scheduled scan because the drive was asleep; `pages` are from `readAt`.
    /// Optional, so older versions on either side still decode the message.
    var asleep: Bool? = nil
}

/// A Mac's latest scan as sent between Macs.
struct RemoteScan: Codable {
    var readings: [RemoteReading] = []
    var completedAt: Date?
    var isReading = false
}

extension DrivesModel {
    /// This Mac's latest scan, for a paired Mac. Call on the main thread.
    func remoteScan() -> RemoteScan {
        guard !isSample else { return RemoteScan() }
        return RemoteScan(readings: drives.map {
            RemoteReading(disk: $0.id, pages: $0.report?.pages, error: $0.error, readAt: $0.readAt,
                          asleep: $0.asleep ? true : nil)
        }, completedAt: lastRefresh, isReading: isReading)
    }
}

@MainActor
final class RemoteCoordinator: ObservableObject {
    static let app = "usbsmart"

    let hosting: RemoteHosting
    let machines: RemoteMachines
    private let model: DrivesModel
    private var following: [String: Task<Void, Never>] = [:]
    private var links: [String: LinkConnection] = [:]
    private var watcher: AnyCancellable?

    init(model: DrivesModel) {
        self.model = model
        machines = RemoteMachines(app: Self.app)
        hosting = RemoteHosting(app: Self.app) { [weak model] method, _, _ in
            switch method {
            case "scan":
                return try LinkBody.encode(await MainActor.run { model?.remoteScan() ?? RemoteScan() })
            case "history":
                return try LinkBody.encode(await MainActor.run { model?.history ?? ScanHistory() })
            case "refresh":
                await MainActor.run { model?.refresh() }
                return Data()
            default:
                throw LinkError.remote("USBSmart on the other Mac does not know this request. Update it.")
            }
        }
        // Reads are frequent and change nothing; only asking for a new scan is worth a log line.
        hosting.server.audited = { $0 == "refresh" }
        guard !model.isSample else { return }
        model.onScan = { [weak self] in
            guard let self else { return }
            self.hosting.server.broadcast("scan", self.model.remoteScan())
        }
        model.refreshRemote = { [weak self] in
            guard let self else { return }
            for (id, link) in self.links {
                self.update(id) { $0.isReading = true }
                Task { _ = try? await link.request("refresh") }
            }
        }
        watcher = machines.$machines.sink { [weak self] list in
            Task { @MainActor in self?.sync(list) }
        }
        hosting.startIfEnabled()
        machines.start()
    }

    /// Keeps one group per paired Mac, and a connection to each that is available.
    private func sync(_ list: [RemoteMachine]) {
        let paired = list.filter(\.paired)
        model.remote.removeAll { group in !paired.contains { $0.id == group.id } }
        for id in following.keys where !paired.contains(where: { $0.id == id }) {
            following[id]?.cancel()
            following[id] = nil
        }
        if !model.remote.contains(where: { $0.id == model.machineFilter }), !["all", "local"].contains(model.machineFilter) {
            model.machineFilter = "all"
        }
        for machine in paired {
            if !model.remote.contains(where: { $0.id == machine.id }) {
                model.remote.append(RemoteGroup(id: machine.id, name: machine.name))
            }
            update(machine.id) { $0.name = machine.name }
            if machine.state == .available {
                if following[machine.id] == nil { follow(machine) }
            } else if following[machine.id] == nil {
                update(machine.id) {
                    $0.drives = []
                    $0.status = RemoteSettingsStatus.text(machine.state)
                }
            }
        }
        model.remote.sort { $0.name.lowercased() < $1.name.lowercased() }
    }

    private func update(_ id: String, _ change: (inout RemoteGroup) -> Void) {
        guard let index = model.remote.firstIndex(where: { $0.id == id }) else { return }
        change(&model.remote[index])
    }

    private func follow(_ machine: RemoteMachine) {
        update(machine.id) { $0.status = "Connecting…" }
        following[machine.id] = Task { [weak self] in
            guard let self else { return }
            do {
                let link = try await self.machines.connection(to: machine.id)
                self.links[machine.id] = link
                self.show(try await link.request("scan", LinkEmpty(), as: RemoteScan.self), from: machine)
                await self.loadHistory(link, machine.id)
                for await event in link.events where event.name == "scan" {
                    guard let scan = try? event.decode(RemoteScan.self) else { continue }
                    self.show(scan, from: machine)
                    await self.loadHistory(link, machine.id)
                }
                self.update(machine.id) { $0.drives = []; $0.isReading = false; $0.status = "The connection closed." }
            } catch {
                self.update(machine.id) {
                    $0.drives = []
                    $0.isReading = false
                    $0.status = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
                }
            }
            self.links[machine.id] = nil
            self.following[machine.id] = nil
            // If it is still there, the next change in the list reconnects; try once now too.
            try? await Task.sleep(nanoseconds: 5_000_000_000)
            if !Task.isCancelled { self.sync(self.machines.machines) }
        }
    }

    private func loadHistory(_ link: LinkConnection, _ id: String) async {
        guard let history = try? await link.request("history", LinkEmpty(), as: ScanHistory.self) else { return }
        update(id) { $0.history = history }
    }

    private func show(_ scan: RemoteScan, from machine: RemoteMachine) {
        let readings = scan.readings.prefix(64).map { reading -> DriveReading in
            let disk = String(reading.disk.filter { $0.isLetter || $0.isNumber }.prefix(16))
            let report = reading.pages.flatMap { DriveReport(pages: $0) }
            let asleep = reading.asleep == true
            let error = report == nil && !asleep ? (reading.error ?? "The other Mac sent a report this version cannot read.") : nil
            return DriveReading(id: "\(machine.id)/\(disk)", report: report, error: error, readAt: reading.readAt,
                                machine: machine.id, machineName: machine.name, asleep: asleep)
        }
        // The same path as a local scan, so snapshots and unique drive ids are worked out alike.
        let decoded = DriveScan(readings: Array(readings), completedAt: scan.completedAt ?? Date())
        update(machine.id) {
            $0.drives = decoded.readings
            $0.lastRefresh = scan.completedAt
            $0.isReading = scan.isReading
            $0.status = nil
        }
        model.selectVisibleDriveIfNeeded()
    }
}

enum RemoteSettingsStatus {
    static func text(_ state: RemoteMachine.State) -> String {
        switch state {
        case .available: "Connecting…"
        case .needsPairing: "Not paired."
        case .appNotRunning: "USBSmart is not open there, or remote management is off."
        case .offline: "Not on the network."
        case .versionMismatch: "Runs a different version. Update USBSmart on both Macs."
        }
    }
}
