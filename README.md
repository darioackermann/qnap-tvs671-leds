# qnap-tvs671-leds

Bring back the front-panel disk and status LEDs of a **QNAP TVS-671** running
**TrueNAS SCALE**, driven by ZFS pool health.

![TVS-671 front panel: status LED green, bays 1, 2 and 4–6 green, bay 3 red](docs/front-panel.jpg)

*Status green, five bays green (blinking on I/O), bay 3 lit red during
testing.*

Stock TrueNAS leaves the bay LEDs dark and the status LED a fixed green. This
script turns them back into something useful:

| LED | State |
| --- | --- |
| Bay green | healthy pool disk. The backplane blinks it on disk I/O by itself. |
| Bay red | disk is faulted / degraded / removed / offline or has read, write or checksum errors, or a pool disk disappeared from its slot |
| Bay off | empty bay, or a disk that is in no pool |
| Status red | any pool (including `boot-pool`) is not `ONLINE` |
| Status green | all pools `ONLINE` |

It's one bash script with no dependencies beyond what TrueNAS already ships
(`zpool`, `i2cset`, the `gpio-f7188x` and `i2c-i801` kernel modules). No
Developer Mode or out-of-tree module is needed.

## Tested on

| | |
| --- | --- |
| Model | QNAP TVS-671 |
| DMI product / BIOS | `QW56` / `QW56IR15` (Insyde) |
| Mainboard / backplane | QW560 / QW830 |
| Super I/O | Fintek F71869A |
| OS | TrueNAS SCALE 25.10.10, kernel `6.12.122-production+truenas` |

According to the same QTS firmware, the **TVS-471** (backplane QW690, 4 bays)
and **TVS-871** (QW670, 8 bays) use the identical QW560 mainboard and the
same LED commands. They should work with an adjusted bay table, but are
untested. The script refuses to run on any board whose DMI product name doesn't
start with `QW56` (override with `FORCE=1` at your own risk).

## Install

1. Copy `nas-leds.sh` to a dataset on a data pool, not the boot pool, so it
   survives TrueNAS updates. For example:
   `/mnt/<pool>/scripts/nas-leds.sh`, then `chmod +x` it.
2. Check the bay mapping: `sudo /mnt/<pool>/scripts/nas-leds.sh test` lights
   each bay red for 4 s and prints the disk's model and serial. If your
   order differs, copy `nas-leds.conf.example` to `nas-leds.conf` next to the
   script and fix `BAYS`.
3. In the TrueNAS UI, under **System → Advanced Settings**:
   - **Cron Jobs → Add:** command `/mnt/<pool>/scripts/nas-leds.sh`, user
     `root`, custom schedule `* * * * *`. Tick *Hide Standard Output* and
     *Hide Standard Error*, or you get a mail every minute.
   - **Init/Shutdown Scripts → Add:** type *Script*, same path, when
     *Post Init* (pools must be imported first).

Don't use `crontab -e`: TrueNAS doesn't keep it across reboots and updates.
The UI entries live in the config database.

Each run loads the drivers it needs, auto-detects the SMBus number, and
re-applies every LED. Manual changes or glitches therefore heal within a
minute. Bays are mapped by `/dev/disk/by-path`, so `sdX` letters shuffling
between boots don't matter.

Commands:

```
nas-leds.sh          # update (default; what cron runs)
nas-leds.sh test     # walk the bays, red for 4 s each
nas-leds.sh off      # all bay LEDs off, status green
nas-leds.sh --help
```

To test the whole chain end to end on a redundant pool:
`zpool offline <pool> <disk>`. Its bay and the status LED go red within a
minute. Then run `zpool online <pool> <disk>`.

## The LED map

Everything below comes from QNAP's own hardware description in the QTS
firmware, `/etc/model_QW560_QW830_10_10.conf`. It was then confirmed on the
hardware where marked.

