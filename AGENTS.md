# Installing mtp-mount: instructions for AI coding agents

You're helping a person mount their Android phone, tablet, Kindle, or other
MTP device as a native Finder drive on their Mac, with optional resumable
batch transfers and two-way folder sync. Follow these steps in order. Some
steps can only be done by the human. Stop and ask them, and wait for them to
confirm before you continue.

## What this is

A 100% Free and Open Source (MIT) macFUSE file system (`mtpfs`) and CLI/GUI
toolkit (`mtp-mount`, `mtp-unmount`, `mtp-sync`, `Mount MTP.app`) that shows
any USB-connected Android or MTP device as `/Volumes/<DeviceName>` in Finder.
It talks MTP with `libmtp` and runs on macFUSE 5's FSKit backend (no kernel
extensions). It's **read-write by default, and deletes on the device are
permanent** (there's no Trash on MTP devices).

## Rules for you, the agent

- **Never change System Settings, privacy (TCC) settings or security settings**,
  and never install system or kernel extensions. Those steps belong to the human.
- **Never tell the human to enable kernel extensions or lower security in
  Recovery Mode.** It isn't needed: this tool uses macFUSE's FSKit backend.
- **Don't use sudo.** `install.sh` doesn't need it.
- **Don't write, rename or delete anything on the user's device** except inside
  a scratch folder you create for testing (for example
  `/Volumes/<Device>/Download/_mount_test` or
  `/Volumes/Kindle/documents/_mount_test`), and remove that folder afterwards.
  Never touch existing photos, books, `/DCIM`, `/koreader`, `/system`, or files
  at the root. Use `mtp-mount --ro` when you only need to read.
- **Don't reset, unplug or "fix" the USB connection.** If the device is busy,
  stop and tell the human (usually Android File Transfer Agent, OpenMTP, or
  Calibre needs to be quit).
- Output masks Kindle serial numbers. Keep it that way when you report logs.

## Steps

1. **Check the Mac.** Run `sw_vers -productVersion` and `uname -m`. You need
   macOS 15.4 or later on `arm64`. Check for Homebrew with `command -v brew`.
   If it's missing, ask the human to install it from https://brew.sh.

2. **macFUSE (human step).** If `/Library/Filesystems/macfuse.fs` doesn't
   exist, ask the human to download macFUSE 5.x from https://macfuse.github.io/,
   run the installer and approve it when macOS asks. Don't install macFUSE for
   them.

3. **Get the code and run the installer.**
   ```sh
   git clone https://github.com/voantony/kindle-mtp-mount.git
   cd kindle-mtp-mount
   ./install.sh                  # or: ./install.sh --prefix /some/writable/bin
   ```
   It's safe to run more than once. It installs `libmtp` with Homebrew if
   needed, checks for macFUSE 5+, builds `mtpfs`, runs the C and Python unit
   tests, installs `mtp-mount`, `mtp-unmount`, `mtp-sync`, `mtpfs` (and
   `kindle-mount`/`kindle-unmount` aliases) to `~/.local/bin`, and does a dry
   check. If it says `~/.local/bin` isn't on PATH, tell the human the line to
   add to `~/.zshrc`, or call the tools by their full path.

4. **Turn on the file system extension (human step, once).** Ask the human to
   open **System Settings > General > Login Items & Extensions > File System
   Extensions** and switch on **macFUSE**. Don't do this for them. Don't rely
   on `pluginkit` to confirm it: it may not show the module as enabled even
   when it works. The mount in step 6 is the real test.

5. **Prepare the device and quit conflicting apps (human step).** Android File
   Transfer (including its background `Android File Transfer Agent`), OpenMTP,
   and Calibre all grab MTP devices. Only one program can hold a device at a
   time. Ask the human to quit them, plug in the Android phone or Kindle with
   a USB data cable, unlock it, and (on Android) tap the USB notification and
   select **File Transfer / MTP**.

6. **Verify, read-only first.**
   ```sh
   mtp-mount --list
   mtp-mount --ro
   ls /Volumes/                  # find the mounted device folder
   mtp-unmount
   ```
   If `mtp-mount` prints "File system extension not enabled", step 4 isn't
   done yet. If it says the device is busy, go back to step 5. If it says "no
   storage accessible", ask the human to unlock the phone and switch USB mode
   to **File Transfer / MTP**.

7. **Optional write test, in a scratch folder only.**
   ```sh
   mtp-mount
   T="/Volumes/<Device>/Download/_mount_test"   # or documents/_mount_test on Kindle
   mkdir "$T" && echo hello > "$T/hello.txt" && cat "$T/hello.txt"
   mv "$T/hello.txt" "$T/renamed.txt" && rm "$T/renamed.txt" && rmdir "$T"
   mtp-unmount
   ```

8. **Hand over.** Tell the human:
   - `mtp-mount` mounts read-write and `mtp-mount --ro` read-only (`mtp-mount --list` shows connected devices).
   - The drive appears at `/Volumes/<Device>` and in Finder's sidebar under Locations, with an eject button.
   - `mtp-sync push|pull|bisync|resume|status` handles resumable batch transfers and two-way folder syncs across USB drops.
   - Deletes on MTP devices are permanent.
   - Eject it in Finder or run `mtp-unmount` before using other MTP apps.
   - The log is at `~/Library/Logs/mtp-mount.log`.

## Mac app (optional)

If the human wants the menu-bar + Transfer & Sync GUI app, build it with
`app/build-app.sh`. This needs Xcode or the command line tools, and it writes
`dist/Mount MTP.app`. Copy the app to `/Applications` only if the human agrees.
You can drive it with `open mountmtp://mount`, `open mountmtp://unmount`,
`open mountmtp://sync`, and `open mountmtp://quit`, and its log is
`~/Library/Logs/MountMTP.log`. The same rules apply: don't touch System
Settings, and the human does the file system extension step.

## Uninstall

```sh
mtp-unmount 2>/dev/null; rm -f ~/.local/bin/mtp-mount ~/.local/bin/mtp-unmount ~/.local/bin/mtp-sync ~/.local/bin/mtpfs ~/.local/bin/kindle-mount ~/.local/bin/kindle-unmount ~/.local/bin/kindle-mtpfs
```
(Leave macFUSE and libmtp alone unless the human asks you to remove them.)
