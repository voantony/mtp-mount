# mtp-mount (formerly kindle-mtp-mount)

[![Latest release](https://img.shields.io/github/v/release/voantony/mtp-mount)](https://github.com/voantony/mtp-mount/releases/latest)
[![MIT license](https://img.shields.io/badge/license-MIT-blue.svg)](LICENSE)

Mount **any Android phone, tablet, Kindle, or MTP device** on macOS as a native
read-write removable drive in Finder — with **resumable batch transfers and
two-way folder sync** in both a menu-bar GUI app (`.dmg`) and a CLI. **100%
Free and Open Source (MIT).**

Plug in your Android phone (Pixel, Samsung Galaxy, OnePlus, Nothing, Xiaomi,
Sony, etc.), e-reader (Kindle, Boox, Kobo), or MTP camera by USB and it shows
up under **Locations** in Finder with an eject button, just like a USB stick.
Browse it in Finder, Quick Look photos, drag files on and off, or run
resumable batch transfers and folder syncs in either direction.

<p align="center"><img src="docs/images/finder-kindle.png" width="380" alt="An MTP device's files open in a native macOS Finder window"></p>
<p align="center"><sub>An MTP device mounted natively in macOS Finder.</sub></p>

## Why this exists (FOSS vs. paid & clunky MTP apps)

macOS still has no built-in MTP support in Finder, and Google discontinued
Android File Transfer (which was already flaky and prone to crashing). If you
search for an alternative on macOS today, you mostly run into two frustrations:

- **Paid & subscription apps** (such as MacDroid, Commander One, and similar
  commercial utilities) charge recurring fees or lock basic read-write Finder
  mounting behind a "Pro" paywall.
- **Clunky standalone file-manager apps** trap your device inside a separate
  two-pane window instead of mounting it as a real macOS drive. You can't use
  Finder, Quick Look, Terminal, `rsync`, Preview, or other Mac apps directly —
  and when a large MTP batch transfer drops halfway through because of a USB
  hiccup, you're stuck starting over or manually diffing folders.

**This project is 100% Free and Open Source (MIT)** — no paywalls, no
subscriptions, no ads, no telemetry, and no kernel extensions or Recovery Mode
hacks:

- **Native Finder drive:** uses [libmtp](https://github.com/libmtp/libmtp) +
  [macFUSE 5](https://macfuse.github.io/) (FSKit backend) so your Android
  device mounts right at `/Volumes/<Device>` under **Locations**.
- **Works with all Android & MTP devices:** automatically detects connected
  MTP devices, supports multiple storages (Internal shared storage + SD card
  appear as top-level folders), and works with Kindles too (`kindle-mount` /
  `kindle-unmount` aliases are kept for compatibility).
- **Resumable batch transfers & two-way folder sync:** includes `mtp-sync` and
  a built-in **Sync & Batch Transfer** GUI window so dropped multi-gigabyte
  transfers pick up right where they left off — in either direction.

## Install

- **App (easiest):** download **Mount MTP** (`.dmg`) from the
  [latest release](https://github.com/voantony/mtp-mount/releases/latest),
  drag **Mount MTP** to Applications, and open it (right-click → **Open** the
  first time; see [First launch](#mac-app)). You also need
  [macFUSE](https://macfuse.github.io/) 5.x with its file system extension
  turned on; see [Setup](#setup).
- **With your AI agent:** give it this repo's link
  (`https://github.com/voantony/mtp-mount`). [AGENTS.md](AGENTS.md)
  tells it what to run and which steps you have to do yourself, and
  [install.sh](install.sh) does the rest.
- **Manually (command line):** install [macFUSE](https://macfuse.github.io/)
  5.x and [Homebrew](https://brew.sh), then run `./install.sh` in a copy of
  this repo. After that, complete the one-time step in [Setup](#setup).

**Read-write by default.** Copying, renaming, creating folders, and deleting
all work. Use `mtp-mount --ro` or the app's **Read-only** switch to only
browse.
**Deletes are immediate and permanent.** There's no Trash on MTP devices, so
anything you delete there is gone.

## Requirements

- macOS 15.4 or later, on Apple silicon
- [macFUSE](https://macfuse.github.io/) 5.x, with its file system extension
  turned on (see [Setup](#setup))
- `libmtp` from Homebrew: `brew install libmtp` (not needed for the app, which
  bundles `libmtp` and `libusb`)
- Python 3 (built into macOS) for `mtp-sync`

## Setup

After installing macFUSE, turn on its file system extension once:

**System Settings → General → Login Items & Extensions → File System
Extensions → macFUSE** (switch it on).

Until you do, mounting fails with "File system extension not enabled".

**Don't enable kernel extensions in Recovery Mode.** That step is only needed
for macFUSE's older kernel-extension backend. This tool uses the FSKit backend,
which needs no kernel extension and no security changes to your Mac.

## Build and install

```sh
./install.sh    # checks requirements, builds, tests, installs to ~/.local/bin
                # (safe to re-run; ./install.sh --prefix DIR for another folder)

# or by hand:
make            # builds ./mtpfs
make test       # unit tests (C FUSE mock device + Python resumable sync suite)
make install    # copies mtpfs, mtp-mount, mtp-unmount, mtp-sync (+ kindle-* aliases) to ~/.local/bin
                # (change with: make install PREFIX=/some/dir)
```

## Use (CLI)

1. **Quit other MTP apps first** — especially **Android File Transfer** (and
   its background `Android File Transfer Agent`), **OpenMTP**, or **Calibre**.
   Only one program can hold an MTP device at a time.
2. Plug in your Android phone or Kindle with a **USB data cable**, unlock it,
   and on Android pull down the USB notification and choose **File Transfer /
   MTP**.
3. Mount it:

```sh
mtp-mount --list               # see connected MTP devices (index, VID:PID, name)
mtp-mount                      # mount first device read-write at /Volumes/<Device>
mtp-mount --ro                 # read-only: every change is refused
mtp-mount --device 18d1:4ee1   # pick a specific device by VID:PID or index
mtp-mount --storage "SD card"  # mount only one storage on a multi-storage phone
mtp-unmount                    # unmount and release USB cleanly
```

> Backward compatibility: `kindle-mount` and `kindle-unmount` are installed as
> aliases for `mtp-mount` and `mtp-unmount`.

The drive appears at `/Volumes/<DeviceName>` and in Finder's sidebar under
**Locations** with an eject button. Ejecting it there unmounts it and releases
USB. It's mounted as a "local" macFUSE volume for this; pass `--no-local` if
you want to hide it from Locations. Spotlight doesn't index it, and macOS
clutter (`.DS_Store`, `._*`, `.Trashes`, `.fseventsd`) is kept in memory only
and never written to the device. Logs go to `~/Library/Logs/mtp-mount.log`.

If the device is busy, `mtp-mount` says so and stops. It never retries in a
loop and never resets the USB connection.

## Resumable batch transfers & two-way folder sync (`mtp-sync`)

MTP connections are notorious for dropping halfway through large photo/video
backups or music transfers. `mtp-sync` adds protocol-grade resumability and
bidirectional folder sync on top of your mounted drive (drawing on proven FOSS
transfer/sync designs like `rsync --partial`, `rclone bisync`, `tus`
byte-offset resume, and `android-transfer-slop`):

```sh
# Pull photos/videos from Android to Mac (resumable, byte-offset .mtppart resume)
mtp-sync pull "/Volumes/Pixel 9/DCIM" ~/Photos/Pixel

# Push a music or book library from Mac to Android/Kindle (resumable)
mtp-sync push ~/Music "/Volumes/Pixel 9/Music"

# Two-way folder sync (Mac <-> Device) with 3-way baseline & safe conflict handling
mtp-sync bisync ~/Documents/Sync "/Volumes/Pixel 9/Documents/Sync"

# Preview any transfer/sync without modifying files
mtp-sync bisync --dry-run ~/Documents/Sync "/Volumes/Pixel 9/Documents/Sync"

# If the USB cable gets bumped mid-transfer, pick up right where it left off:
mtp-sync status          # inspect interrupted/recent jobs
mtp-sync resume          # resume the interrupted job (or pass a JOB_ID)
```

Key features of `mtp-sync`:

- **Automatic batch resume:** every job writes an atomic JSON journal after
  each file. Re-running the same command or running `mtp-sync resume` skips
  already-transferred files and continues with the remaining ones.
- **Byte-offset resume for large pulls:** downloads write to `<file>.mtppart`
  in chunks. If USB drops at 3.5 GB of a 4 GB video, resuming seeks straight to
  3.5 GB via MTP `GetPartialObject` instead of re-downloading from byte 0.
- **True 3-way bidirectional sync (`bisync`):** tracks the last synced
  baseline on both sides (accounting for MTP not preserving `utimens` mtimes)
  so unchanged files aren't re-copied, one-sided edits propagate in either
  direction, and conflicts default to `--conflict both` (keeping both copies
  as `<name>.conflict-<timestamp><ext>` so no data is ever lost).
- **Safe deletion defaults:** deletions are **never** propagated unless you
  explicitly pass `--delete`.
- **Optional SHA-256 verification (`--verify`):** verifies byte-for-byte
  integrity after transfer.
- **macOS clutter excluded automatically:** `.DS_Store`, `._*`, `.Trashes`,
  `.fseventsd`, `*.mtppart`, and `*.mtptmp` are skipped.

## Mac app (`Mount MTP.app`)

`Mount MTP.app` puts a drive icon in your menu bar with:

- Automatic MTP device detection (with a device picker when multiple phones/Kindles are plugged in)
- **Mount**, **Unmount**, **Open in Finder**, and a **Read-only** switch
- **Sync & Batch Transfer…** — a native macOS GUI window for Mac → Device
  (Push), Device → Mac (Pull), and Two-Way Sync (Mac ↔ Device), with folder
  pickers, SHA-256 verification, dry-run preview, conflict policy selector,
  live progress output, and one-click **Resume** for interrupted jobs.
- Clear diagnostics when macFUSE is missing, the file system extension is off,
  Android File Transfer / OpenMTP / Calibre is holding the USB port, or the
  phone is still in Charging-only mode.

Scripts and AI agents can drive it with `open mountmtp://mount`,
`open mountmtp://unmount`, `open mountmtp://sync`, and `open mountmtp://quit`
(`mountkindle://` also still works). Its log is at
`~/Library/Logs/MountMTP.log`.

Build it yourself:

```sh
app/build-app.sh     # writes dist/Mount MTP.app, dist/Mount-MTP-<version>.zip and .dmg
```

**First launch (Gatekeeper).** The app is signed ad hoc, not by an Apple
Developer ID, so if you downloaded it macOS will block it the first time.
Either right-click the app and choose **Open**, then confirm, or go to
**System Settings > Privacy & Security** and click **Open Anyway** after the
first try. You only have to do this once. An app you built yourself isn't
quarantined, so it opens normally. Third-party license texts are inside the
app in `Contents/Resources/Licenses`.

## How it works

- Folder listings are read lazily and cached for 5 seconds.
- Multi-storage devices (e.g. Android phone with Internal shared storage + SD
  card) expose each storage as a top-level folder; single-storage devices
  mount flat at `/`.
- Small files are downloaded to a temp file the first time they're read. For
  big files (over 2 MB), initial peeks use MTP `GetPartialObject` so Finder
  previews don't pull the whole file — and resumed reads starting at a non-zero
  offset stay on `GetPartialObject` so `mtp-sync` can resume multi-GB pulls
  without re-downloading from byte 0.
- New and changed files are uploaded when the file is closed, and the size on
  the device is checked against the local copy. Replacing an existing file
  uploads `name.mtptmp` first, checks it, then deletes the old file and renames
  the new one into place, so a failed upload never loses the old copy.
- macOS clutter (`.DS_Store`, `._*` AppleDouble files, `.Trashes`,
  `.fseventsd`, `.Spotlight-V100`, …) is kept in memory only and never written
  to the device. Extended attributes are accepted and dropped.
- Kindle serial numbers are masked in logs without mangling Android brand or
  model names.
- On unmount, the device is released cleanly (clearing libmtp's
  force-reset-on-close flag when applicable).

## Limitations

- Moving a file between folders uses MTP `MoveObject`. Some Android/MTP
  devices refuse `MoveObject` (or moving across Internal storage and SD card);
  in that case rename returns "cross-device link" (`EXDEV`), which causes
  Finder and `mv` to copy and delete instead.
- Timestamps and permissions can't be changed over MTP (`chmod`/`utimens`
  succeed as no-ops).
- Files written from the Mac are held in a temp file until closed, so a very
  large upload needs that much free space on the Mac.
- Names typed in Finder with accents are stored in macOS's decomposed Unicode
  form.
- One MTP request at a time (libmtp is single-threaded per device).

## Support

If this saves you time (or saves you from paying for a subscription MTP app!)
and you'd like to say thanks, tips are welcome. Always optional.

**Venmo:** [@Antony-Vo](https://venmo.com/u/Antony-Vo) (US)

**PayPal:** [paypal.me/voantony](https://paypal.me/voantony)

**Crypto:**

| Coin | Address |
| --- | --- |
| Bitcoin (BTC) | `bc1pug8q2ceda7f3p30ezptg2mnz4khg9d5v9fd6p454qqs20zdyzw8qnuf8cx` |
| Ethereum (ETH, and tokens on EVM chains) | `0xf9439c4330427E45017A3c4454137474DEbB3E36` |
| Monero (XMR) | `84iCefzmu82Ha9eHPyRpsKPLcuEkBxBRxZm1FSx72T5S1CULgQkabtf9K8Lwxf6NFaLvUoJPqAqvL1EgaSvR7rMbJhKupfr` |

Please double-check the address before you send. Crypto transfers can't be reversed.

## License

MIT. See [LICENSE](LICENSE). This project links dynamically against libmtp
(LGPL-2.1) and macFUSE's libfuse3.