**Fintek F71869A GPIOs.** The QTS notation `SIO:I<reg>:B<bit>` is a Super I/O
register and bit. Register `0xC1` is the GPIO bank 3 output-data register and
`0x81` is bank 7's. All outputs are **active-low** (0 = on).

| Function | QTS entry | Fintek pin | Linux gpio | Confirmed |
| --- | --- | --- | --- | --- |
| Status LED green | `SIO:IC1:B5` | GPIO35 | 539 | lit while pin reads 0 |
| Status LED red | `SIO:IC1:B6` | GPIO36 | 540 | |
| Front USB LED | `SIO:IC1:B3` | GPIO33 | 537 | yes, toggled |
| JBOD LED | `SIO:IC1:B7` | GPIO37 | 541 | |
| 10G LED | `SIO:I81:B2` | GPIO72 | 565 | |
| Reset button (input) | `SIO:I82:B1` | GPIO71 | 564 | |
| USB copy button (input) | `SIO:I82:B5` | GPIO75 | 568 | |

`0x82` is bank 7's pin-status (input) register. The file also lists redundant
PSU inputs at `I82:B2/B3`, which are the same pins as the 10G LED. Neither
feature exists on the TVS-671, so those entries are generic leftovers.

**Backplane LED controller, I2C/SMBus address `0x33`.** Every LED is a single
SMBus *send byte* (`i2cset -y <bus> 0x33 <byte>`). The byte is
`type + 2 × bay`, plus 1 to switch off:

| LED | On (bay N) | Off | Confirmed |
| --- | --- | --- | --- |
| Error (red) | `0x80 + 2N` | `0x81 + 2N` | yes |
| Present (green) | `0x40 + 2N` | `0x41 + 2N` | yes |
| Locate | `0x00 + 2N` | `0x01 + 2N` | |
| Chassis locate | `0xC0` | `0xC1` | |

Other I2C devices in the same file:

| Address | Function |
| --- | --- |
| `0x54` | mainboard VPD EEPROM |
| `0x56` | backplane VPD EEPROM |
| **`0x4E`** | **per-bay disk power** (`POWER_SUPPLY = I2C:0x4E:I10:B0..B5`) |

> **Never write to `0x4E`.** It cuts power to the disks. This script only ever
> addresses `0x33`.

## Findings along the way

### The LEDs

