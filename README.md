# usbsmart

[![Build](https://github.com/JoeMatt/usbsmart/actions/workflows/build.yml/badge.svg)](https://github.com/JoeMatt/usbsmart/actions/workflows/build.yml)
[![Notarized release build](https://github.com/JoeMatt/usbsmart/actions/workflows/release.yml/badge.svg)](https://github.com/JoeMatt/usbsmart/actions/workflows/release.yml)
[![Latest release](https://img.shields.io/github/v/release/JoeMatt/usbsmart?label=release)](https://github.com/JoeMatt/usbsmart/releases/latest)
[![License](https://img.shields.io/github/license/JoeMatt/usbsmart)](LICENSE)
[![Discussions](https://img.shields.io/badge/GitHub-Discussions-57606a?logo=github)](https://github.com/JoeMatt/usbsmart/discussions)

SMART data for SATA drives in USB docks on Apple silicon and Intel Macs, with no kernel
extension and no change to the Mac's security settings.

macOS gives user programs no way to send ATA commands to a disk behind a USB bridge, so
`smartctl` fails there ("Operation not supported by device"), and the usual fix is a kext that
needs Reduced Security. This project is a small DriverKit driver extension that does the same
job from user space, plus a `usbsmart` command that prints the result.

```
$ usbsmart disk9
Device Model:     TESTDISK FIXTURE 8TB
Serial Number:    TESTSERIAL0001
Firmware Version: FW01
User Capacity:    8,001,563,222,016 bytes [8.00 TB]
Sector Sizes:     512 bytes logical, 4096 bytes physical
Rotation Rate:    7200 rpm
SMART support:    Available, enabled

SMART overall-health self-assessment test result: PASSED

ID# ATTRIBUTE_NAME          FLAG     VALUE WORST THRESH TYPE      UPDATED  WHEN_FAILED RAW_VALUE
  1 Raw_Read_Error_Rate     0x000b   100   100   016    Pre-fail  Always       -       0
  5 Reallocated_Sector_Ct   0x0033   100   100   005    Pre-fail  Always       -       24
  9 Power_On_Hours          0x0012   094   094   000    Old_age   Always       -       43210
197 Current_Pending_Sector  0x0022   100   100   000    Old_age   Always       -       8
...

Worth a look (these counters are zero on a healthy drive):
    5 Reallocated_Sector_Ct = 24: sectors already remapped to spares
  197 Current_Pending_Sector = 8: unstable sectors waiting to be remapped
```

(That output is from the made-up pages in `tests/`, shortened.)

## Status

Verified on one setup: MacBook Pro (M2 Max), macOS 27.2.1, SIP enabled, Full Security, a
Sabrent USB 3 SATA dock (VIA Labs VL715, `0x2109:0x0715`) holding a WD Caviar Green and, later, a
Seagate ST8000DM004.

| What | Result |
|---|---|
| Driver activates with SIP on, development-signed | works |
| Driver takes the dock's disk in place of Apple's driver; disk still mounts normally | works |
| IDENTIFY DEVICE, SMART READ DATA, SMART READ THRESHOLDS | work |
| SMART READ LOG (error log, self-test log) | works |
| SMART RETURN STATUS (the drive's own pass/fail verdict) | the command completes, but this bridge does not hand back the drive's registers, so the verdict is worked out from the thresholds instead (smartctl does the same) |
| `--smartctl` hand-off | works with smartmontools 7.5 |
| Additional SAT bridges | See the compatibility list in Driver Setup |
| UAS bridges | works on one: a Seagate Portable (`0bc2:2344`), run by Apple's `IOUSBMassStorageUASDriver`, read the same pages as the bulk-only bridges |
| NVMe drives behind a JMicron JMS583 | built from a hardware report in [issue 1](https://github.com/JoeMatt/usbsmart/issues/1); not yet run with this driver. See NVMe drives below |

### Intel Macs

The app, the `usbsmart` command and the driver are universal (arm64 and x86_64), so the same
download runs on both. The author has no Intel Mac. What is known about Intel:

| What | Result |
|---|---|
| Every build | CI checks that all three binaries carry both slices and runs the Intel command's decoder tests under Rosetta |
| Driver on an Intel Mac | one user report ([#21](https://github.com/JoeMatt/usbsmart/issues/21)): 2018 Mac mini (T2), macOS 15, SIP on. The driver activated and the app and command read SMART from three bridges (`1058:1078`, `4971:8014`, `0480:0900`) |
| Restart with the driver active on that Mac | failed: the matched drives stayed missing until the driver was deactivated. Still open, see Limits |
| Any other Intel Mac | not tested |

## How it works

A USB disk on macOS is a stack of drivers. This project replaces one layer:

```
IOUSBHostInterface                  the dock's USB interface
  IOUSBMassStorageDriver            Apple's USB mass-storage driver (unchanged)
    IOSCSIPeripheralDeviceNub       one SCSI logical unit
      IOSCSIPeripheralDeviceType00  Apple's disk driver      <- replaced by USBSmartDevice
        IOBlockStorageServices ... IOMedia (disk9)
```

`USBSmartDevice` subclasses `IOUserSCSIPeripheralDeviceType00` from SCSIPeripheralsDriverKit.
Its kernel half is Apple's same disk driver, so the disk appears, mounts and performs as
before; ordinary reads and writes never pass through this project's code. What the subclass
adds is `UserSendCDB`, which the driver uses to send ATA PASS-THROUGH (16) commands to the
bridge. Apple ships helpers for exactly these SMART commands in the same framework.

Two details that are not obvious from Apple's documentation:

- **Winning the match.** Apple's driver and this one both match "Peripheral Device Type 0".
  The SCSI family adds a personality's `IOProbeScore` (clamped below 5000) to its own ranking,
  so any `IOProbeScore` from 1 to 4999 outranks Apple's personality, which has none.
- **Not taking every disk.** `IOParentMatch` with an `IOPropertyMatch` on `idVendor` and
  `idProduct` limits the personality to disks that have that USB device among their ancestors.

No USB transport entitlement is involved, because the driver never touches the USB interface.

It needs; 

- `com.apple.developer.driverkit`
- `...driverkit.family.scsicontroller`
- `...driverkit.allow-any-userclient-access`

all of which Xcode's automatic signing adds to a
development profile on a paid developer account without a request to Apple.

## What the driver can send

The driver can send six ATA commands. Five only read: IDENTIFY DEVICE, SMART READ DATA, SMART
READ THRESHOLDS, SMART READ LOG and SMART RETURN STATUS. The sixth, added in 0.5.0, is SMART
EXECUTE OFF-LINE IMMEDIATE, limited to starting the drive's own short, long or conveyance
self-test in the background, or aborting one. A self-test reads the drive's surface and writes
no user data; the captive forms that hold the drive busy are refused. Each command is checked
byte by byte against that list after it is built and before it is sent (`IsAllowedCDB` in
`Driver/USBSmartDevice.cpp`). There is no code path for SMART enable/disable, log writes,
firmware or any other command, and none should be added casually: the drives this was written
for may hold the only copy of someone's data.

A long self-test makes a drive read every sector, which takes hours and is real work for a
drive that is already failing. Copy anything you need off a suspect drive before running one.

```sh
usbsmart disk9 --selftest short      # or long, conveyance, abort
usbsmart disk9 --selftest-status     # progress and the drive's self-test log
```

`usbsmart --json` carries the same information per drive in `selfTest` (running, percent
remaining, expected times, the log newest first, and the ATA error count) plus `rotation`.
Starting a test needs driver 0.5.0 or later; status and logs work with older drivers.

### NVMe drives (JMicron JMS583)

An NVMe drive in a USB enclosure has no ATA commands, and each bridge maker tunnels NVMe
commands its own way. The driver has one of those ways: JMicron's, the one smartmontools calls
`sntjmicron`. For a disk matched as a JMicron NVMe bridge it can send two NVMe admin commands,
both reads: Identify Controller, and Get Log Page for the 512-byte SMART / Health log. Each
travels as three SCSI transfers with opcode `0xA1`. That opcode is below `0xC0`, so Apple's
`UserSendCDB` passes it while the volume stays mounted; the ASMedia (`0xE6`) and Realtek
(`0xE4`) framings would need the disk unmounted and are not implemented.

```
$ usbsmart disk14
Model Number:     TESTNVME FIXTURE 2TB
Serial Number:    NVMESERIAL0001
Firmware Version: FW2
Capacity:         2,000,398,934,016 bytes [2.00 TB]

SMART overall-health self-assessment test result: PASSED

SMART/Health Information (NVMe Log 0x02)
Critical Warning:                   0x00
Temperature:                        42 Celsius
Available Spare:                    100%
Percentage Used:                    3%
Data Units Written:                 23437500 [12.00 TB]
Power On Hours:                     8941
...
```

The verdict is the drive's own critical warning: zero passes, any bit set fails. The app,
`--json` (an `nvme` object in place of attributes) and `--metrics` (`usbsmart_nvme_*`) carry the
same log. `--smartctl`, `--replay`, self-tests and `--member` are for SATA drives.

A SATA bridge reads those same `0xA1` bytes as ATA PASS-THROUGH (12) asking for an ATA hardware
reset. So the driver sends them only to a disk whose matched personality says
`USBSmartBridge = jmicron-nvme`, and on such a disk it refuses the ATA commands. JMicron reuses
USB IDs across SATA and NVMe products, so an NVMe entry in `bridges.json` for a shared ID must
also name the bridge's firmware revision (`bcdDevice`). `152d:0562` is the JMS562 SATA bridge
and, at revision `0208`, a JMS583 NVMe enclosure; only that revision is matched as NVMe. If
yours is a JMS583 with another revision (`ioreg -p IOUSB -l | grep -e bcdDevice -e idProduct`),
open an issue with it.

One thing the driver does not change: macOS itself still mounts any volume it recognises on the
disk, read-write, exactly as it does without this driver.

## Downloadable releases

[Download the latest USBSmart release](https://github.com/JoeMatt/usbsmart/releases/latest).
Drag USBSmart into Applications. Open Driver Setup, activate the driver, then approve it in
System Settings. Unplug supported drives before activating and plug them back in afterwards:
the app checks, and asks before going ahead with one attached. Before deactivating it asks
to unmount the volumes on those drives. The app requires
macOS 14 or later on an Apple silicon or Intel Mac and runs without a developer account or
Xcode. The download is one universal build for both.

USBSmart checks for signed updates automatically. You can also choose **Check for Updates…**
from the app menu.

The signed GUI and bundled CLI are authorized to connect to this driver through
`com.apple.developer.driverkit.userclient-access`. The distribution driver does not claim
`allow-any-userclient-access`. The CLI carries its profile in a nested app-like bundle, with
a signed launcher preserving the usual command path.

The [release instructions](packaging/release-instructions.txt) describe the three verified
profiles and the packaging workflow. The signed 0.3.2 driver activated on a Mac Studio and
returned distinct SMART reports from all four bays of a Sabrent JMS561 dock.

### Scan history and JSON in 0.4

The app keeps up to 100 scans with valid SMART attributes per drive on this Mac. Select a
connected drive to see what changed since its last valid scan. Open **Scan history** to
browse earlier scans, including drives that are unplugged. History follows the drive when
its `diskN` changes. Drives without a unique identity are shown in the scan without history.

**Export JSON** saves the last completed scan for all connected drives shown in the app.
Run `usbsmart --json` for a fresh scan. The document has `schemaVersion`, `scannedAt`, and
a `drives` array with one `ok`, `partial`, or `error` row per supported drive. Name disks before
the option (`usbsmart disk9 disk12 --json`) to read only those: no command goes to any other
drive, and a name that is not a supported whole disk becomes an `error` row. Readable
reports include a stable hashed `driveId` when available, health and its source, and raw
and normalized SMART values. Raw serial numbers and WWNs are omitted. An empty list means
no supported disks were attached. The CLI returns 4 if any drive reports failure, 1 if a
read was incomplete or failed, and 0 otherwise. The JSON document is available in all
three cases.

Add `--no-wake` to leave sleeping drives alone: a drive macOS has put to sleep (its disk-sleep
timer, "Put hard disks to sleep when possible") gets an `asleep` row with no report, and no
command is sent to it. Any command, even IDENTIFY DEVICE, would make macOS spin the drive up
first. An `asleep` row does not change the exit status. It works with disk names too
(`usbsmart disk9 --json --no-wake`).

### Menu bar monitor

USBSmart puts a SMART status icon in the macOS menu bar. The first time you close the
window, USBSmart asks whether to keep running in the menu bar or quit, with a checkbox to
hide the Dock icon (and Command–Tab entry) while no window is open. It remembers the answer;
change it, or have it ask again, under Settings → General, the USBSmart menu, or the menu
bar icon's menu. Click the icon to see each drive's verdict, open its report, or
refresh. A drive with an unknown verdict or an incomplete read gets an attention
icon. While the app runs, it scans connected drives every five minutes by default.
These scans skip a drive macOS has put to sleep, since any command would spin it up again; it
keeps its last report, marked asleep. Refresh, and connecting a drive, read every drive.
Turn off **Scan every 5 minutes** in the menu to pause periodic scans. Press
**Command–Comma** to open Settings.

### Prometheus and Grafana

`usbsmart --metrics` reads connected supported drives and writes Prometheus text to stdout.
As with `--json`, disk names before the option limit the read to those disks. Output for named
disks leaves out `usbsmart_scan_timestamp_seconds` and `usbsmart_connected_drives`, so one file
per disk (`usbsmart-disk9.prom`, …) can sit in the same textfile directory; Node Exporter's
`node_textfile_mtime_seconds` then shows each file's age. Remove a disk's file when the disk goes
away: a drive that comes back under another disk name would otherwise be in two files, and Node
Exporter rejects the duplicate series. For the same reason, a named read checks `drive_id` for
duplicates only among the disks named, so two drives that report the same identity get the same
`drive_id` in separate files; a full `usbsmart --metrics` gives them distinct `bsd:` IDs.
It returns success when it emits metrics, even if a drive fails or a read is incomplete.
Use `usbsmart_drive_health{state="failed"}` for failures and
`usbsmart_drive_health{state="unknown"}` for inconclusive health. Each is 1 when active.
`usbsmart_drive_read_status{state="error"}` tracks read errors separately. With `--no-wake`, a
sleeping drive has only `usbsmart_drive_info` and `usbsmart_drive_read_status{state="asleep"}`,
under a `bsd:` drive ID, since its identity was not read. Its `drive_health` series pauses while
it sleeps, so alert on `max_over_time(usbsmart_drive_health{state="failed"}[1d]) == 1` to keep a
failure visible until the drive has been read again. The exit status ignores sleeping drives.

For a Mac that already runs [Node Exporter](https://github.com/prometheus/node_exporter#textfile-collector),
set its `--collector.textfile.directory` to the directory below. Run this as the same
user every few minutes. The temporary file and final export stay on the Mac's internal disk.

```sh
set -eu
dir="$HOME/Library/Application Support/node_exporter/textfile"
mkdir -p "$dir"
temporary=$(mktemp "$dir/.usbsmart.XXXXXXXX")
trap 'rm -f "$temporary"' EXIT
/Applications/USBSmart.app/Contents/MacOS/usbsmart --metrics > "$temporary"
mv -f "$temporary" "$dir/usbsmart.prom"
```

Have Prometheus scrape Node Exporter and use that Prometheus instance as Grafana's data
source. Example panel queries:

| Panel | PromQL |
| --- | --- |
| Temperature | `usbsmart_drive_temperature_celsius` |
| Drive failure | `usbsmart_drive_health{state="failed"} == 1` |
| Health unavailable | `usbsmart_drive_health{state="unknown"} == 1` |
| Pending sector attribute | `usbsmart_attribute_raw_value{attribute_id="197"}` |
| Minutes since the last scan | `(time() - usbsmart_scan_timestamp_seconds) / 60` |

The `drive_id` label is the hashed ID from JSON. If a drive's ID is unavailable or
ambiguous, the label starts with `bsd:` and may change after a reconnect. To use the
drive model as the temperature panel's legend, set the legend to `{{model}}` and query:

```promql
usbsmart_drive_temperature_celsius
  * on (job, instance, drive_id) group_left(model) usbsmart_drive_info
```

Raw attribute values are vendor-specific, and the power-on metric assumes attribute 9
reports hours. A missing attribute produces no sample. Watch scan freshness so a
stopped collector does not make an old report look current.

## Install

You need a paid Apple Developer account, Xcode with the DriverKit SDK, and
[XcodeGen](https://github.com/yonaskolb/XcodeGen) (`brew install xcodegen`).

1. In `project.yml`, change `DEVELOPMENT_TEAM` to your Team ID and the three
   `PRODUCT_BUNDLE_IDENTIFIER` values to identifiers of your own (the driver's must be the
   app's plus `.driver`). Change `driverIdentifier` in `Host/USBSmartApp.swift` to match.
2. Build. Xcode registers the identifiers, the capabilities and this Mac for you:

   ```bash
   xcodegen generate
   ```

   ```bash
   xcodebuild -project USBSmart.xcodeproj -scheme USBSmartHost -configuration Release -derivedDataPath build -allowProvisioningUpdates build
   ```

3. Copy the app to Applications (macOS only loads drivers from apps there) and activate:

   ```bash
   cp -R build/Build/Products/Release/USBSmart.app /Applications/
   ```

   ```bash
   open /Applications/USBSmart.app --args --activate
   ```

4. Approve it: System Settings → General → Login Items & Extensions → Driver Extensions →
   switch USBSmart on. This is the normal consent prompt for any driver; it does not lower the
   Mac's security.
5. Unplug and replug the dock.

Open USBSmart to see supported drives in the sidebar. Select a drive for its identity, health
summary and SMART attributes. Refresh reads the pages again, and the list updates when drives
are connected or removed. Driver setup is available from the toolbar. No Terminal is needed
to read a report.

The command is also inside the app. To have it on your `PATH`:

```bash
ln -s /Applications/USBSmart.app/Contents/MacOS/usbsmart /opt/homebrew/bin/usbsmart
```

A development-signed driver runs only on Macs registered in your developer account, and the
signing lasts a year. The public download uses Developer ID signing and is notarized by Apple.

To renew or update: rebuild, eject the dock's volumes, copy the app again,
activate again. Bump both version numbers in `project.yml` for any driver change, or macOS
keeps the installed one.

To remove it: `open /Applications/USBSmart.app --args --deactivate`, then delete the app.

`--activate` stops to ask when a drive the driver matches is attached, and both it and
`--deactivate` stop to ask before unmounting volumes on those drives, changing nothing if a
volume will not unmount. Add `--force` to skip those checks, for a Mac where the drives are
already unavailable.

## Use

```
usbsmart                          list the disks the driver is attached to
usbsmart disk9                    identity, health verdict, attribute table
usbsmart disk9 --smartctl         the same pages decoded by smartctl -a, with its drive database
usbsmart disk9 --smartctl -x      any other smartctl options
usbsmart disk9 --raw              hex dump of the raw 512-byte pages
usbsmart disk9 --save pages/      write the raw pages as .bin files
usbsmart --decode pages/          decode pages saved earlier
usbsmart disk9 --replay           the pages as text that `smartctl -a -` reads on stdin
usbsmart disk9 --debug            also show each command sent and the bridge's answer
usbsmart disk9 --members          the drives inside a two-bay ASMedia ASM1352R enclosure
usbsmart disk9 --member 2         read one of those drives (any report option above)
```

A disk that macOS gave no `diskN` name is listed last, with an ID such as `0x100036c34`. Use the
ID in place of the name (`usbsmart 0x100036c34`). It changes when the disk is reconnected.

### Two-bay enclosures (ASM1352R)

Two-bay RAID enclosures built on the ASMedia ASM1352R show the Mac one combined disk, and the
ordinary commands reach only the first drive inside. The bridge picks a member drive from a
reserved value in the ATA PASS-THROUGH protocol field (0xD for the first, 0xE for the second),
the same form smartmontools uses for `-d usbasm1352r,N`. `--members` asks the combined disk and
both members to identify themselves; `--member 1|2` reads one drive. Only the four one-sector
reads can name a member: SMART RETURN STATUS and self-tests cannot, so a member's health verdict
is worked out from its thresholds, and the driver refuses anything else.

`--smartctl` works because smartctl can replay a recorded session: given `-` as the device, it
reads `smartctl -r ataioctl,2` debug output from standard input and decodes it as if it had
talked to the drive. `usbsmart` writes the pages it read in that format. Install smartctl with
`brew install smartmontools`.

Exit status is 4 when the drive reports failure (its own verdict, or an attribute at or below
its threshold), so the command can be used in scripts.

Saved pages contain the drive's serial number. `captures/` is git-ignored for that reason.

## Drives on another Mac

USBSmart can show the drives plugged into another Mac on your network, such as a headless Mac
in a closet. Open USBSmart 0.6.0 or later on both Macs.

1. On the Mac with the drives, open Settings → Other Macs, turn on **Allow paired Macs to manage
   USBSmart on this Mac** and click **Pair a Mac…**. Over SSH, `usbsmart remote pair` does the
   pairing step.
2. On the Mac you are sitting at, open Settings → Other Macs and click **Pair…** next to the
   first Mac. It shows an 8-digit code; type it here.
3. Back on the first Mac, finish pairing, but only if the second Mac says the code matched.

The other Mac's drives then appear in the sidebar under its name, with a menu in the toolbar to
show all Macs, this Mac or one Mac. Refresh asks every connected Mac to scan again. Scan history
is the history kept by the Mac the drive is plugged into. Select a Mac before exporting JSON
to save just that Mac’s drive reports.

Remote management is off until you turn it on, and only paired Macs can connect. A paired Mac
can ask for the latest scan, the scan history and a new scan, nothing else. `usbsmart remote
list`, `revoke` and `allow` manage pairings and an optional address allow-list. Pairing is
shared with the other apps that use [DriveLink](https://github.com/JoeMatt/drivelink).

## Adding another bridge

`bridges.json` lists the exact USB bridge IDs.
`scripts/generate-bridges.py` generates both the driver personalities in `Driver/Info.plist`
and the compatibility list in the app. The driver code uses the same standard SAT commands
for every match, except entries marked `"protocol": "jmicron-nvme"`.

| USB IDs | Bridge family | Status with USBSmart |
| --- | --- | --- |
| `2109:0715` | VIA Labs VL715 | Verified on hardware |
| `174c:55aa`, `174c:1153`, `174c:235c` | ASMedia SATA | Untested candidates |
| `152d:0567`, `152d:0577`, `152d:0578`, `152d:0579`, `152d:0580` | JMicron SATA | Untested candidates |
| `152d:1561` | JMicron JMS561 (Sabrent SATA dock) | SMART reads verified on four bays |
| `152d:0583` | JMicron JMS583 (SATA mode) | Verified on hardware |
| `0bc2:2344` | Seagate Portable (UAS) | Verified on hardware |
| `1e91:a0a1` | OWC Mercury On-The-Go Pro | Verified on hardware |
| `1759:5000`, `1759:5002`, `1759:5100` | LucidPort SATA | Untested candidates |
| `152d:0562` revision `0208`, `152d:a583` | JMicron JMS583 NVMe | NVMe candidates; the first was read on hardware by a fork, neither yet with this driver |

The catalog also includes exact USB IDs from a pinned
[smartmontools bridge database snapshot](https://github.com/smartmontools/smartmontools/blob/3e35033664efd115a1ca523701f9f41a10b94b6b/drivedb/drivedb.h).
The imported entries use plain `-d sat` without a firmware restriction, warning, or conflicting
mode. Each imported ID is a candidate until tested through Apple's `UserSendCDB`. UAS operation
is verified on one bridge (`0bc2:2344`). The driver matches exact IDs individually.

To add a bridge, add its exact USB vendor/product pair to `bridges.json` with `verified: false`,
then run `python3 scripts/generate-bridges.py`. Bump the driver version, rebuild and activate,
then safely eject mounted volumes before reconnecting the dock. Mark a bridge verified only
after testing real SMART pages with this driver. CI checks that the generated matches stay
in sync with the catalog.

To ask for one without editing anything, file the
[Add USB device IDs](https://github.com/JoeMatt/usbsmart/issues/new?template=device-ids.yml)
form. `scripts/add-bridges.py` checks the IDs and a workflow opens the pull request that adds
them as unverified candidates; a maintainer merges it. The same script works by hand:
`python3 scripts/add-bridges.py --id 1058:2621 --name "WD Elements"` appends the entry, raises
the driver version and regenerates the matches.

Bridges that require proprietary commands or ATA PASS-THROUGH (12) are outside the current
command set. A listed bridge may still reject SMART commands, in which case the app reports
the failed read. There is a
[developer forum report](https://developer.apple.com/forums/thread/802099) of `UserSendCDB` not
moving data over UAS.

## Limits

- SATA drives, plus NVMe drives behind a JMicron JMS583. Other NVMe-to-USB bridges (ASMedia,
  Realtek) use commands that macOS only passes to an unmounted disk.
- Drives with SMART switched off return no attributes; this tool will not switch it on.
- Only the attribute names smartctl uses as generic defaults are built in. Vendors reuse some
  IDs with other meanings; `--smartctl` applies smartctl's per-drive database.
- A matched drive can be left with no driver at all. One report
  ([#21](https://github.com/JoeMatt/usbsmart/issues/21): Intel Mac mini, macOS 15) had three
  matched drives missing after a restart, and other external volumes left unmounted, until the
  driver was deactivated. Logs from a later test on the same Mac show the hand-over failing,
  not the driver: on activation macOS took Apple's driver off all three drives at once, this
  driver started normally on two, and the third was never matched to any driver until
  deactivation. The cause is not known and it has not been reproduced elsewhere; whether the
  restart failed the same way is not confirmed. No setting keeps the driver from claiming
  drives during boot. Until this is understood, deactivate the driver on a Mac that has to
  restart unattended: `open /Applications/USBSmart.app --args --deactivate`.
- Activating or deactivating the driver while a matched drive is mounted can disconnect it
  without a clean unmount. The same report's logs show this on activation and on
  deactivation; the volumes checked clean afterwards. The app now asks for matched drives to
  be unplugged before it activates, so there is nothing to hand over, and unmounts their
  volumes before it deactivates. Neither has been tested on a Mac where the disconnect
  happens, and neither helps a drive that is attached when the Mac starts up.

## Layout

| Path | What |
|---|---|
| `Driver/` | The dext. `USBSmartDevice.*` is the disk driver subclass and the only place commands are built; `USBSmartUserClient.*` is the command's connection to it; `USBSmartShared.h` is the wire format between them |
| `CLI/` | `usbsmart`. `Driver.swift` finds the driver and calls it, `Pages.swift` decodes the ATA pages, `main.swift` is arguments and output |
| `Shared/` | Code the command and the app both use: reports, scans, and `NVMe.swift` for the NVMe health log |
| `Host/` | The app that installs the driver |
| `tests/` | A decoder check on made-up pages that needs no hardware: `tests/decoder.sh path/to/usbsmart` |
| `project.yml` | XcodeGen spec. The `.xcodeproj` is generated and not committed |

## License

MIT. See [LICENSE](LICENSE).

## Storage management suite

Three Mac storage tools that work together. Each one works alone. Installed together, Drive Manager shows SMART health from USBSmart and bay, alert and history data from Drobo DriverKit.

USBSmart uses [DriveLink](https://github.com/JoeMatt/drivelink) to read drive health from a paired Mac on the local network.

| Tool | What it does | Links |
| --- | --- | --- |
| **Drive Manager** | Every drive, the port and hub it is on, its volumes, speed and free space. Verified copies between drives. | [Project page](https://joemattiello.dev/DriveManager/) · [Source](https://github.com/JoeMatt/DriveManager) |
| **USBSmart** | SMART health, temperature and wear for SATA drives in USB docks on Apple silicon and Intel Macs. | [Project page](https://joemattiello.dev/usbsmart/) · [Source](https://github.com/JoeMatt/usbsmart) |
| **Drobo DriverKit** | DriverKit driver and dashboard for the Drobo 8D Thunderbolt array on Apple silicon. | [Project page](https://joemattiello.dev/drobo-driverkit/) · [Source](https://github.com/JoeMatt/drobo-driverkit) |
