# Archivist

### [⬇️ Download Archivist](https://github.com/House-of-Helios/archivist/releases/latest/download/Archivist.dmg)

macOS 14 Sonoma or later · Apple silicon and Intel · free · [what's new](https://github.com/House-of-Helios/archivist/releases/latest)

Back up any drive, or any folders, to any other drive. Archivist copies each kind of drive the way it moves best, keeps every Mac file detail, never leaves a half-copied file (each file is written whole under a temporary name, then renamed, and a file that changed while it was read is copied again), and keeps what you change or delete in a dated `_📚archive` folder beside the backup. It compares by size and modification date; a read-back checksum pass is on the list.

Free and open source (GPL-3.0), by House of Helios. macOS 14 Sonoma or later, Apple silicon and Intel.

## Install

1. **[Download Archivist.dmg](https://github.com/House-of-Helios/archivist/releases/latest/download/Archivist.dmg)**.
   (The green "Code → Download ZIP" button gives you the source code, not the app.)
2. Open the DMG and drag **Archivist** onto **Applications**.
3. Open Archivist from Applications.

### "Archivist can't be opened"
House of Helios doesn't pay Apple for a developer account, so macOS doesn't know the maker. The first time only:

1. Open Archivist. macOS says it can't check it; click **Done**.
2. Within the hour, open **System Settings → Privacy & Security**, scroll down to **Security**, and click **Open Anyway** next to Archivist.
3. Enter your Mac's password and confirm with **Open**. From then on it opens like any other app.

Archivist comes only from this repository's [Releases](https://github.com/House-of-Helios/archivist/releases). A copy from anywhere else is not ours.

## Using it

- **Sources:** drop folders or a whole drive on the left, or press **+**.
- **Destination:** drop the folder where the backup should live on the right.
- **Start backup.** The bar along the bottom shows each source and the time left.
- **⚙️ Settings:** name and picture, a schedule (hourly, daily, weekly, or whenever the destination is connected), and how long to keep earlier versions.
- **Closing the window** keeps Archivist running in the menu bar 🗃️, so schedules still run. Settings → **When the window closes** → **Quit** turns this off; **Open at login** starts it with your Mac.
- **Schedules wait on battery** and in Low Power Mode, and start once the Mac is plugged in. **Run on battery** under a backup's schedule lets it go anyway. A Mac that sleeps runs a missed backup when it wakes.

## Permissions

| macOS asks for | Why |
|---|---|
| **Full Disk Access** (you turn it on) | To back up a whole drive or your home folder. Folders you drop in work without it. |
| **Files and folders on a network volume** | To read or write a folder shared by another Mac. |
| **Removable volumes** | To read or write an external drive. |
| **Login item** (only if you tick Open at login) | To start Archivist when you log in. |

All of them live in **System Settings → Privacy & Security** (login items: **General → Login Items**). Settings → **Permissions** inside Archivist opens the right page.

## Privacy

Archivist reaches the internet for one thing: checking this repository's releases for an update, when the window opens and then every 15 minutes while it is open (`github.com`, plain HTTPS). No accounts, no analytics, no telemetry. Your files never leave your drives.

## Where its things live

- **Your backups:** in the destination folder you chose. Earlier versions of changed and deleted files are in `_📚archive/<date>/` beside them.
- **Its settings and records:** `~/Library/Application Support/Archivist/` (your backup list, each drive's speed history) and its preferences (`com.houseofhelios.archivist`).
- **Its log:** `~/Library/Logs/Archivist/archivist.log`.

## Remove it

1. Quit Archivist (🗃️ in the menu bar → **Quit Archivist**).
2. If **Open at login** was on, turn it off first in Settings, or remove Archivist in **System Settings → General → Login Items**.
3. Drag **Archivist** from Applications to the Trash.
4. To remove its records too, delete `~/Library/Application Support/Archivist/`, `~/Library/Logs/Archivist/` and `~/Library/Preferences/com.houseofhelios.archivist.plist`.

Your backups stay where they are.

## Folders on another Mac

Archivist can back up from, or to, a folder shared by another Mac. Connect to it in Finder first (**Go → Connect to Server**), then drop it in like any other folder.

**On the Mac that shares the folder:**
1. **System Settings → General → Sharing → File Sharing:** on, with the folder in the list.
2. **System Settings → Network → Firewall:** if it is on, open **Options…**, turn off **Block all incoming connections** and **Enable stealth mode**, and set **File Sharing** to **Allow incoming connections**.

**On the Mac running Archivist:** the first time it reads a shared folder, macOS asks whether Archivist may use files on a network volume. Click **Allow**. If the question was missed, the window says **Waiting for your OK**; the answer lives in **System Settings → Privacy & Security → Files & Folders → Archivist → Network Volumes**.

Pulling (Archivist runs on the Mac that keeps the backup and reads the other Mac's folder) is much faster than pushing for folders with many small files: in our test, 19 s against about 2½ minutes for 5,200 files over Wi-Fi. Big files go at the network's speed either way.

## Updates

Archivist checks this repository's releases when its window opens and every 15 minutes while it is open. When a newer version is out, a green **Update** button appears at the top; it downloads, checks the release's signature and fingerprint, and restarts into the new version.

## Build from source

```
brew install xcodegen
xcodegen generate
xcodebuild -project Archivist.xcodeproj -scheme Archivist -configuration Release build
```

The copy engine is a Swift package in `ArchivistCore/` (`swift test` there runs its tests).
