# macOS setup

## What you need

- An Apple-silicon Mac running macOS 14 or newer
- A reMarkable Paper Pro Move
- A data-capable USB-C cable

## Install Mirror

1. Download the macOS `.dmg` from the
   [latest release](https://github.com/iFixRobots/remarkable-mirror/releases/latest).
2. Open the DMG and drag **reMarkable Mirror** to **Applications**.
3. Open Mirror. macOS blocks the first launch because the app is not
   notarized: click **Done** (not Move to Trash), open **System Settings >
   Privacy & Security**, scroll to the bottom, click **Open Anyway** next to
   reMarkable Mirror, then confirm **Open Anyway** in the prompt.

## Already set up?

Do not reset the tablet again.

1. Connect the awake, unlocked tablet directly over USB-C.
2. Open Mirror, click **Skip to Connect** ("Developer Mode already enabled?"),
   and click **Start Setup**.
3. Mirror checks the saved key and installed tablet files.
4. Choose **Connect USB-C** or **Connect Wi-Fi**.

## New setup

Open Mirror and follow its 3-step walkthrough (or click **Skip to Connect** if
Developer Mode is already enabled on the tablet):

1. **Back up your tablet first.** Turn on **Settings > Storage > USB web
   interface**, connect the cable, and click **Back Up Tablet** (you can
   **Cancel Backup** or **Skip Backup**). Mirror saves every document as
   `.rmdoc` under `~/Documents/reMarkable Backup/`.
2. **Enable Developer Mode & USB interface.** Turn on
   [Developer Mode](https://developer.remarkable.com/documentation/developer-mode)
   (this factory-resets the tablet). After the reset, sign in again, reconnect
   Wi-Fi, skip any software update it offers, unlock the tablet once, and turn
   **Settings > Storage > USB web interface** back on.
3. **Connect USB-C and pair.** Connect the tablet directly to the Mac over
   USB-C, keep it awake and unlocked, and click **Start Setup**.
4. Enter the Developer Mode password from **Settings > General > Help > About >
   Copyrights and Licenses** (using the show/hide button if needed) and choose
   **Authorize & Install**. When macOS asks to allow Mirror to find devices on
   the local network, click **Allow** — or click **Open Privacy Settings** on
   the setup card if it was denied earlier.
5. Choose **Connect USB-C** or **Connect Wi-Fi**.

Setup runs entirely over the cable. Wi-Fi is optional and only needed when
you later choose **Connect Wi-Fi**. Setup is tested on reMarkable software
`3.27.1.0`, `3.28.0.164`, and `3.28.0.166`; other versions are not blocked.

Mirror uses the password for that authorization attempt and does not save it.

To put backed-up documents back on the tablet after setup, use **Connection >
Restore Backup…** with the cable connected and the USB web interface on. The
tablet places restored documents in its home screen.

## Connect over Wi-Fi

Put the Mac and tablet on the same network, open the tablet's Wi-Fi details,
and copy its IPv4 address into Mirror. Mirror connects only when you choose
**Connect Wi-Fi**.

## If something goes wrong

Keep the tablet awake and unlocked, reconnect it directly over USB-C, and use
the action Mirror shows. After a tablet software update, that may be **Repair
Tablet Setup**.

See [macOS troubleshooting](TROUBLESHOOTING.md), [supported tablet software](../PLATFORM_SUPPORT.md),
and [what Mirror changes](../TABLET_CHANGES.md) for the details.