- **qnap8528 doesn't apply.** The well-known
  [qnap8528](https://github.com/0xGiddi/qnap8528) driver targets QNAP's ITE
  IT8528 embedded controller. The TVS-671 isn't in its table and has no such
  chip. Its tell is `dmesg` showing a *Fintek LPC SuperIO Consumer IR
  Transceiver*.
- **The mainline kernel already has the driver.** `modprobe gpio-f7188x`
  binds to the F71869A and registers 8 GPIO banks (6/8/8/8/8/5/8/8 pins,
  Linux numbers 512–570). Bank *n* starts at 512 plus the sum of the earlier
  banks' sizes: GPIO3x = 534–541, GPIO7x = 563–570.
- **The disk LEDs aren't on GPIO at all.** At idle the F71869A had 19 output
  pins. Neither active-low nor active-high explained the front panel until the
  firmware showed the bay LEDs sit behind an I2C controller on the backplane.
  Unexplained outputs remain: GPIO32 (536), GPIO50–54 (550–554) and GPIO60–63
  (555–558). They're absent from QNAP's map, so leave them alone.
- **Reading a pin can change it.** libgpiod's `gpioget` switches a line to
  input, which can turn off whatever it drives. The sysfs interface
  (`/sys/class/gpio/export`, then read `direction`/`value`) leaves the pin
  untouched. TrueNAS doesn't ship libgpiod anyway.
- **The SMBus driver isn't loaded by default.** `i2cdetect -l` prints nothing
  on stock TrueNAS until `modprobe i2c-i801 i2c-dev`. Then the Intel PCH SMBus
  shows up as `SMBus I801 adapter at 7040` (bus 0 here), next to the i915 GMBUS
  adapters.
- **Red overpowers green.** Both halves of a bay LED can be on at once, but
  red is so much brighter that the mix just looks red. There's no usable amber.
- **Green blinks on I/O for free.** Once the "present" LED is on, the
  backplane gates it with the SATA activity signal, so healthy bays blink on
  every read and write.
- **Bays 5 and 6 are on different controllers.** Bays 1–4 hang off the
  Intel SATA controller (`pci-0000:00:1f.2-ata-1..4`). Bays 5 and 6 each sit on
  port 2 of a separate two-port controller (`77:00.0`, `78:00.0`).

### Decrypting QTS firmware

The map came from the official firmware image for the TVS-x71,
`TVS-X71_20261216-5.2.12.3715.img`. It was unpacked with
[`tools/qnap-fw-decrypt.py`](tools/qnap-fw-decrypt.py), a dependency-free
Python 3 decryptor included in this repo:

```
python3 tools/qnap-fw-decrypt.py TVS-X71_20261216-5.2.12.3715.img fw.tgz
mkdir fw && tar -xzf fw.tgz -C fw           # "trailing garbage" error is normal
mkdir initrd && cd initrd && lzma -dc ../fw/initrd.boot | cpio -idm --no-absolute-filenames
grep -A3 LED etc/model_QW560_QW830_10_10.conf
```

`cpio` complains that it can't create device nodes without root. That's
harmless. The `etc/` files are all you need.

What the image looks like:

- **Trailer.** The image ends with a 74-byte footer: `icpnas`, the encrypted
  length (`0x00100000`, 1 MiB, little-endian), then model `TS-X71`, version
  `5.2.12`, date and build. QTS 5 also appends a base64 signature block just
  before the footer.
- **Cipher.** Only the first 1 MiB is encrypted, with QNAP's variant of the
  PC1 cipher. Textbook PC1-128 (8 rounds) produces garbage. QNAP's version
  differs in two ways:
  - It runs `len(key) // 2` rounds, which is 7 for the 15-character key.
  - It treats key bytes as **signed** chars, sign-extending the high byte.

  With only 7 rounds, the 15th character of the key is never used. So
  `QNAPNASVERSION4` and `QNAPNASVERSION5` decrypt identically.
- **Contents.** The result is a gzip'd tar, with QNAP's trailing signature
  making `tar` complain at the end, which is harmless. It contains
  `initrd.boot` (LZMA cpio), `rootfs2.bz`, `rootfs_ext.tgz`, `qpkg.tar`,
  `bzImage` and more. The initrd's `/etc` has one `model_<mainboard>_<backplane>_*.conf`
  per model: QW560 + QW670 (TVS-871), QW690 (TVS-471) and QW830 (TVS-671).

Credit for how to decrypt it goes to the public write-ups of the PC1 variant:

- [ulidtko's `qnap-qts-fw-cryptor.py`](https://gist.github.com/ulidtko/966277a465f1856109b2d2674dcee741),
  the source the algorithm in `tools/qnap-fw-decrypt.py` follows. It's
  itself based on [this pastebin](https://pastebin.com/KHbX85nG).
- [galaxy4public's `pc1.c`](https://gist.github.com/galaxy4public/0420c7c9a8e3ff860c8d5dce430b2669),
  a C implementation that also handles the `icpnas` footer.
- [max-boehm/qnap-utils](https://github.com/max-boehm/qnap-utils), for the
  overall extraction flow and the `QNAPNASVERSION4` key.

A textbook 8-round PC1-128 produces nothing useful. With 7 rounds but
unsigned key bytes, only the first two bytes come out right (`1f 8b`, the gzip
magic). The signed-char detail is what makes the rest decode.

## Disclaimer

Unofficial and unaffiliated with QNAP or iXsystems. It pokes hardware
registers on the strength of QNAP's own config file. That file was correct
for every LED tested here, but your unit may differ. Use at your own risk.

## License

[Apache-2.0](LICENSE). `tools/qnap-fw-decrypt.py` reimplements the algorithm
from the gists credited above.
