//
//  USBSmartApp.swift
//
//  The host app exists to install and remove the driver extension, which macOS only allows
//  from an app in /Applications. The app and the bundled `usbsmart` command share the drive reader and page decoders.
//
//  Launch arguments: `--activate` or `--deactivate` submit that request at launch, so the
//  driver can be installed from a terminal; the approval in System Settings is still the
//  user's.
//

import AppKit
import Sparkle
import SwiftUI
import SystemExtensions

let driveMonitorWindowID = "drive-monitor"
let driverIdentifier = "com.joemattiello.USBSmart.driver"

final class ExtensionModel: NSObject, ObservableObject, OSSystemExtensionRequestDelegate {
    @Published var status = "Idle."

    @Published private(set) var driverState = "Status has not been checked."
    @Published private(set) var needsApproval = false
    private var statusRequest: OSSystemExtensionRequest?

    func checkStatus() {
        guard statusRequest == nil else { return }
        let request = OSSystemExtensionRequest.propertiesRequest(forExtensionWithIdentifier: driverIdentifier, queue: .main)
        statusRequest = request
        request.delegate = self
        OSSystemExtensionManager.shared.submitRequest(request)
    }

    func openApprovalSettings() {
        if let url = URL(string: "x-apple.systempreferences:com.apple.LoginItems-Settings.extension") {
            NSWorkspace.shared.open(url)
        }
    }

    func request(_ request: OSSystemExtensionRequest, foundProperties properties: [OSSystemExtensionProperties]) {
        guard request === statusRequest else { return }
        statusRequest = nil
        needsApproval = properties.contains { $0.isAwaitingUserApproval }
        let entries = properties.map { item in
            let state: String
            if item.isUninstalling { state = "Removing" }
            else if item.isAwaitingUserApproval { state = "Waiting for approval" }
            else if item.isEnabled { state = "Enabled" }
            else { state = "Disabled" }
            return "\(item.bundleShortVersion) (\(item.bundleVersion)): \(state)"
        }
        driverState = entries.isEmpty ? "Driver is not registered." : entries.joined(separator: "\n")
    }

    func activate() {
        submit(OSSystemExtensionRequest.activationRequest(forExtensionWithIdentifier: driverIdentifier,
                                                          queue: .main), label: "Activating")
    }

    func deactivate() {
        submit(OSSystemExtensionRequest.deactivationRequest(forExtensionWithIdentifier: driverIdentifier,
                                                            queue: .main), label: "Deactivating")
    }

    private func submit(_ request: OSSystemExtensionRequest, label: String) {
        request.delegate = self
        report(label + "…")
        OSSystemExtensionManager.shared.submitRequest(request)
    }

    private func report(_ text: String) {
        status = text
        // Also on stderr, for runs started from a terminal.
        FileHandle.standardError.write(Data(("USBSmart: " + text + "\n").utf8))
    }

    // MARK: OSSystemExtensionRequestDelegate

    func request(_ request: OSSystemExtensionRequest,
                 actionForReplacingExtension existing: OSSystemExtensionProperties,
                 withExtension ext: OSSystemExtensionProperties) -> OSSystemExtensionRequest.ReplacementAction {
        report("Replacing driver \(existing.bundleShortVersion) (\(existing.bundleVersion)) with "
               + "\(ext.bundleShortVersion) (\(ext.bundleVersion))…")
        return .replace
    }

    func requestNeedsUserApproval(_ request: OSSystemExtensionRequest) {
        needsApproval = true
        report("Waiting for approval: System Settings → General → Login Items & Extensions → "
               + "Driver Extensions → turn on USBSmart.")
    }

    func request(_ request: OSSystemExtensionRequest,
                 didFinishWithResult result: OSSystemExtensionRequest.Result) {
        guard request !== statusRequest else { return }
        checkStatus()
        switch result {
        case .completed:
            report("Done. Unplug and replug the dock so the driver attaches to its drive.")
        case .willCompleteAfterReboot:
            report("Will complete after a restart.")
        @unknown default:
            report("Finished with result \(result.rawValue).")
        }
    }

    func request(_ request: OSSystemExtensionRequest, didFailWithError error: Error) {
        if request === statusRequest {
            statusRequest = nil
            driverState = "Could not read driver status. \(error.localizedDescription)"
            return
        }
        let nsError = error as NSError
        report("Failed: \(nsError.localizedDescription) (\(nsError.domain) \(nsError.code))")
    }
}

final class USBSmartAppDelegate: NSObject, NSApplicationDelegate {
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { false }
}

@main
struct USBSmartApp: App {
    private let updater = SPUStandardUpdaterController(startingUpdater: true, updaterDelegate: nil, userDriverDelegate: nil)
    @NSApplicationDelegateAdaptor(USBSmartAppDelegate.self) private var appDelegate
    @StateObject private var model = ExtensionModel()
    @StateObject private var drives: DrivesModel
    @StateObject private var remote: RemoteCoordinator

    init() {
        let drives = DrivesModel()
        _drives = StateObject(wrappedValue: drives)
        _remote = StateObject(wrappedValue: RemoteCoordinator(model: drives))
    }

    var body: some Scene {
        Window("USBSmart", id: driveMonitorWindowID) {
            DrivesView(model: drives)
                .onAppear {
                    if CommandLine.arguments.contains("--activate") { model.activate() }
                    else if CommandLine.arguments.contains("--deactivate") { model.deactivate() }
                }
        }
        .defaultSize(width: 1120, height: 760)
        .commands {
            CommandGroup(after: .appInfo) {
                Button("Check for Updates…") { updater.checkForUpdates(nil) }
            }
        }

        Settings {
            DriverSettingsView(extensionModel: model, remote: remote)
        }

        MenuBarExtra {
            DriveMonitorMenu(model: drives)
        } label: {
            DriveMonitorLabel(model: drives)
        }
        .menuBarExtraStyle(.menu)
    }
}
