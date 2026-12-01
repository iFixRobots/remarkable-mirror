# Windows setup

## What you need

- Windows 11 x64
- A reMarkable Paper Pro Move
- Windows **OpenSSH Client** from **Settings > System > Optional features** (if
  missing during setup, Mirror shows an **Open Optional Features…** shortcut)
- A data-capable USB-C cable

## Install Mirror

Download `ReMarkableMirror-Windows-x64-portable.exe` from the
[latest release](https://github.com/iFixRobots/remarkable-mirror/releases/latest)
and open it. The portable app includes the tablet setup files it needs.

## Already set up?

Do not reset the tablet again.

1. Connect the awake, unlocked tablet directly over USB-C.
2. Open Mirror and click **Skip to Connect** ("Developer Mode already
   enabled?"), then click **Start Setup**.
3. Mirror checks the saved key and installed tablet files.
4. Choose **Connect USB-C** or **Connect Wi-Fi**.

## New setup

Mirror guides setup in three short steps inside the app:

1. **Back up your tablet first.** Turn on **Settings > Storage > USB web
   interface**, connect the cable, and click **Back Up Tablet** (you can
   **Cancel Backup** or **Skip Backup**, or click **Skip to Connect** if
   Developer Mode is already enabled).
2. **Enable Developer Mode & USB interface.** Follow reMarkable's
   [Developer Mode guide](https://developer.remarkable.com/documentation/developer-mode)
   (this factory-resets the tablet). After the reset, sign in again, reconnect
   Wi-Fi, skip any offered update, unlock the tablet once, and turn **Settings >
   Storage > USB web interface** back on.
3. **Connect USB-C and pair.** Connect the unlocked tablet directly to the PC
   over USB-C and click **Start Setup**.
4. Enter the Developer Mode password shown under **Settings > General > Help >
   About > Copyrights and Licenses** (you can reveal characters with the eye
   button) and choose **Authorize & Install**.
5. When setup finishes, choose **Connect USB-C** or **Connect Wi-Fi**. Use
   **Connection > Restore Backup…** with USB-C and **USB web interface** on to
   put backed-up `.rmdoc` documents back.

Mirror uses the password for that authorization attempt and does not save it.

## Connect over Wi-Fi

Put the PC and tablet on the same network, open the tablet's Wi-Fi details, and
copy its IPv4 address into Mirror. Mirror connects only when you choose
**Connect Wi-Fi**.

## If something goes wrong

Keep the tablet awake and unlocked, reconnect it directly over USB-C, and use
the action Mirror shows. After a tablet software update, that may be **Repair
Tablet Setup**.

See [Troubleshooting](TROUBLESHOOTING.md), [supported tablet software](PLATFORM_SUPPORT.md),
and [what Mirror changes](TABLET_CHANGES.md) for the details.
