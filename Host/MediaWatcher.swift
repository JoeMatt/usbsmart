import Foundation
import IOKit

/// Reports disks coming and going from the I/O registry itself. Disk Arbitration only announces
/// disks with a BSD name. Nothing is sent to any drive.
final class MediaWatcher {
    private let port: IONotificationPortRef
    private var iterators: [io_iterator_t] = []
    private let onChange: () -> Void

    /// `onChange` runs on the main queue, once per IOMedia object (disks and partitions alike).
    /// Media already present when the watcher starts are not reported.
    init?(onChange: @escaping () -> Void) {
        guard let port = IONotificationPortCreate(kIOMainPortDefault) else { return nil }
        self.port = port
        self.onChange = onChange
        IONotificationPortSetDispatchQueue(port, .main)
        let context = Unmanaged.passUnretained(self).toOpaque()
        // Published, not matched: macOS may never finish matching a disk it gives no name.
        for kind in [kIOPublishNotification, kIOTerminatedNotification] {
            var iterator: io_iterator_t = 0
            guard IOServiceAddMatchingNotification(port, kind, IOServiceMatching("IOMedia"), { context, iterator in
                guard let context else { return }
                MediaWatcher.drain(iterator)
                Unmanaged<MediaWatcher>.fromOpaque(context).takeUnretainedValue().onChange()
            }, context, &iterator) == KERN_SUCCESS else { continue }
            iterators.append(iterator)
            // The notification is armed only once the iterator has been emptied.
            Self.drain(iterator)
        }
    }

    deinit {
        iterators.forEach { IOObjectRelease($0) }
        IONotificationPortDestroy(port)
    }

    private static func drain(_ iterator: io_iterator_t) {
        while case let entry = IOIteratorNext(iterator), entry != 0 { IOObjectRelease(entry) }
    }
}
