//
//  USBSmartApp.swift
//
//  The host app exists to install and remove the driver extension, which macOS only allows
//  from an app in /Applications. The app and the bundled `usbsmart` command share the drive reader and page decoders.
//
//  Launch arguments: `--activate` or `--deactivate` submit that request at launch, so the
//  driver can be installed from a terminal; the approval in System Settings is still the
//  user's. Activating first asks for the drives the driver matches to be unplugged, and
//  either one asks to unmount volumes on them; `--force` skips those checks.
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

    /// `force` skips the checks for attached drives and mounted volumes (the `--force` launch
    /// argument).
    func activate(force: Bool = false) {
        let submit = {
            self.submit(OSSystemExtensionRequest.activationRequest(forExtensionWithIdentifier: driverIdentifier,
                                                                   queue: .main), label: "Activating")
        }
        let attached = force ? [] : attachedMatchedBridges()
        guard !attached.isEmpty else { return submit() }

        // A drive attached now would be handed from macOS's driver to this one as it loads. On
        // one Mac that left a drive with no driver. A drive plugged in afterwards is not handed over.
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = "Unplug \(attached.count == 1 ? "this drive" : "these drives") before activating?"
        alert.informativeText = attached.joined(separator: "\n")
            + "\n\nActivating while a supported drive is attached makes macOS switch its disk driver "
            + "on the spot. On some Macs that disconnects the drive, and one was left unusable until "
            + "the driver was deactivated. Eject these in Finder, unplug them, then click Check Again. "
            + "Plug them back in once the driver is active."
        alert.addButton(withTitle: "Check Again")
        alert.addButton(withTitle: "Activate Anyway")
        alert.addButton(withTitle: "Cancel")
        NSApp.activate(ignoringOtherApps: true)
        switch alert.runModal() {
        case .alertFirstButtonReturn: activate()
        case .alertSecondButtonReturn: whenSafe(to: "activate", force: false, change: submit)
        default: report("Cancelled. The driver was not changed.")
        }
    }

    func deactivate(force: Bool = false) {
        whenSafe(to: "deactivate", force: force) {
            self.submit(OSSystemExtensionRequest.deactivationRequest(forExtensionWithIdentifier: driverIdentifier,
                                                                     queue: .main), label: "Deactivating")
        }
    }

    /// Runs `change` once no volume is mounted on a drive the driver matches. Changing the
    /// driver can swap the disk driver under such a drive and unmount it mid-write, so the
    /// user is asked first and the volumes are unmounted cleanly, or nothing is changed.
    private func whenSafe(to verb: String, force: Bool, change: @escaping () -> Void) {
        let volumes = force ? [] : mountedVolumesOnMatchedBridges()
        guard !volumes.isEmpty else { return change() }

        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = "Unmount \(volumes.count == 1 ? "this volume" : "these volumes") before the driver changes?"
        alert.informativeText = volumes.map { "\($0.name) (\($0.bridge))" }.joined(separator: "\n")
            + "\n\nTo \(verb) the driver, macOS may replace the disk driver for these drives while they "
            + "are in use, which disconnects them without warning. Unmounting first is safe; they "
            + "mount again afterwards, or after the drive is reconnected."
        alert.addButton(withTitle: "Unmount and Continue")
        alert.addButton(withTitle: "Cancel")
        NSApp.activate(ignoringOtherApps: true)
        guard alert.runModal() == .alertFirstButtonReturn else {
            return report("Cancelled. The driver was not changed.")
        }
        report("Unmounting \(volumes.map(\.name).joined(separator: ", "))…")
        unmount(volumes) { failures in
            guard failures.isEmpty else {
                let names = failures.map { "\($0.0.name): \($0.1.localizedDescription)" }.joined(separator: "; ")
                return self.report("Could not unmount \(names). The driver was not changed. "
                                   + "Close what is using the volume and try again.")
            }
            change()
        }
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
    /// Closing the last window: stay in the menu bar (Dock icon optional) or quit (see MenuBarMode.swift).
    /// The menu bar item is always shown, so there is no on/off key.
    static let menuBarMode = MenuBarMode(appName: "USBSmart", keyPrefix: "usbsmart.mac", menuBarKey: nil)

    func applicationDidFinishLaunching(_ notification: Notification) {
        Self.menuBarMode.start()
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        Self.menuBarMode.lastWindowClosed()
    }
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
                    let force = CommandLine.arguments.contains("--force")
                    // After this pass, so the unmount question is not run from inside a view update.
                    DispatchQueue.main.async {
                        if CommandLine.arguments.contains("--activate") { model.activate(force: force) }
                        else if CommandLine.arguments.contains("--deactivate") { model.deactivate(force: force) }
                    }
                }
        }
        .defaultSize(width: 1120, height: 760)
        .commands {
            CommandGroup(after: .appInfo) {
                Button("Check for Updates…") { updater.checkForUpdates(nil) }
            }
            CommandGroup(after: .appSettings) {
                Menu("When the Last Window Closes") {
                    CloseBehaviorControls(store: USBSmartAppDelegate.menuBarMode.store, inMenu: true)
                }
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
