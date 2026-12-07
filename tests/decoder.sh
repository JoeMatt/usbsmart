#!/bin/sh
# Decoder check that needs no hardware: builds a made-up set of ATA pages, decodes them with
# `usbsmart --decode`, and compares the result with tests/expected.txt.
#   usage: tests/decoder.sh path/to/usbsmart
set -eu
tool=$1
here=$(cd "$(dirname "$0")" && pwd)
work=$(mktemp -d)
mkdir "$work/fixture"
python3 "$here/make_fixture.py" "$work/fixture"
# The first line names the source directory, which differs per run.
(cd "$work" && "$tool" --decode fixture) | tail -n +2 > "$work/actual.txt"
diff -u "$here/expected.txt" "$work/actual.txt"

# Bay 2's case: a valid threshold page with IDs but no usable limits, and no drive verdict.
mv "$work/fixture/health.txt" "$work/health.txt"
python3 - "$work/fixture/smart-thresholds.bin" <<'PY'
from pathlib import Path
import sys

path = Path(sys.argv[1])
page = bytearray(path.read_bytes())
for slot in range(30):
    page[3 + 12 * slot] = 0
page[-1] = -sum(page[:-1]) % 256
path.write_bytes(page)
PY
unknown=$("$tool" --decode "$work/fixture")
printf '%s\n' "$unknown" | grep -q '^SMART overall-health: UNKNOWN .*all reported thresholds are zero'

# An NVMe drive saved with --save: the health log and the start of Identify Controller.
mkdir "$work/nvme"
python3 - "$work/nvme" <<'PY'
from pathlib import Path
import struct, sys

out = Path(sys.argv[1])
identify = bytearray(512)
identify[4:24] = b'NVMESERIAL0001'.ljust(20)
identify[24:64] = b'TESTNVME FIXTURE 2TB'.ljust(40)
identify[64:72] = b'FW2'.ljust(8)
log = bytearray(512)
struct.pack_into('<BHBBB', log, 0, 0, 315, 100, 10, 3)
for offset, value in ((32, 1_000_000), (48, 23_437_500), (112, 250), (128, 8941), (144, 93)):
    struct.pack_into('<Q', log, offset, value)
(out / 'nvme-identify.bin').write_bytes(identify)
(out / 'nvme-smart-log.bin').write_bytes(log)
(out / 'capacity.txt').write_text('2000398934016\n')
PY
(cd "$work" && "$tool" --decode nvme) | tail -n +2 > "$work/nvme.txt"
diff -u "$here/expected-nvme.txt" "$work/nvme.txt"
# A critical warning is the drive's own failure verdict: exit status 4.
printf '\004' | dd of="$work/nvme/nvme-smart-log.bin" bs=1 count=1 conv=notrunc 2>/dev/null
status=0
"$tool" --decode "$work/nvme" > "$work/nvme-failed.txt" || status=$?
[ "$status" -eq 4 ]
grep -q 'FAILED!' "$work/nvme-failed.txt"
grep -q 'reliability is degraded' "$work/nvme-failed.txt"
# A capture whose health log could not be read still decodes, with no verdict.
rm "$work/nvme/nvme-smart-log.bin"
partial=$("$tool" --decode "$work/nvme")
printf '%s\n' "$partial" | grep -q '^Model Number:     TESTNVME FIXTURE 2TB'
printf '%s\n' "$partial" | grep -q '^SMART overall-health: UNKNOWN'
echo "decoder check passed"
