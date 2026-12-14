//
//  MountedVolumes.swift
//
//  Activating or deactivating the driver can replace the disk driver under a drive that is in
//  use. On at least one Mac that unmounted its volumes without warning, mid-write, and left one
//  drive with no driver at all (issue 21). Before activating, the app therefore asks for the
//  bridges the driver matches to be unplugged, so nothing is handed over; before either
//  request it unmounts any volumes still mounted on them.
//

import DiskArbitration
import Foundation
import IOKit

struct MountedVolume {
    let url: URL
    let name: String
    /// The catalog name of the bridge the volume's disk sits behind.
    let bridge: String
}

/// The mounted volumes whose disk is behind a USB bridge in the driver's catalog. The startup
/// disk's own volumes are left out: they cannot be unmounted.
func mountedVolumesOnMatchedBridges() -> [MountedVolume] {
    guard let session = DASessionCreate(kCFAllocatorDefault) else { return [] }
    let urls = FileManager.default.mountedVolumeURLs(includingResourceValuesForKeys: [.volumeNameKey],
                                                     options: []) ?? []
    var found: [MountedVolume] = []
    for url in urls {
        let path = url.path
        if path == "/" || path.hasPrefix("/System/Volumes/") { continue }
        guard let disk = DADiskCreateFromVolumePath(kCFAllocatorDefault, session, url as CFURL) else { continue }
        let media = DADiskCopyIOMedia(disk)
        guard media != IO_OBJECT_NULL, let bridge = matchedBridge(above: media) else { continue }
        let name = (try? url.resourceValues(forKeys: [.volumeNameKey]))?.volumeName ?? url.lastPathComponent
        found.append(MountedVolume(url: url, name: name, bridge: bridge.name))
    }
    return found
}

/// The catalog bridges that are attached right now, whether or not anything on them is
/// mounted, by name. A bridge that is attached when the driver loads is handed from macOS's
/// disk driver to this one on the spot; one that is plugged in later is simply matched.
func attachedMatchedBridges(in catalog: [BridgeDefinition] = bridgeCatalog) -> [String] {
    var iterator: io_iterator_t = IO_OBJECT_NULL
    guard IOServiceGetMatchingServices(kIOMainPortDefault, IOServiceMatching("IOUSBHostDevice"),
                                       &iterator) == KERN_SUCCESS else { return [] }
    defer { IOObjectRelease(iterator) }
    var names: [String] = []
    while true {
        let device = IOIteratorNext(iterator)
        guard device != IO_OBJECT_NULL else { break }
        if let bridge = catalogEntry(for: device, in: catalog) ?? nil { names.append(bridge.name) }
        IOObjectRelease(device)
    }
    return names
}

/// The catalog entry for a USB device, or nil when `entry` is not a USB device or not listed.
private func catalogEntry(for entry: io_registry_entry_t,
                          in catalog: [BridgeDefinition] = bridgeCatalog) -> BridgeDefinition?? {
    guard let vendor = number(entry, "idVendor"), let product = number(entry, "idProduct") else { return nil }
    let revision = number(entry, "bcdDevice")
    return .some(catalog.first {
        $0.vendor == vendor && $0.product == product && ($0.revision == nil || $0.revision == revision)
    })
}

/// Walks up from `entry` (released here) to the USB device it belongs to, and returns that
/// device's catalog entry, if it has one.
private func matchedBridge(above entry: io_registry_entry_t) -> BridgeDefinition? {
    var current = entry
    defer { IOObjectRelease(current) }
    while true {
        // The first USB device on the way up decides it, listed or not.
        if let found = catalogEntry(for: current) { return found }
        var parent: io_registry_entry_t = IO_OBJECT_NULL
        guard IORegistryEntryGetParentEntry(current, kIOServicePlane, &parent) == KERN_SUCCESS,
              parent != IO_OBJECT_NULL else { return nil }
        IOObjectRelease(current)
        current = parent
    }
}

private func number(_ entry: io_registry_entry_t, _ key: String) -> Int? {
    (IORegistryEntryCreateCFProperty(entry, key as CFString, kCFAllocatorDefault, 0)?
        .takeRetainedValue() as? NSNumber)?.intValue
}

/// Unmounts each volume without ejecting the disk, so it mounts again by itself once the
/// driver has changed. Calls back on the main queue with the volumes that would not unmount.
func unmount(_ volumes: [MountedVolume], completion: @escaping ([(MountedVolume, Error)]) -> Void) {
    let group = DispatchGroup()
    var failures: [(MountedVolume, Error)] = []
    for volume in volumes {
        group.enter()
        FileManager.default.unmountVolume(at: volume.url, options: [.withoutUI]) { error in
            DispatchQueue.main.async {
                if let error { failures.append((volume, error)) }
                group.leave()
            }
        }
    }
    group.notify(queue: .main) { completion(failures) }
}
