import AppKit
import SwiftUI

private enum MonitorStatus {
    case reading, waiting, empty, passed, attention, failed

    init(_ model: DrivesModel) {
        let drives = model.allDrives
        if drives.contains(where: { $0.report?.verdict == .failed }) { self = .failed }
        else if drives.contains(where: { $0.report?.verdict != .passed || $0.status == .partial }) { self = .attention }
        else if model.isReading { self = .reading }
        else if !drives.isEmpty { self = .passed }
        else if model.lastRefresh != nil { self = .empty }
        else { self = .waiting }
    }

    var title: String {
        switch self {
        case .reading: return "Reading SMART…"
        case .waiting: return "Waiting for first scan"
        case .empty: return "No supported drives"
        case .passed: return "SMART checks passed"
        case .attention: return "SMART status needs attention"
        case .failed: return "A drive reported a SMART failure"
        }
    }

    var symbol: String {
        switch self {
        case .reading: return "arrow.clockwise"
        case .waiting, .empty: return "externaldrive"
        case .passed: return "checkmark.shield"
        case .attention: return "exclamationmark.triangle"
        case .failed: return "xmark.octagon.fill"
        }
    }
}

enum MenuIconStyle: String, CaseIterable {
    case filled = "Filled"
    case outline = "Outline"
    case color = "Color"

    static let initial = MenuIconStyle.outline

    var image: Image {
        Image("MenuUSBSmart" + rawValue)
    }
}

struct MenuIconPicker: View {
    @AppStorage("menuIconStyle") private var style = MenuIconStyle.initial

    var body: some View {
        Picker("Menu bar icon style", selection: $style) {
            ForEach(MenuIconStyle.allCases, id: \.self) { choice in
                Text(choice.rawValue).tag(choice)
            }
        }
    }
}

struct DriveMonitorLabel: View {
    @AppStorage("menuIconStyle") private var style = MenuIconStyle.initial
    @ObservedObject var model: DrivesModel

    var body: some View {
        let status = MonitorStatus(model)
        (status == .failed || status == .attention || status == .reading
            ? Image(systemName: status.symbol) : style.image)
            .accessibilityLabel("USBSmart: \(status.title)")
    }
}

struct DriveMonitorMenu: View {
    @ObservedObject var model: DrivesModel
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        Text(model.isSample ? "USBSmart · Sample data" : MonitorStatus(model).title)

        ForEach(model.allDrives) { drive in
            Button {
                model.machineFilter = "all"
                model.selectedID = drive.id
                showWindow()
            } label: {
                Text("\(drive.name) · \(verdict(for: drive))" + (drive.machineName.map { " · \($0)" } ?? ""))
            }
        }

        Divider()
        if let readAt = model.lastRefresh {
            Text("Last scan: \(readAt.formatted(date: .omitted, time: .shortened))")
        }
        Button("Open USBSmart", action: showWindow)
        SettingsLink { Text("Settings…") }
        Button("Refresh SMART") { model.refreshAll() }
            .disabled(model.isReading || model.isSample)
        if !model.isSample {
            Toggle("Scan every 5 minutes", isOn: $model.automaticScans)
        }

        Menu("When the Last Window Closes") {
            CloseBehaviorControls(store: USBSmartAppDelegate.menuBarMode.store, inMenu: true)
        }
        Divider()
        Button("Quit USBSmart") { NSApp.terminate(nil) }
    }

    private func verdict(for drive: DriveReading) -> String {
        guard let report = drive.report else { return drive.status == .asleep ? "Asleep" : "Read failed" }
        let verdict = report.verdict == .passed && drive.status == .partial ? "Passed (incomplete read)" : report.verdict.rawValue
        return drive.asleep ? verdict + " (asleep)" : verdict
    }

    private func showWindow() {
        openWindow(id: driveMonitorWindowID)
        NSApp.activate(ignoringOtherApps: true)
    }
}
