//
//  MountedVolumes.swift
//
//  Activating or deactivating the driver can replace the disk driver under a drive that is in
//  use. On at least one Mac that unmounted its volumes without warning, mid-write (issue 21).
//  The app therefore looks for mounted volumes on the bridges the driver matches before either
//  request, and unmounts them first.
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

/// Walks up from `entry` (released here) to the USB device it belongs to, and returns that
/// device's catalog entry, if it has one.
private func matchedBridge(above entry: io_registry_entry_t) -> BridgeDefinition? {
    var current = entry
    defer { IOObjectRelease(current) }
    while true {
        if let vendor = number(current, "idVendor"), let product = number(current, "idProduct") {
            let revision = number(current, "bcdDevice")
            return bridgeCatalog.first {
                $0.vendor == vendor && $0.product == product && ($0.revision == nil || $0.revision == revision)
            }
        }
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
