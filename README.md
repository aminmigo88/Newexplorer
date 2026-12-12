# NewExplorer

A two-pane file explorer for iPhone. Browse two places at once and copy or move files between them: NewExplorer's own folder, On My iPhone, iCloud Drive, folders from the Files app, the Photos library and shared folders on Windows PCs. Archives open like folders, files open in a built-in viewer, DXF drawings open in a drawing viewer, STL, OBJ, 3MF, STEP, IGES and OpenSCAD (`.scad`) models open in a 3D view, and a storage review finds duplicate files and empty folders.

**Version 1.0.54 (build 54)** · iPhone with iOS 18 or later · SwiftUI

> [!IMPORTANT]
> The app's bundle ID must be exactly the App ID in your signing profile. If it isn't, the app installs but can't use the files and folders you pick in Files. See [Signing and the bundle ID](#signing-and-the-bundle-id).

## Features

### Two panes or tabs

- Two independent panes, each with its own location, folder, search, sort order and selection. They stack in portrait and sit side by side in landscape.
- **Tab mode**: the button next to the ⚙︎ gear shows one pane over the whole screen, with a Chrome-style tab for each pane at the bottom, labelled with its address. Both panes stay loaded, so each tab keeps its folder and scroll position. Tap the button again to see both panes. The app remembers the mode.
- On first launch both panes show **App files**. While it's empty, a pane lists the places it can open.

### Address bar and location menu

- Each pane shows its full address, for example `On My iPhone/Downloads/Documents`, `MSI/shared` or `Photos/Others`. Tap any part to go back to it. ↑ opens the parent folder.
- The bordered icon before the address opens the location menu:
  - At the top: **On My iPhone**, **iCloud Drive**, **Open Photos**, **Connect to Windows**, **Connect to SFTP / SSH**, **Connect to WebDAV / Companion** and **Connect via USB Cable**.
  - Below a divider: **App files**, **Reopen** *(the pane's last Files folder)*, **Open a folder in this pane** and **Browse Files locations**.
  - Then your saved Windows shares, saved SFTP servers and saved WebDAV / Companion servers.

### Locations

| Location | What it shows |
|---|---|
| App files | NewExplorer's own Documents folder. It also appears in the Files app under On My iPhone › NewExplorer. |
| On My iPhone, iCloud Drive | One list: the items at the top level plus the app folders you added. |
| Files folder | Any folder opened with **Open a folder in this pane**, from any provider the Files app shows. |
| Selected files | Single files chosen with **Browse Files locations**, for this session. |
| Photos | The photo library in folders: All, Pictures, Videos, Screenshots, Others and your albums. |
| Windows share | A shared folder on a PC, Mac or NAS drive, over SMB. |
| SFTP server | A remote SSH/SFTP server browsed directly inside either pane (Password or SSH private key auth, Keychain saved servers, strict TOFU SHA-256 host-key verification before sending credentials). |
| WebDAV / Companion | Any standard RFC 4918 WebDAV server (Nextcloud, Synology, Caddy, Apache, rclone) or the portable zero-dependency Rust Windows `newexplorer-companion.exe` with auto-detected 4-stream parallel transfers, instant server-side search, folder measurement and server-side SHA-256. |
| Wired USB-C (`USB Cable Mode`) | Bidirectional USB-C transfer with Windows via Apple `usbmuxd` — browse/search/save iPhone Photos (by real albums) & Files from a zero-CLI Windows desktop companion, AND browse your Windows shared folder inside NewExplorer on iPhone over USB with Wi-Fi off. |
| Archive | A ZIP, 7z (including password-protected), RAR, TAR, TGZ or ISO file opened read-only like a folder. |

What you can do in each:

| Location | Copy from | Paste into | Cut (move) | Delete | New folder, Rename | Search subfolders | Thumbnails |
|---|:-:|:-:|:-:|:-:|:-:|:-:|:-:|
| App files, Files folder | ✅ | ✅ | ✅ | ✅ | ✅ | ✅ | ✅ |
| On My iPhone, iCloud Drive | ✅ | ✅ ¹ | ✅ | ✅ ² | ✅ ¹ | ✅ | ✅ |
| Selected files | ✅ | ❌ | ❌ | ❌ | ❌ | ❌ | ✅ |
| Photos | ✅ | ✅ ³ | ❌ | ✅ ⁴ | ❌ | ❌ | ✅ |
| Windows share | ✅ | ✅ | ✅ | ✅ | ✅ | ✅ | ❌ |
| SFTP server | ✅ | ✅ | ✅ | ✅ | ✅ | ✅ | ❌ |
| WebDAV / Companion | ✅ | ✅ | ✅ | ✅ | ✅ | ✅ | ✅ ⁶ |
| Archive | ✅ ⁵ | ❌ | ❌ | ❌ | ❌ | ✅ | ❌ |

1. Paste and New folder act on the top level. Inside an added app folder, the pane works like a Files folder.
2. Deletes the items stored at the top level. Added app folders are only removed from the list.
3. Images and videos only. Pasting into an album folder also adds them to that album.
4. iOS asks you to confirm. With iCloud Photos on, they're deleted on your other devices too.
5. Copy then Paste unpacks only the selected items.
6. NewExplorer Companion folders only: the PC makes the thumbnails. Other WebDAV servers show file icons.

### On My iPhone and iCloud Drive

- Choose **On My iPhone** or **iCloud Drive** in a pane's location menu. The first time, tap **Open the top of On My iPhone** (or iCloud Drive) and press **Open** at the top level in Files.
- iOS gives an app only the items stored directly at that top level. Each app's folder (in iCloud Drive, for example Pages) is a separate grant, so tap **Add app folders** and tick the ones you want, several at a time when the picker allows.
- Both panes share the list, and it stays after a relaunch. If iOS supplies only the name `Documents`, NewExplorer offers an optional friendly display name with a small contents preview. Long-press an added folder for **Rename in list** or **Remove from list**. The larger rename sheet changes only the saved shortcut name, not the folder or its permissions.
- iCloud files that aren't downloaded show a cloud icon and download when you open or copy them.

### Files folders and single files

- **Open a folder in this pane**: pick any folder in Files and confirm it with Open or Done. The pane browses it and can paste, rename and delete there. **Reopen** *(name)* in the location menu brings it back later.
- **Browse Files locations** shows the Files app's own listing, which helps when a provider returns an empty folder, and lets you choose single files to preview or copy. They appear as **Selected files**.
- Each provider decides what it returns. For example, picking the On My iPhone root as a folder doesn't include other apps' folders, which is why On My iPhone and iCloud Drive have their own combined lists.

### Photos

- Allow full or selected access the first time you open Photos. To change a selected-access choice later, use **Open Settings** in the empty Photos pane, or the Settings app.
- Photos opens to folders: **All**, **Pictures**, **Videos**, **Screenshots**, **Others**, then one folder per album with its Photos name.
  - **Pictures** holds camera shots: photos with a location, Live, HDR, Portrait, Panorama or burst photos, or photos in the camera's HEIC or RAW format.
  - **Others** holds every other image, such as saved or downloaded ones.
  - iOS doesn't tell apps which app saved an image, so Pictures and Others are a best guess. Neither includes screenshots.
- A folder loads 150 items at a time. **Show more photos** at the bottom adds the next 150 and keeps your place.
- The date order comes from Photos, so it's right for the whole folder. Sorting by Name or Kind, and searching, load the whole folder first.
- Copy and Send give one file as Photos shows it: the edited version when there is one, and the still image of a Live Photo. iCloud may need to download the original first.

### Windows shares

- **Connect to Windows** asks for the computer name or IP address, the shared folder name, a Windows username and its password. **Show shared folders** lists the computer's shares so you can pick one.
- If the computer doesn't answer within 5 seconds, you get an error instead of a long wait. **Cancel** works at any time, even while connecting.
- **Find devices** looks on the same Wi-Fi for computers that accept file sharing on port 445, and for Macs and NAS drives that announce it (Bonjour). It shows the PC's name when the PC gives it. A PC whose firewall blocks file sharing doesn't appear.
- Use the password of the Windows account that has access to the share. A Windows Hello PIN only signs you in on the PC and doesn't work here.
- Addresses show the PC's name, from Find devices or asked from a PC you connect to by IP address. The IP address appears only in Find devices.
- **Remember this share** adds the share to the location menus and the Windows sheet, and keeps its password in this iPhone's Keychain (this device only). Swipe left on a saved share to forget it and its password.
- Files on a share open in the viewer after downloading, and you can swipe through them.

### Viewer and Info

- Tap a file, photo or video to open it. Photos fit the screen and zoom with two fingers or a double tap. Videos play in the system player, plain-text, config, code and G-code files open in a built-in text viewer with Find, and other files open in Quick Look.
- G-code of any size opens in the G-code preview. For a file over 10 MB the preview covers the whole print and the **Code** tab shows its first 2 MB.
- For editable local text, config, G-code or HTML/SVG files up to 10 MB, tap the pencil button in the viewer (or long-press the row and choose **Edit text**) to edit and save atomically while preserving encoding and line endings.
- Swipe left or right for the next or previous file in the list, in the order shown. In the 3D view, use the ‹ › buttons instead.
- Swipe in from the left edge of the screen to go back to the folder, the same as **Close**.
- **Send to** *(the other pane's address)* copies the item there in one tap, the same as Copy and Paste. **Share** opens the share sheet.
- **ⓘ Info** shows the name, kind, size, dates, where the item is, and **SHA-256** and **MD5** checksums (calculated automatically up to 64 MB and on demand for larger files).
  - Photos add dimensions, camera, lens, focal length, aperture, shutter speed, ISO, date taken and location.
  - Videos add duration, resolution and frame rate.
  - For a folder (long-press, then **Info**), it shows the total size and how many files and folders it holds.

### DXF drawings

- Tap a `.dxf` file anywhere: on the iPhone, in a Files folder, on a Windows share or inside an archive. It opens in NewExplorer's drawing viewer, fitted to the screen.
- Pinch or double-tap to zoom, and drag to move around. Lines stay thin at every zoom, while dashes, text and pictures grow with the drawing. When it isn't zoomed, swipe to the next file as usual.
- The main drawing shows its size underneath, such as "120 × 80 mm", in the units the file names ("units" when it names none).
- The **2D | 3D** switch at the top right turns the main drawing around in 3D, with the same moves as [3D models](#3d-models). Layouts show in 2D.
- The sheet button at the top left switches between the main drawing (**Model**) and each layout. A layout's windows show the main drawing at their own scale, without the layers frozen in that window.
- Colors are the file's. The background is white in light mode and black in dark mode, and white lines in the drawing (color 7) show black on white.
- Pictures in a drawing are looked for by file name in the drawing's folder. When one isn't there, a frame with its name shows instead.
- DXF files in the lists show a small picture of the drawing, up to 20 MB per file.

| In the DXF | Shown |
|---|---|
| Lines, polylines (including curved segments and widths), circles, arcs, ellipses, splines, points, leaders | ✅ |
| Blocks, including arrays, attributes, dimensions and tables | ✅ |
| Text and multi-line text: plain text in the system font, with symbols such as Ø, ° and ± | ✅ |
| Hatches | ✅ solid and gradient ones filled, patterned ones as outlines |
| Layer and object colors, line types (dashes and dots) and line weights | ✅ hidden and frozen layers left out |
| Layouts with rectangular windows | ✅ |
| Meshes, polyface meshes and 3D faces | ✅ as outlines in 2D, as surfaces in 3D |
| Pictures | ⚠️ only when the picture file is in the same folder |
| Binary DXF files | ✅ |
| Line types with text or symbols inside them (like "GAS" lines) | ⚠️ drawn as solid lines |
| 3D drawings | ✅ turned around with the 2D \| 3D switch; in 3D, lines are thin and solid, and only the first 2,000 fills and 1,000 texts show |
| 3D solids, multileaders, DWG files | ❌ |

### 3D models

- Tap a `.stl`, `.obj`, `.3mf`, `.step`/`.stp`, `.iges`/`.igs` or `.scad` file anywhere: on the iPhone, in a Files folder, on a Windows share or inside an archive. It opens in NewExplorer's 3D view, fitted to the screen and seen from the front, a little from above.
- A 3MF file with the slicer's own picture (Bambu Studio, OrcaSlicer, PrusaSlicer) uses that picture as its thumbnail, however big the file is. A sliced Bambu file (`.gcode.3mf`) opens in the G-code preview instead of the 3D view, with a **Plate** menu when it has more than one plate.
- One finger turns the model, two fingers move it, pinch zooms, and double-tap fits it back.
- One finger turns the model, so swiping to the next file is off in the 3D view. The ‹ and › buttons at the sides go to the previous and next file.
- Files up to 500 MB (STEP and IGES up to 200 MB) and 6 million triangles open. A STEP or IGES model that needs more triangles is shown coarser.
- STEP and IGES models are read and meshed with [Open CASCADE Technology](https://github.com/Open-Cascade-SAS/OCCT) 7.9.3. A big one takes a while to open.
- **OpenSCAD (`.scad`)**: renders 3D previews, Customizer slider updates and `.stl` exports interactively with [Manifold](https://github.com/elalish/manifold) + [Clipper2](https://github.com/AngusJohnson/Clipper2), and builds analytical ISO-10303-21 B-Rep CAD solids on demand via Open CASCADE 7.9.3 when exporting **`.step`** or **`.stp`**. Includes a **3D | Code** switch, in-place code editing (**Edit text**), interactive **Parameters** (OpenSCAD Customizer sliders, toggles, choices and vectors with optional **Save Parameter Values to `.scad` File**), **Inspect** (assembly tree, X/Y/Z dimensions and two-point surface measurement), and **Export** to **`.step`**, **`.stp`** and binary **`.stl`** — both inside the viewer and from a local file's long-press **Export 3D model** menu.

| File | Shown |
|---|---|
| STL, binary and text | ✅ in light gray-blue |
| 3MF, including objects made of parts in other files (as slicers save them) | ✅ |
| 3MF colors | ⚠️ the colors stored in the model; filament colors a slicer keeps in its own settings aren't used, so those parts show in light gray-blue |
| OBJ | ✅ with its materials and textures when their files are in the same folder |
| STEP/STP and IGES/IGS solids and surfaces | ✅ STEP keeps original surface colors and assembly tree; curved faces are made of small flat triangles |
| IGES wireframes and loose curves | ✅ as lines |
| OpenSCAD (`.scad`) | ✅ fast Manifold 3D CSG preview, 2D extrusions/offsets, `hull()`, `text()`, colors, `include`/`use`, Customizer parameters, and export to `.step`, `.stp`, and `.stl` |

### Copy, Cut, Paste and Send

- Tap ✓ at the top of a pane to show the selection circles, tick items, then tap **Copy** or **Cut**. In the other pane, tap **Paste here**. Tap ✓ again to hide the circles and clear the ticks. The ⋯ menu also has **Select visible items** and **Clear selection**.
- **Cut** moves the items. Inside one storage area, it only renames: for example inside On My iPhone, or inside one shared folder on a PC, even when the two panes opened that share separately. Elsewhere it copies and then deletes the original. Photos, archives and selected files can only be copied.
- A folder can't be moved into itself or one of its own folders, and can't be replaced by an item that's inside it.
- Copies go straight into the destination under a hidden `.NX-` name and get their real name when complete. On the same drive, files are cloned instantly; elsewhere they're copied in 4 MB chunks.
- When a name is taken, choose **Replace**, **Keep both** (adds a number) or **Skip**, the same for all remaining items, or **Stop**. Replace keeps the old item as a hidden backup until the new one has its name, so a dropped connection doesn't lose it.
- If a paste fails, or you cancel or stop it, the clipboard keeps only the items that weren't finished, and **Paste here** carries on from there.
- Copies, moves, pastes and **Send to** keep running after you leave NewExplorer. On iOS 26 and later the system shows their progress with a Stop button, which cancels like **Cancel**; swiping NewExplorer away in the app switcher stops them.
- The bar under the panes shows MB, percent, rolling effective transfer speed and estimated time remaining when the byte total is known. It has **Cancel** and suppresses the ETA during a conflict, stall or unknown-size operation. You can keep browsing while it runs. Only panes that show a changed folder reload, and they keep their scroll position.
- Long-press an item for **Send to** *(the other pane's address)*, **Share**, **Info**, **Rename**, **Delete…**, **Extract here** and **Create ZIP**. Send isn't offered when the other pane shows Photos, iCloud Drive, Selected files, an archive or the item's own folder.

### SMB speed test

- Connect to a writable Windows share in either pane, open the pane's ⋯ menu and select **SMB speed test…**. Choose 16, 32, 64 or 128 MiB and start.
- The benchmark uploads and downloads random data through the existing SMB connection, verifies the round-trip SHA-256 and deletes its own temporary file. Cancel is available; if cleanup is interrupted, reopen the same shared folder with the same account to reconcile the journal.
- Results report each direction in MB/s and Mbps. This measures effective SMB throughput, including storage/cache and protocol overhead, not raw Wi-Fi or internet speed. Compare with a separate LAN benchmark under the same conditions.

### WebDAV & Fast Companion

- **Connect to WebDAV / Companion** works with any standard RFC 4918 WebDAV server (Nextcloud, Synology, Caddy, Apache, rclone) over HTTP on your local network or HTTPS with strict trust-on-first-use (TOFU) SHA-256 certificate pinning for self-signed LAN certificates. Supports **Companion Token**, **Username & Password** (HTTP Basic), or **No Authentication**, with Keychain saved servers and Bonjour LAN discovery (`_newexplorer._tcp`, `_webdav._tcp`, `_webdavs._tcp`).
- For maximum LAN transfer speed to a Windows PC without SMB overhead, run the portable zero-dependency Rust companion binary (`newexplorer-companion.exe`, about 1 MB zipped, no runtime or DLLs needed):

  ```powershell
  .\newexplorer-companion.exe --root D:\Shared
  ```

  (Or drag-and-drop a folder onto `newexplorer-companion.exe`.) It prints the LAN URL and a random pairing token.
- **Over Wi-Fi the Companion speaks HTTPS only** (1.0.49 and later). Its LAN URL starts with `https://`, and its dashboard and console show the certificate's SHA-256 fingerprint. The first time NewExplorer connects it shows the same fingerprint: check that the two match, then trust it. Typing the old `http://` address also works: NewExplorer moves to `https://` by itself. The certificate is made once and kept next to the Companion's settings, so the fingerprint stays the same. USB and `127.0.0.1` stay on plain HTTP because they never leave the PC. When NewExplorer connects, it automatically detects `X-NewExplorer-Companion: 1` (`GET /_nx/v1/caps`) and unlocks 4-stream parallel byte-range downloads, 4-stream parallel chunked uploads with SHA-256 commit verification, fast JSON directory listings, instant server-side subfolder search, server-side folder measurement, and server-side SHA-256 checksums in **ⓘ Info**.
- In a NewExplorer Companion folder on a Windows PC, photos, videos and PDFs show the thumbnails Windows makes for them.
- Switch between **Auto (Companion Fast)** and **Standard WebDAV** in **⚙︎ → WebDAV mode** or inside **⋯ → WebDAV speed test…** to benchmark both modes side by side against the raw TCP LAN peer (`py -3 Scripts/lan_peer.py`).

### Wired USB-C Mode (Both Directions, Zero-CLI on Windows)

- **No CMD/PowerShell needed:** From 1.0.50, run `NewExplorer-Companion-Setup.exe` once; it installs NewExplorer Companion with its native Windows window and everything it needs. It runs quietly in the Windows System Tray (with a one-click **Start automatically with Windows** toggle). Older versions are a single `newexplorer-companion.exe` with a WebView2 window. USB needs Apple's standard USB driver (**Apple Devices** from the Microsoft Store, or **iTunes**).
- **Direction 1 — Browse iPhone Photos & Files from Windows over USB:** Plug in a USB-C cable, tap the USB Cable icon in NewExplorer (or **Location menu → Connect via USB Cable**), and enter the 6-digit pairing PIN in the Windows companion. Browse Photos by real albums (**All**, **Pictures**, **Videos**, **Screenshots**, **Others** and custom albums) with thumbnails, search, video playback, optional **HEIC → JPEG** conversion, direct **Save to PC Folder**, and streaming **Download ZIP** — plus browse, search, upload, rename and delete inside **App files**, **On My iPhone**, **iCloud Drive**, and open **Pane A / B** folders (or mount via WebDAV at `http://127.0.0.1:8089/iphone/dav/`).
- **Direction 2 — Browse Windows PC from NewExplorer on iPhone over USB (Wi-Fi off):** Choose your shared Windows folder inside the desktop companion's visual folder picker (persisted across reboots). In NewExplorer's **USB Cable Mode** sheet, tap **Open `<PC>` in Pane A / B** to browse and transfer files at full USB-C speed using the 4-stream parallel Fast Companion engine with Wi-Fi turned off.
- **Security:** NewExplorer's USB server binds strictly to `127.0.0.1` (unreachable from Wi-Fi), requires explicit **USB Cable Mode** + the 6-digit pairing PIN, and keeps the screen awake automatically while active.
- **PIN:** the PIN only travels in request headers, never in links. After 10 different wrong PINs the iPhone makes a new PIN and says so in **USB Cable Mode**. WebDAV apps on the PC sign in at `http://127.0.0.1:8089/iphone/dav/` with any user name and the PIN as password (Windows Explorer refuses that over plain HTTP unless its WebClient setting allows it).
- **Dashboard:** the local dashboard only answers its own page, so other websites can't use it. **Share over Wi-Fi** turns the Wi-Fi side of the Companion off and on; USB keeps working either way.
- **Without the cable (1.0.50 and later):** turn on **Let my PC browse over Wi-Fi** in **USB Cable Mode** and pick the PC. From 1.0.51 the switch is always shown, and if no PC is saved yet, **Scan QR code on PC** adds it from the QR code on the Companion's Home page. The iPhone keeps a few encrypted connections open to that PC's Companion, and the PC uses them in place of the cable. From 1.0.52 the switch works on its own: it doesn't start the USB part of USB Cable Mode, and the screen stays awake while it is on. From 1.0.53 the switch is off each time the app starts, and opening USB Cable Mode starts nothing until you pick USB or Wi-Fi. The PIN is still needed, and nothing on the iPhone listens on Wi-Fi. Keep NewExplorer open on the iPhone.
- **This PC (1.0.54 and later):** the Companion's **This PC** page browses the whole PC: every drive, plus Desktop, Documents, Downloads, Pictures, Music, Videos and your user folder. It shows two panes side by side or one pane at a time with a tab for each (**Two panes** | **Tabs**). Each pane has Back, Up, a clickable address, **Type a folder's address**, search (tick **Subfolders** for the first 500 matches below), and a ⋯ menu with **Paste here**, **New folder**, **Select all**, **Refresh**, **Show hidden files** and **Sort by** Name, Date modified, Size or Kind (pick the current order again to reverse it). Right-click items for **Open**, **Extract here** (ZIP), **Copy**, **Cut**, **Rename**, **Create ZIP**, **Send to iPhone** (to the folder open on the iPhone Files page), **Info** (with SHA-256 and MD5, automatic up to 64 MB) and **Delete** (to the Recycle Bin, asks first). Ctrl+C, Ctrl+X, Ctrl+V, F2, Delete, Enter, Backspace and F5 work in the list. Copies show size, percent, speed and time left with **Cancel**; a taken name asks **Replace**, **Keep both** or **Skip**. Double-click opens a file in its usual Windows app. Each pane reopens its folder after a restart. The iPhone still sees only the shared folder.
- **Updating the Companion:** the IPA carries the matching Windows Companion. When the PC's Companion is older, **USB Cable Mode** offers **Update PC Companion** over the cable; the PC checks the file (SHA-256, 64-bit Windows program, version, never older) before it swaps itself and restarts. A Companion older than 1.0.41 has to be replaced by hand once.

### Archives

- Tap a ZIP, RAR, TAR, TGZ (.tar.gz) or ISO file to browse it like a folder without extracting it. Files inside open in the viewer, and Copy then Paste unpacks only the selected items. Archives are read-only.
- In App files, a Files folder or at the top of On My iPhone or iCloud Drive, long-press an archive for **Extract here**, or a file or folder for **Create ZIP**. If the name is taken, a number is added.
- **Compress selected items…** in the ⋯ menu puts all ticked items into one ZIP that you name.
- Long-press a local 7z file to extract it. For a password-protected 7z or ZIP, choose **Extract with password…**. RAR encryption, multipart RAR and RAR creation remain unsupported.

### Search

- **Search this location** filters the loaded list as you type.
- Tick **Subfolders** to also search every folder below. This works in App files, Files folders, On My iPhone and iCloud Drive (with their added app folders), Windows shares and archives, and shows the first 500 matches.
- Results show the folder they're in. Tap one to open it, long-press for Send, Share, Info or **Show in folder**, or tick results for Copy and Cut.

### Saving files from other apps

- In another app's share sheet, choose NewExplorer (Open in or Copy to). Choose **Preview now** (or **Browse archive** for a single ZIP, RAR, TAR, TGZ or ISO) to inspect the file immediately without saving a copy first, or save to **App files** or an open pane location that accepts it. Photos takes only images and videos.
- iOS's temporary Inbox copy is removed afterwards.

### Reopening where you were

- After a relaunch, each pane reopens in the exact folder it showed. This covers App files, its Files folder, On My iPhone and iCloud Drive with their app folders, Photos folders (when access was already given) and remembered Windows shares.
- Selected files last only until the app closes.
- Each pane also remembers its sort order, and the app remembers Tab mode and the open tab.

### Lists, sorting and tools

- Each row shows a thumbnail or a type icon, the name, and below it the date and time and the size. Photos show the date and time taken.
- Photos, videos and PDFs on this iPhone get a Quick Look thumbnail, DXF drawings a small picture of the drawing, and Photos items show their own picture. Other files show an icon for their type.
- The ⋯ pane menu has:
  - **Refresh** and **Show hidden files**
  - **Sort by** Name, Date, Size or Kind. Pick the current order again to reverse it.
  - **Select visible items** and **Clear selection**
  - **Compress selected items…**, **New folder**, **New text file** and **Delete selected…** (asks first)
  - **Find duplicates and empty folders**
- Folders stay on top, and each pane keeps its own order. Photos keeps its own order: newest first by default, and no Size.
- Long-press an item to edit text, rename or delete it.
- The ⚙︎ menu shows the version and has **Clear temporary transfer files**.

### Storage review

- **Find duplicates and empty folders** works in **On My iPhone** and **iCloud Drive** roots (scanning their top-level items plus added app folders while skipping undownloaded iCloud stubs) as well as **App files** and **Files folders**. It lists files with identical contents (same size and SHA-256), the space their extra copies take, the top 25 **Largest files**, and **Empty folders**.
- Tick multiple duplicate copies, large files or empty folders (or use **Select extra copies** to keep one preferred copy per duplicate group automatically), tap any file name to preview it in the viewer, then tap **Delete selected…** to remove them all in a single confirmed pass.

## Permissions

| Permission | Used for |
|---|---|
| Photos | Browsing and copying photos and videos, with full or selected access |
| Add to Photos | Saving pasted images and videos into Photos |
| Local Network | Finding computers and drives on your Wi-Fi, and connecting to a share |
| Files | Each folder or file you open in the Files picker is its own grant |

## Signing and the bundle ID

The IPA built here is unsigned. Sign it with your own certificate and provisioning profile, for example with a signing service such as KravaSigner, an on-device signer or Xcode. The signer must also sign the embedded `AMSMB2.framework`.

### The bundle ID must match your profile's App ID

The source code uses the placeholder bundle ID `com.example.newexplorer`. A provisioning profile is made for one App ID, for example `com.yourname.newexplorer`. If the IPA's bundle ID differs from that App ID, the signed app still installs and opens, but iOS doesn't hand it the files and folders you pick in Files:

- In the Files picker, **Open** does nothing. iOS can't resolve the picked item for the app (error 257, no permission) and drops the pick.
- Folders you opened in Files don't reopen after a relaunch.

This is the problem we hit while building NewExplorer. Picks from Files failed on the iPhone until the bundle ID was set to exactly the App ID of the signing profile (version 0.3.0).

To find your App ID: it's the App ID (bundle ID) of your provisioning profile. Signing services usually show it with the certificate. In a `.mobileprovision` file, it's the `application-identifier` value after the team ID and the first dot.

### How to get a working app

| Way | What to do | When it works |
|---|---|---|
| 1. Build with your App ID (recommended) | GitHub: add the repository secret `BUNDLE_ID` (steps below). Xcode: generate the project with your App ID, see [Xcode](#xcode). | Always |
| 2. Let the signer change it | When signing, set the app's bundle ID to exactly the profile's App ID: same spelling, no extra suffix. | If your signer can change the bundle ID |
| 3. Use a wildcard profile | A profile whose App ID ends in `*`, such as `com.yourname.*`, accepts any bundle ID that fits the pattern. | If you have a wildcard profile |

To add the `BUNDLE_ID` secret on GitHub:

1. Open your repository on github.com, then **Settings** › **Secrets and variables** › **Actions**.
2. Tap **New repository secret**.
3. Name: `BUNDLE_ID`. Secret: your App ID, such as `com.yourname.newexplorer`.
4. Tap **Add secret**. The next build on `main` uses it.

Without the secret, the build shows the warning "The BUNDLE_ID secret is not set" and the IPA keeps the placeholder. The secret doesn't appear in the code or in the build logs. The IPA itself always contains its bundle ID.

Keep the same bundle ID for every update. iOS treats a different bundle ID as a different app: it installs next to the old one, and the old one keeps its App files, added folders and saved shares.

## Building

### GitHub Actions

The workflow in `.github/workflows/simulator.yml` runs on every push and pull request:

1. It prepares the patched SMB client (`Scripts/prepare_amsmb2.sh`), the SFTP client (`Scripts/prepare_citadel.sh`), the Manifold + Clipper2 CSG engine (`Scripts/prepare_manifold.sh`), the pure-Rust SMB2/3 client (`Scripts/build_rust_smb.sh`, cached across runs), and Open CASCADE 7.9.3 (`Scripts/build_occt.sh`, cached across runs).
2. It builds the app for an iPhone simulator and runs the unit and UI tests.
3. On `main`, it builds an unsigned arm64 Release app with your `BUNDLE_ID`. It checks the version, bundle ID, arm64 code, the embedded AMSMB2 framework and the permission texts, then packages the IPA.
4. It uploads the artifacts **NewExplorer-v1.0.49-unsigned** (the IPA, with the Windows Companion inside, and `SHA256.txt`) and **newexplorer-companion-v1.0.49-windows-x86_64** (the portable standalone Windows `newexplorer-companion.exe` and `SHA256.txt`). Open the run under **Actions** and download them from **Artifacts** while signed in to GitHub.

In a fork, add the `BUNDLE_ID` secret first. GitHub also keeps workflows off in a new fork until you turn them on in its **Actions** tab.

### Xcode

You need a Mac with Xcode 16.3 or later, Rust 1.90 or later (`rustup`), and an iPhone with iOS 18 or later. The workflow runs on GitHub's macOS 15 runner, which currently has Xcode 16.4.

1. Clone the repository and run `bash Scripts/prepare_amsmb2.sh`, `bash Scripts/prepare_citadel.sh`, `bash Scripts/prepare_manifold.sh` and `bash Scripts/build_rust_smb.sh` to prepare the pinned AMSMB2 client, SFTP client, Manifold + Clipper2 CSG sources, and pure-Rust `smb2` static library (`Vendor/rust-smb`).
2. Install CMake (`brew install cmake`). In Terminal, in the repository folder, run `bash Scripts/build_occt.sh` once. It downloads Open CASCADE 7.9.3 and builds it for iPhone and simulator into `Vendor/occt`, which takes about an hour.
3. In the same folder, run this with your App ID:

   ```sh
   BUNDLE_ID=com.yourname.newexplorer python3 Scripts/generate_project.py
   ```

   It rewrites `Newexplorer.xcodeproj` with that bundle ID. Without `BUNDLE_ID`, it uses the placeholder.
4. Open `Newexplorer.xcodeproj`, choose the **Newexplorer** scheme and your iPhone, pick your team under **Signing & Capabilities**, and run.

Notes:

- `Scripts/generate_project.py` generates the Xcode project, so make lasting project changes there. Running it again overwrites `project.pbxproj`.
- The version and build numbers are set in `Scripts/generate_project.py` and checked by `Scripts/package_ipa.py`.
- Xcode resolves these Swift packages:
  - AMSMB2 4.0.3 (patched with credit-aware pipelining, Apple CommonCrypto AES-CMAC/CCM batching and diagnostic tracing via `Scripts/prepare_amsmb2.sh`) for Windows shares (LGPL-2.1)
  - ZIPFoundation 0.9.20 for making ZIPs (MIT)
  - LibArchive 0.1.6 for reading archives (BSD)
  - PLzmaSDK 1.6.2 for 7z extraction (MIT and LZMA SDK)
  - Citadel 0.12.1 for SSH and SFTP (MIT)
- `smb2` 0.43.4 (`vdavid/smb2`, MIT OR Apache-2.0) provides the optional pure-Rust **Rust (smb2)** SMB2/3 engine (`RustSMB/`, built by `Scripts/build_rust_smb.sh` and statically linked into the app).
- `Companion/` builds `newexplorer-companion` (zero external crate dependencies) for Windows, macOS and Linux using `cargo build --release --manifest-path Companion/Cargo.toml`.
- Manifold 3.0.1 (Apache-2.0) and Clipper2 1.5.2 (Boost-1.0) evaluate interactive OpenSCAD 3D CSG previews, 2D offsets and STL exports (`Scripts/prepare_manifold.sh`).
- Open CASCADE Technology 7.9.3 reads STEP and IGES files and exports OpenSCAD B-Rep `.step`/`.stp` CAD solids (LGPL-2.1 with the Open CASCADE exception). `Scripts/build_occt.sh` builds it and the app links it in.

  Their licenses are in `App/ThirdPartyNotices.txt`, which ships inside the app.

## Tests

- **Unit tests** cover:
  - copying, streaming and cancelling, name conflicts, moves and unique names
  - folder Info, SHA-256 and MD5 checksums, ZIPs, archive browsing and extraction
  - plain-text, config and G-code viewing, creating and atomic editing
  - the On My iPhone and iCloud Drive lists and their deletes, and picked files
  - sorting, the Send rule, Photos folders and export names, and Info formatting
  - saved shares, NetBIOS names and the Wi-Fi scan
  - share paths, case-only renames, SMB engine settings, mock SMB transfer/benchmark/recovery flows and two connections to the same share
  - WebDAV URL normalization, RFC 4918 multistatus XML parsing, saved WebDAV servers, settings/reports, and live loopback Fast Companion + Standard WebDAV parallel/streaming transfers, conflict/cancel preservation, case-only rename, search, measure, server-side SHA-256 and bidirectional benchmarks
  - Wired USB-C bridge: PIN authentication, streaming uploads/Range downloads, overwrite conflict preservation, path jailing, WebDAV-over-USB, Apple `usbmuxd` framing & plist parsing, direct Save-to-PC, streaming Store-ZIP, and live 4-stream parallel Reverse USB Tunnel transfers
  - DXF drawings: text and binary files, blocks, layers, line types, curves, hatches, text codes, pictures, layouts and the size
  - 3D models: binary and text STL, 3MF parts, moves and colors, OBJ files, and DXF drawings in 3D
  - STEP, IGES and OpenSCAD: STEP/IGES reading, parametric `.scad` B-Rep evaluation, Customizer overrides, and `.step`/`.stp`/`.stl` round-trip export
  - subfolder search, reopening the exact folder, receiving files, file icons and interactive storage review
  - the transfer queue: every queued copy reports exactly once (removed, stopped by iOS or finished), in queue order, and temporary-file cleanup waits for the queue; the viewer's left-edge back swipe
- **UI tests** cover:
  - empty panes, the Windows connection form and the Photos permission request
  - picking folders and files in Files, and relaunching
  - Photos folders, the viewer (swipe, Info, Send, swipe back from the left edge), Cut, long-press Info and archives
- Folder picking, navigation after selection and reopening a folder are blocking tests. The native single-file picker and Photos end-to-end tests also run. Their simulator results are reported separately and can be checked on the iPhone.

## Limits and known issues

- Keep the app open during large transfers, because iOS can pause it in the background.
- Reopen the affected Windows folder using the same host, share and account to recover a build 17 transfer. Earlier builds created unnamed `.NX-` backups without a record of their destination. Those are left alone.
- Deleting is permanent outside Photos, so check the location and the ticked items first.
- iOS gives each app folder in On My iPhone and iCloud Drive as its own grant, so add each one once.
- Find devices doesn't find a PC whose firewall blocks file sharing. Type its name or IP address instead.
- Drag and drop between panes (build 43) still needs a check on an iPhone; in build 40 an earlier version broke taps, long presses and the Files picker in the simulator tests.
- Undo after Delete covers deletes and renames only, not moves.
- In 3D, lines are thin and solid: dashes and line widths show only in 2D, and a DXF drawing shows only its first 2,000 fills and 1,000 texts. DXF 3D solids, multileaders and DWG files can't be shown, and IGES colors aren't used.

## Version history

### 1.0.54 (build 54) — development candidate

- Windows Companion: new **This PC** page that browses every drive of the PC in two panes or tabs, with copy, cut, paste, rename, delete to the Recycle Bin, new folder, ZIP and extract, search with Subfolders, Info with checksums, Send to iPhone, and each pane reopening where you left it. This is the first of the steps that bring NewExplorer's features to the PC.

### 1.0.53 (build 53) — development candidate

- The USB Cable Mode button shows a plug until the PC is connected, then a cable for USB or Wi-Fi for Wi-Fi. The icon at the top of USB Cable Mode does the same.
- Opening USB Cable Mode starts nothing: USB starts with **Start USB Cable Mode**, Wi-Fi with **Let my PC browse over Wi-Fi**. That switch is off each time the app starts.
- The USB Cable Mode screen is now called **PC Connection**, since it covers USB and Wi-Fi. The Companion's hints on the PC use the new name.

### 1.0.52 (build 52) — development candidate

- USB Cable Mode: **Let my PC browse over Wi-Fi** no longer starts the USB part. The USB part starts only with **Start USB Cable Mode**, and the top line says whether the PC is connected over USB or Wi-Fi. The pairing PIN shows for Wi-Fi too.
- Faster Wi-Fi: the iPhone keeps 8 connections ready for the PC, the PC waits a moment for a free one instead of failing, and the Companion's Photos page tries a missing thumbnail again.
- Thumbnails for the PC use the preview already saved on the iPhone, so browsing doesn't download photos from iCloud.
- The iPhone screen stays awake while the Wi-Fi switch is on (with **Keep screen awake during transfers**).
- Windows: **Your iPhone is browsing this PC** stays steady while NewExplorer shows the PC and goes away about 40 seconds after it stops. When the iPhone browses the PC but the Wi-Fi switch is off, Home says to turn it on.
- After scanning the PC's QR code, NewExplorer asks whether the PC may also see the iPhone's photos and files.
- Wi-Fi icon in the PC transfer bar and on the USB Cable Mode button when only Wi-Fi is on.

### 1.0.51 (build 51) — development candidate

- Pair by QR code: the Companion's Home page shows a QR code with the PC's address, pairing token and certificate fingerprint. In NewExplorer, **Connect to WebDAV / Companion → Scan QR code from PC** (or **Scan QR code on PC** in USB Cable Mode) adds the PC with nothing to type and no certificate question.
- The pairing token is accepted in any case, with or without dashes, and the token field shows what you type.
- USB Cable Mode: **Let my PC browse over Wi-Fi** is always shown (under **Without the cable**), and turning it on starts what it needs.
- Windows: Home shows **Your iPhone is browsing this PC** while NewExplorer browses the PC over Wi-Fi.
- Send: with several files ticked, **Send** in the long-press menu sends them all, and the bottom bar has a **Send** button.

### 1.0.50 (build 50) — development candidate

- Windows: NewExplorer Companion has a native Windows window (WinUI 3, Mica, light and dark), in place of the web page. Home shows the iPhone and the PIN entry, then **Photos**, **iPhone Files** and **Settings**; transfers run in a queue at the bottom of the window.
- Windows: one installer, `NewExplorer-Companion-Setup.exe`, with everything included (no WebView2 or .NET to install). It adds a Start menu entry and an uninstaller, and can start NewExplorer Companion with Windows. It installs for the current user only, so it needs no administrator rights. The file isn't signed yet, so Windows SmartScreen may warn the first time.
- **Let my PC browse over Wi-Fi** (USB Cable Mode): the PC can browse the iPhone without the cable. The iPhone connects to NewExplorer Companion over HTTPS, only to the certificate saved when the PC was added, and the PC still needs the PIN. Nothing on the iPhone listens on Wi-Fi. NewExplorer has to stay open on the iPhone.

### 1.0.49 (build 49) — development candidate

- Measure: picks stay on the model until you tap off the model. A point, an edge length or a circle diameter stays lit; for a centre-to-centre or face-to-face result both picks stay. Tapping the model again starts a new measurement. Holding a finger still on the model picks once when you lift it.
- Measure: the camera button in the measure bar shares a picture of the model with the marks and the result written along the bottom.
- Companion: Wi-Fi connections use HTTPS with a pinned certificate (see [WebDAV & Fast Companion](#webdav--fast-companion)). A PC saved over `http://` now stops with a certificate message: add it once more with **Connect to WebDAV / Companion**, trust the fingerprint, and the old `http://` entry is replaced by the `https://` one. The Companion also refuses new connections past 64 at once.
- Faster SFTP downloads and uploads (several requests in flight), safer Photos export, one shared Keychain store for SMB, SFTP and WebDAV passwords (saved passwords are kept), and faster edge picking in Measure.

### 1.0.48 (build 48) — development candidate

- Measure: Face, Circle and Edge read the model's triangles again. The 3D view draws models without an index list, and the measuring tool read none, so Circle and Edge failed on every tap and Face used only the spot under the finger.
- Edge and Circle pick the edge line nearest your finger on screen, within about a fingertip (22 points), on the model or just beside it. Edges hidden behind the model are skipped.
- While your finger rests on the model in Edge or Circle, the edge it would pick lights up in yellow before you lift.
- A tap that finds no edge says how far away the nearest edge was.

### 1.0.47 (build 47) — development candidate

- The X/Y/Z globe turns the model freely in any direction, like a trackball, and no longer stops when you drag over the top or bottom.
- The dark outline is half as thick, and the sharp-edge lines are a lighter grey.
- In grid view the small file-type badge sits inside the picture's corner, so it is no longer cut off. The globe's bottom lines up with the tool bar's bottom, and the Measure and Section panels sit higher to clear it.
- Circle: tapping a round edge or the flat face next to it now follows the edge all the way round and gives the diameter and centre. Tapping the round wall works as before.
- Edge: snaps to the nearest edge within a fingertip's reach, curved or straight, and lights up the whole edge. A full round edge also shows its diameter.

### 1.0.46 (build 46) — development candidate

- 3D models: no more soft corner shadows, which left patches of different shade on flat faces. Sharp edges get thin dark lines, the model gets a dark outline whether or not its edge is sharp, and faces farther away are a little darker. A small disc on a bigger plate now stands out seen from the top.
- Changing tabs slides the pages with a springy bounce and a light haptic tap.
- Switching between tabs and two panes moves and resizes the panes in one layout, with the same bounce and haptic.
- The X/Y/Z globe is 1.5 times bigger (108 points) and sits in from the screen edge; the tool bar moves left to make room.

### 1.0.45 (build 45) — development candidate

- Switching between two panes and tabs is animated: pane A grows to fill the screen while pane B slides away, and back. Changing tabs slides the pages left or right with a spring.
- 3D models are shaded by a main light, a softer second light and soft shadows in corners, so faces turned different ways look different. The lights turn with the camera.
- The X/Y/Z globe is now a see-through ball: drag it to turn the model, or tap an axis to look along it.
- Circle finds the triangle actually under your tap and uses only the round wall, so fillets and long STL triangles no longer give "That spot isn't round".
- Face lights up the whole flat face, takes its direction from the whole face, and counts faces within 1° as parallel.
- New Edge mode: tap two edges. Parallel edges give the distance between them; other edges give the closest distance and the angle, with ΔX, ΔY and ΔZ.

### 1.0.44 (build 44) — development candidate

- 3D viewer: the Inspect menu is now a tool bar at the bottom (Measure, Section, Views, Parts, Hide and Show).
- Measure has three modes: Point, Face (the gap between two parallel faces, or the angle between them) and Circle (the diameter of a hole or round edge, and the distance between two centres). Results show ΔX, ΔY and ΔZ.
- An X/Y/Z globe at the bottom right turns with the model; tap an axis and the view glides to it. Camera presets glide too.
- Pull down to close now works for videos, documents and text, not only photos. Pages that scroll close only when pulled down from the top.
- In grid view, files open out of their thumbnail and shrink back into it when closed (needs iOS 18, now the minimum). List view keeps the fade, because the zoom broke the long-press menu on list rows.

### 1.0.43 (build 43) — development candidate

- Photo and file viewer: pull a photo down to close it, tap to hide or show the bars, and the back swipe now follows your finger and springs back if you let go early. Send from the viewer copies the file it already loaded.
- File lists: swipe a row to Send, Delete or see Info, pull down to refresh, and long-press for a preview. Delete waits 5 seconds with an Undo bar; Rename can be undone too.
- New: grid view per pane, Recent files, drag files from one pane to the other, and a Shortcuts action that opens a favorite folder.
- Live Activity: a running copy or move shows on the Lock Screen and in the Dynamic Island (iOS 18 to 25; iOS 26 shows its own progress there).
- Smoother animations that follow Reduce Motion, larger thumbnails, and one surface style for the transfer and progress bars.
- Windows Companion: the NewExplorer icon on the .exe, the tray and the window; Cancel on a PC upload shows as cancelled, not as an error.

### 1.0.42 (build 42) — development candidate

- Native Windows WebView2 companion with compact teal workspace; the tray keeps the service running when the window is hidden.
- Queue additional transfers while browsing, close previews during transfers and defer incoming-file cleanup until queued work finishes.
- Save to PC and PC uploads report receiver-measured progress on Windows and iPhone, sharing an explicit FIFO and cancellation controls. iPhone-initiated Fast Companion transfers mirror their meter to Windows over USB or LAN.
- Transfer cancellation diagnostics distinguish user requests from system expiration; display speed in MB/s.
- Swipe in from the left edge of a file or photo to go back to its folder; swipes elsewhere still move between files.

### 1.0.41 (build 41)

- The Companion's browser dashboard only answers its own page (host name and session cookie checked), and **Share over Wi-Fi** really turns the Wi-Fi side off; USB keeps working.
- USB PIN: only in headers, never in links; the dashboard keeps it on the PC side; 10 different wrong PINs make a new PIN. WebDAV apps sign in with the PIN as password and get links under `/iphone/dav/`.
- One name, **NewExplorer**, everywhere you see it; committed Python cache files removed.
- Copies, moves, pastes and **Send to** keep running after you leave the app (iOS 26 continued processing, with the system's progress and Stop button).
- NewExplorer Companion folders show Windows thumbnails for photos, videos and PDFs.
- Bambu Studio, OrcaSlicer and PrusaSlicer 3MF pictures as thumbnails at any size; `.gcode.3mf` opens in the G-code preview with a plate menu; G-code over 10 MB opens with the whole print in the preview.
- The IPA carries the Windows Companion 1.0.41, and **USB Cable Mode** can update an older Companion (1.0.41 or later) over the cable.

### 1.0.40 (build 40)

Seaglass adds a frosted toolbar and transfer strip around the iPhone’s dual-pane workspace. Silverline groups the Windows companion’s existing destinations in a silver sidebar on wide displays. Both follow system appearance with a charcoal and champagne dark palette. The iPhone uses opaque control surfaces when Reduce Transparency is enabled.

### 1.0.39 (build 39)

- **Multi-GB (>2 GB) USB & Companion transfer reliability**:
  - **Constant-memory POSIX chunked streaming on iOS**: replaced Objective-C `FileHandle` chunk reads in parallel Companion uploads and streaming WebDAV downloads with pure-POSIX file descriptors (`Darwin.open`/`Darwin.read`/`Darwin.write`), pre-read worker slot throttling, and `URLSession.uploadTask(with:from:)` inside `autoreleasepool` — capping peak upload memory at ~16 MiB instead of accumulating ~2 GB of autoreleased buffers on 3+ GB files.
  - **Automatic idempotent per-chunk retries**: parallel Companion uploads and `Range` downloads now automatically retry transient socket drops, timeouts, HTTP `408`/`5xx` errors, and truncated byte ranges (up to 4 attempts with backoff) without double-counting transfer progress, with 10-minute timeouts for multi-GB SHA-256 commit verification.
  - **Windows Companion single-handle uploads & clean keep-alive rotation (`1.0.39`)**: keeps a single open staged `File` handle per active upload session (eliminating hundreds of Windows handle open/close and antivirus scan cycles per multi-GB file while closing cleanly before commit/abort rename), periodically rotates HTTP/1.1 keep-alive connections every `32` requests / `128 MiB`, uses clean TCP half-close (`SHUT_WR`) across the USB reverse tunnel splice, and debounces USB health pings during heavy transfers.

### 1.0.38 (build 38)

- **Bidirectional Wired USB-C Mode & Zero-CLI Windows Companion**:
  - **Zero-CLI Windows Companion (`newexplorer-companion.exe` `1.0.38`, zero external dependencies)**: double-clicking launches quietly in the Windows System Tray (no CMD/PowerShell window, single-instance safe), opens an offline local browser dashboard (`http://127.0.0.1:8089`), persists settings in `%APPDATA%\NewExplorer\config.json`, includes a visual Windows drive/folder picker, and offers a one-click **Start automatically with Windows** toggle (`HKCU\...\Run`, no admin needed).
  - **Direction 1 — Browse iPhone Photos & Files from Windows over USB-C**: native pure-Rust `usbmuxd` client connects over a regular USB-C cable to NewExplorer's loopback-only server (`127.0.0.1:27889`, protected by a 6-digit pairing PIN). Browse Photos by real albums (**All**, **Pictures**, **Videos**, **Screenshots**, **Others**, and custom albums) with thumbnails, search, video scrubbing (`Range`), optional **HEIC → JPEG** conversion, direct **Save to PC Folder**, and streaming **Download ZIP**; browse, search, drag-and-drop upload, rename and delete inside **App files**, **On My iPhone**, **iCloud Drive**, and open **Pane A / B** folders, plus standard WebDAV at `http://127.0.0.1:8089/iphone/dav/`.
  - **Direction 2 — Browse Windows PC inside NewExplorer on iPhone over USB-C**: 6-stream pooled Reverse USB Tunnel (`127.0.0.1:27890`) delivers your PC's shared folder directly into Pane A or Pane B in one tap from **USB Cable Mode**, running the full 4-stream parallel Fast Companion engine over USB-C with Wi-Fi off.

### 0.20.37 (build 37)

- **Hybrid WebDAV & Portable Fast Companion (Milestone 3 / Option C)**:
  - Adds first-class **WebDAV / Companion** browsing in either pane (`Location.webdav`) supporting standard RFC 4918 WebDAV servers (`OPTIONS`, `PROPFIND`, `GET`/`HEAD` with byte ranges, atomic staged `PUT`+`MOVE`, `MKCOL`, `DELETE`, `MOVE`, `COPY`), HTTP on local LAN (`NSAllowsLocalNetworking`), HTTPS with strict trust-on-first-use (TOFU) SHA-256 certificate pinning for self-signed LAN certificates, Bearer Token / HTTP Basic / Anonymous auth, Keychain saved servers, Bonjour discovery (`_newexplorer._tcp`, `_webdav._tcp`, `_webdavs._tcp`), remote text file edit-and-save-back, and **WebDAV speed test…** with **Copy report** and **Raw LAN comparison**.
  - Adds automatic capability detection (`X-NewExplorer-Companion: 1` + `GET /_nx/v1/caps`) unlocking 4-stream parallel byte-range downloads (`Darwin.pwrite`), 4-stream parallel chunked uploads with SHA-256 commit verification & abort cleanup, fast JSON directory listings, instant server-side subfolder search, server-side folder measurement, and server-side SHA-256 in **ⓘ Info**, with a **WebDAV mode** selector (**Auto (Companion Fast)** / **Standard WebDAV**) in **⚙︎** and the speed test sheet.
  - Ships the standalone, zero-dependency Rust Companion (`Companion/` → `newexplorer-companion.exe`, ~500 KB, built and tested in CI for Windows x86_64, macOS, and Linux) with strict root path jailing, mandatory auth by default (auto-generated random token or Basic), Windows-safe parallel upload handles, and atomic case-preserving renames.

### 0.19.36 (build 36)

- **Pure-Rust SMB2/3 Engine (`Rust (smb2)`, Milestone 2 / Option B)**:
  - Integrates the pure-Rust `vdavid/smb2` (`0.43.4`, MIT OR Apache-2.0, zero C dependencies) SMB2/3 client as a selectable **SMB engine** (**Rust (smb2)**) alongside **Pipelined (Fast)** (default) and **Legacy (8 MiB)** across **⚙︎**, **Connect to Windows**, and **SMB speed test**.
  - Supports SMB 2.0.2–3.1.1, AES-CMAC/GMAC/HMAC signing, SMB3 encryption, LZ4 compression, adaptive sliding-window pipelined reads and writes, dedicated background transfer sessions, read-size comparison, and detailed per-transfer session & timing diagnostics.
  - Adds live engine switching (`SwitchableSMBBackend`) with lazy per-engine share connection so you can switch between **Pipelined (Fast)**, **Rust (smb2)**, and **Legacy (8 MiB)** on an already-open Windows share and benchmark all three back-to-back without reconnecting.
  - Statically linked into the app binary (`libnx_smb_rust.a`), requiring no extra framework bundle for signing.

### 0.18.35 (build 35)

- **Dual-Pane & Archive Power**:
  - **Compare & Sync two panes** (`⋯ → Compare with other pane…`): highlights files only in left, only in right, newer in either pane (2 s timestamp tolerance), or differing in size, with one-tap sync of missing & newer files or selective row sync in either direction.
  - **Batch Rename** (`⋯ → Batch rename selected…`): live preview of Find & Replace (with optional extension inclusion), prefix/suffix, letter case, sequential numbering, conflict & Windows-name validation, and two-phase collision-free renaming (supporting swap cycles and shifts safely).
  - **Browse `.7z` archives like folders**: tap local `.7z` archives (including password-protected `.7z` files, with interactive password prompting) to browse and selectively unpack files without extracting the whole archive.
  - **Full-text content search (grep)**: toggle the search-inside-files icon in the pane search bar to search inside local text, config, Markdown, G-code and source files (skipping binaries) with matching line numbers and snippets.
- **Code/Text Editor & Non-Blocking Operations**:
  - **Upgraded Text & Code Editor**: adds a **Find & Replace** bar (case-sensitive toggle, match counter, Next/Previous, Replace & Replace All), **Line numbers** gutter + **Go to line**, code symbol keyboard accessory bar, syntax highlighting (OpenSCAD, G-code, JSON, CFG/YAML/INI, Markdown, source code) across both viewer and editor, and direct **Edit & save back** for text files on SFTP servers.
  - **Non-blocking background operations**: Archive Extract, Create ZIP / Compress, Duplicate & Empty Folder Scan, and OpenSCAD Export now run in a cancellable bottom bar with `ScreenWakeLock` so both panes stay browsable.
- **CAD, 3D Printing & DXF Power**:
  - **3D Inspector, Camera Presets & Section-Cut Plane**: X/Y/Z dimensions and two-point surface measurement now work on STL, 3MF, OBJ and OpenSCAD models, alongside orthographic **Camera View** presets (`Iso`, `Top`, `Front`, `Right`, `Left`, `Back`, `Bottom`) and an interactive **Section Cut** plane (`X`/`Y`/`Z` axis + slider).
  - **OpenSCAD Console & Presets**: adds an `echo()` **Console** drawer and standard OpenSCAD Customizer `<model>.json` **Presets** (load, save, delete) inside **Parameters**.
  - **G-code Print Summary & 2D Layer Preview**: `.gcode`/`.gco`/`.nc`/`.cnc` files now open in a dedicated G-code viewer with slicer metadata summary (slicer, print time, filament, layer height, nozzle/bed temperatures, build dimensions), zoomable 2D layer canvas with layer slider/steppers, **Travel** moves toggle, and **Preview | Code** switch.
  - **DXF Layers & 2D Distance Ruler**: adds a **Layers** visibility sheet and a tap-to-measure **2D Ruler** (`L · ΔX · ΔY` in drawing units).
  - **3D Model Thumbnails**: file lists now render isometric shaded thumbnails for `.stl`, `.3mf`, `.obj` and `.scad` files.
- **Networking & Media**:
  - **First-class SFTP Pane**: connect via **Connect to SFTP** in the location menu (Password or Ed25519/RSA/ECDSA SSH private key, Keychain saved servers, strict TOFU SHA-256 host-key verification before sending credentials) and browse, copy, move, rename, delete, search, inspect and edit remote text files directly inside either pane with atomic staged uploads.
  - **Dedicated SMB Transfer Connection**: background SMB transfers open a dedicated session so browsing the same Windows share in either pane stays responsive during large transfers.
  - **HEIC → JPEG for Windows Shares**: optional **⚙︎** toggle converts iPhone Photos `.heic`/`.heif` images to `.jpg` (preserving EXIF/GPS metadata) when copying to Windows shares.

### 0.18.34 (build 34)

- **Preserved folder navigation & scroll position**:
  - Hitting **Back (`‹`)**, **Parent (`↑`)**, or an address-bar breadcrumb now restores your scroll position and highlights the folder or archive you just left instead of jumping back to the top of the list (including across local folders, On My iPhone/iCloud Drive, SMB shares, archives, Photos folders, and cold relaunches).
  - Adds a **Back (`‹`)** button beside **Parent (`↑`)** and **Forward** in the pane `⋯` menu, and remembers loaded photo pages per album.
- **Color-coded file-type icons & thumbnail badges**:
  - Files without previews now show a color-coded rounded icon card with an extension badge (covering Markdown, OpenSCAD, STEP/IGES, STL/3MF/OBJ, DXF, G-code/CNC, archives, PDF, media, spreadsheets/presentations/docs, config/JSON/YAML/CFG, shell scripts, installers/IPA, source code, and generic extensions).
  - Files and Photos items that do have thumbnail previews now show a small bottom-right type badge (e.g., photo vs video play icon, PDF, DXF).
- **Persistent files/folders sorting**:
  - Sort settings persist per folder across launches, panes, and tabs, and stay synced live across panes.
  - Adds a **Folders on top** toggle, **Use as default for all folders** (inherited by newly added tabs and uncustomized folders), and **Reset folder to default** in the **Sort by** menu.
- **Quick wins**:
  - **Keep screen awake during transfers** (on by default, toggle in **⚙︎**): prevents auto-lock while transfers, SMB/LAN speed tests, storage scans, archive extraction/compression, or OpenSCAD exports are running.
  - **Copy report** in **SMB speed test**: copies a paste-ready summary of throughput, engine, SHA-256 verification, request timings, and raw LAN results in one tap.
  - **Paste-to-Verify checksums** in **ⓘ Info**: paste a SHA-256, MD5, or `SHA256.txt` line for instant green/red verification against the computed digests.
  - **Smart "Send to" target picker in Tab Mode**: when 3 or more tabs are open, long-pressing a row offers a **Send to** menu listing every eligible tab instead of sending only to the first tab.

### 0.17.33 (build 33)

- **Formatted Markdown (`.md`) preview**:
  - `.md`, `.markdown`, `.mdown`, `.mkd` and `.mkdn` files now open in a formatted offline Markdown viewer with full GitHub-Flavored Markdown (GFM) support: horizontally scrollable tables (with alignment, escaped pipes, pipes inside inline code and `<br>` breaks), headings with anchor links, fenced and indented code blocks with language badges, nested lists and task checkboxes, blockquotes and GitHub callout alerts, YAML frontmatter cards, inline bold/italic/strikethrough with intraword-underscore preservation, reference and bare links, local relative image embedding, native Light/Dark Mode styling and Find-in-page.
  - Adds a **Preview | Raw** switch in the status bar while keeping the toolbar **Edit** button and atomic text editor (refreshing the formatted view on save).
  - Hardened with JavaScript disabled, strict Content Security Policy and external link routing so untrusted Markdown files cannot run scripts or fetch remote resources.

### 0.17.32 (build 32)

- **SMB, transfer diagnostics & networking fixes**:
  - **Compare SMB read sizes** now runs both the 512 KiB and server-maximum passes through the active SMB engine (including pipelined chunk-size capping and detailed call/request/peak-inflight timings) instead of mixing Pipelined vs Legacy.
  - Hardened pipelined SMB transfers against oversized server I/O counts and zero-credit deadlocks, fixed lock-gap races when invalidating broken sessions, zeroized failed AES-CCM encryptions, and added automatic SMB share reconnection so recovery and refreshes succeed after a dropped pipelined transfer.
  - Fixed `TransferRate` stall-recovery spikes, excluded conflict-prompt wait time and metadata-only moves from average transfer speed, preserved benchmark run errors if cleanup also fails, added a fast 10 s connect timeout to **Test LAN connection** (with corrected `py -3 Scripts/lan_peer.py` hint), improved Find Devices over USB-C Ethernet and first-time Local Network permission prompts, and added SFTP cancellation, relaxed file-type detection, and coordinated iCloud uploads.
- **Files, viewer, iCloud, search, favorites, archives & text editor fixes**:
  - Replaced SwiftUI's smart-quote `TextEditor` with a code-safe `UITextView` (`smartQuotesType = .no`, `smartDashesType = .no`) with debounced stats and POSIX permission/creation-date preservation on save.
  - Fixed symlink path normalization across Storage review, breadcrumbs and subfolder search; extended folder-grant lifetimes through SHA-256 hashing; hardened SMB/local tree copies and ZIP creation against symlinks, `.NX-` staging files, and nested undownloaded iCloud stubs.
  - Protected active viewer, share, OpenSCAD export and Inbox archive temp workspaces from **Clear temporary transfer files**, cleaned up Inbox archive temp folders when closed, deduplicated subfolder search results by canonical path, skipped unreadable SMB subfolders during search/Info, deduplicated Files favorites and saved shares cleanly without overwriting **Reopen**, matched **Delete selected…** to visible filtered items, enabled audio playback with the silent switch on, deduplicated/cancelled viewer downloads, made **ⓘ Info** hashing and Photos export genuinely cancellable, and tightened single-line rename / New folder inputs.
- **OpenSCAD, CAD Inspector, 3D models & DXF fixes**:
  - Eliminated the `SCADEnv` closure retain cycle on every `.scad` evaluation, fixed `for(...)` / `{ ... }` grouping inside `difference()` and `intersection()`, propagated dynamic `$`-variables into `children()`, fixed `-2^2` precedence, `cylinder(h, r, center)`, `linear_extrude` positional args, `$preview = false` on STL export, STL/C++ cancellation, and Customizer continuation/deduplication/negative-slider input/save-conflict recovery.
  - Fixed concave `polyhedron` triangulation, overlapping variable-font glyph rendering (`NonZero` fill rule), Z-translated 2D shapes staying 2D, OCCT thread locking and mirrored 2D face orientation, CAD Inspector isolation/deselection, 3MF XML size limits, zero-overhead sequential 3D index buffers, and DXF `230`-only normals and CR-only line endings.

### 0.17.31 (build 31)

- **Fast pipelined SMB transfers (`Pipelined (Fast)` engine, Milestone 1 / Option A)**:
  - Replaces sequential 8 MiB stop-and-wait SMB reads and writes with credit-aware pipelining (`1 MiB` target chunks, up to 8 concurrent requests in flight / 8 MiB window, overlapped background disk I/O via POSIX `pread`/`pwrite`, and zero-copy scatter-gather SMB3 AES-128-CMAC signing using a reused CommonCrypto `CCCryptorRef` plus reused ECB cryptor for AES-128-CCM).
  - Introduces the `SMBBackend` protocol abstraction and a selectable **SMB engine** (`Pipelined (Fast)` default vs `Legacy (8 MiB)` for direct A/B comparison) in **⚙︎**, **Connect to Windows**, and **SMB speed test**, while keeping Build 29/30's session & timing diagnostics and read-size comparison intact.
  - Preserves `ShareRecovery` staging and cancellation semantics, draining in-flight chunks and closing remote handles cleanly on cancel, and appends average transfer speed to completion banners.

### 0.17.30 (build 30)

- In a Windows share, open the pane menu → **SMB speed test**, select **32 MiB**, enable **Compare SMB read sizes** and start. One upload stages a random file. Four downloads reuse it with two request sizes in balanced order. Compare elapsed seconds and the largest completed read in **Request timings**. The cap is 512 KiB or the negotiated maximum, whichever is smaller. The ordinary speed test and file copies continue to use the negotiated maximum.
- Each download has an independent SHA-256 check outside the timed interval. Read times include file opening, local writes and close. The server may serve cached data. One outstanding read per pass isolates the effect of request size.

### 0.17.29 (build 29)
- Ordinary file and folder Rename now uses a sheet. Both rename editors give the text room above and below its baseline and wrap long names.
- SMB speed test reports transfer call counts, session settings, local stream time, SMB call time and final flush. Request counts describe application calls. Wire-level limits may reduce a request.
- To compare raw TCP throughput on the same LAN, run `py -3 Scripts/lan_peer.py` on the Windows share host, then select **Test LAN connection** in the SMB speed test. The peer listens on TCP 49729 until Ctrl+C. It transfers memory buffers and accepts no file paths. Repeat at 32 and 128 MiB and compare whole-run speeds in each direction.

### 0.17.28 (build 28)

- Live effective transfer rate and rolling countdown for known-size copy/move operations; conflict, stall and finalization states.
- Bidirectional SMB benchmark using the same upload/download implementation, random temporary payload, SHA-256 verification and durable cleanup journal.
- Improved app-folder name lookup, optional aliases for unidentified Documents folders, larger rename sheet with contents preview and independent saved shortcut identities.

### 0.16.27 (build 27)

OpenSCAD previews accept grouped arithmetic in polygon coordinates and allow larger finite coordinate calculations. Loop and geometry limits still apply, and cancellation interrupts expression evaluation.

### 0.16.26 (build 26)

Includes build 24’s OpenSCAD viewer and exports. Editor and Customizer saves check the opened revision before atomically publishing new contents.

### 0.16.24 (build 24)

- **Fast Manifold + Clipper2 OpenSCAD engine & optimized STEP export**:
  - Opening `.scad` files, updating **Parameters** sliders, editing `.scad` code and exporting **`.stl`** now run on **Manifold 3.0.1 + Clipper2 1.5.2** with lazy module/union grouping instead of single-threaded Open CASCADE B-Rep booleans — cutting complex multi-hole/offset `.scad` 3D load times from ~1 minute to well under a second.
  - **Export STEP (`.step`)** and **Export STP (`.stp`)** evaluate Open CASCADE 7.9.3 B-Rep solids on demand with multi-threaded booleans (`SetRunParallel`), Clipper2-accelerated complex 2D offsets/projections, lazy tool-list flattening and single-pass leaf face unification.

### 0.16.23 (build 23)

- **OpenSCAD (`.scad`) 3D viewer, Customizer & CAD export**:
  - `.scad` files now open in a dedicated 3D B-Rep viewer powered by Open CASCADE Technology 7.9.3 with a **3D | Code** switch, in-place **Edit text** with live re-rendering, and **Inspect** (module assembly tree, X/Y/Z dimensions and two-point surface distance).
  - Supports OpenSCAD expressions, variables, list comprehensions, user `function` and `module` definitions with `children()`, `include <...>` / `use <...>` from the same folder, 3D primitives (`cube`, `sphere`, `cylinder`, `polyhedron`, `import` of STL/3MF/STEP/IGES), 2D primitives (`circle`, `square`, `polygon`, `text` via CoreText outlines), `linear_extrude` (including twist and scale), `rotate_extrude`, `offset` (analytic circular fillets and miters), `projection`, transforms (`translate`, `rotate`, `scale`, `mirror`, `multmatrix`), CSG (`union`, `difference`, `intersection`, `hull`, `minkowski`), colors, and `#`/`%`/`*`/`!` modifiers.
  - **Parameters (OpenSCAD Customizer)**: discovers top-level parameters (`/* [Section] */`, slider ranges `[min:step:max]`, dropdown choices, toggles, numbers, strings and vectors), updates the 3D model live, and optionally writes updated parameter defaults back into the `.scad` file.
  - **Export to `.step`, `.stp`, and `.stl`**: exports ISO-10303-21 AP214 B-Rep `.step`/`.stp` solids (preserving analytic surfaces, part names and colors) and binary `.stl` meshes either next to local `.scad` files (from the viewer **Export** menu or long-press **Export 3D model**) or via the iOS Share sheet for read-only sources.

### 0.15.22 (build 22)

- **Preview now & Browse archive** when opening files from other apps: inspect incoming STEP, DXF, 3D, text, PDF or media files in the viewer — or browse inside an incoming ZIP, RAR, TAR, TGZ or ISO — without saving a copy to a folder first.
- **Built-in plain-text, config and G-code viewer and editor**: view and edit `.txt`, `.md`, `.log`, `.cfg`, `.conf`, `.ini`, `.toml`, `.yaml`, `.json`, `.xml`, `.csv`, `.gcode`, `.nc` and source files up to 10 MB with Find, **New text file** in the ⋯ menu, **Edit text** in the viewer and row menu, line-ending and BOM/encoding preservation, and staged atomic saves.
- **Multi-root & batch-delete Storage review**: **Find duplicates and empty folders** now runs directly on **On My iPhone** and **iCloud Drive** roots (including added app folders, deduplicating overlapping grants and skipping undownloaded iCloud stubs) as well as local folders, lists the top 25 **Largest files**, supports **Select extra copies** (keeping one clean original per group) and **Select all empty folders**, previews files on tap, and removes all ticked items in a single **Delete selected…** pass.
- **SHA-256 and MD5 checksums in ⓘ Info**: single-pass streaming checksums with copyable hex digests (calculated automatically up to 64 MB and on demand for larger files).
- **Bug fixes**:
  - Case-only renames (`readme.txt` → `README.txt`) now work on local case-insensitive APFS volumes and Windows SMB shares (with crash-safe recovery on SMB disconnect).
  - Long-pressing a row and choosing **Delete…** targets only that row without overwriting existing multi-selection ticks.
  - Subfolder search (**Subfolders**) groups swipeable viewer neighbours by actual folder identity instead of display note text, **Send to** skips the same SMB folder when open in both panes, and archive/Photos → SMB copies count transfer progress bytes once instead of twice.

### 0.14.0 (build 20)

- Fixed: opening, copying from or extracting RAR and other browsable archives containing non-ASCII UTF-8 entry names (such as `™` or `—`) failed on iPhone with `LibArchive.ArchiveError error 11`. Archive browsing, selective unpacking and extraction now read UTF-8 headers directly through `CArchive` in a single pass and check purgeable-aware APFS capacity for large archives.
- Use the pane location menu to add or open a favorite. In tab mode the Tabs menu opens additional independent folders and restores them on launch.
- Paste or Send while another transfer runs to queue work in order. Tap Queued to remove a waiting transfer. The active transfer has its own Cancel button. Waiting jobs are kept for this app session.
- Long-press a local 7z file and choose Extract here. Use Extract with password for encrypted 7z and ZIP files. Extraction publishes a new folder after the complete archive succeeds.
- Open Settings → SFTP connection to browse a server, download into App files or upload a file. Use password authentication and paste the server’s OpenSSH host public key from a trusted source.

### 0.13.0 (build 18)

STEP files open with their assembly hierarchy, surface colors and individually selectable occurrences. Tap a part or choose **Inspect → Assembly tree**. Tap a branch to browse it, or use its info button to select the whole branch. **Hide selected**, **Isolate selected** and **Show all** control visibility.

The inspector shows model-axis X/Y/Z extents in millimetres. **Measure two surface points** reports straight-line distance between two taps on the displayed mesh. Curved surfaces and touch placement make this measurement approximate.

### 0.12.0 (build 17)

- STEP and IGES coordinates share storage with the renderer. Closing an unfinished model cancels native transfer, meshing and coordinate extraction. The file-read phase checks cancellation when Open CASCADE returns.
- Interrupted Windows uploads and replacements write a local recovery record. Reopen the same shared folder using the same host and account. If the destination is missing, the original regains its name. If publication was unacknowledged and both versions exist, the original is preserved alongside the destination as `Recovered-<UUID>`. Unfinished uploads restart through Paste. The clipboard lasts for the current app session.
- Folder selection and reopening now have their own blocking UI test. Simulator results are available as an Actions artifact. Shared roadmap, verification and device checks are in HANDOVER.md.

### 0.11.0 (build 16)

- **STEP and IGES**: `.step`, `.stp`, `.iges` and `.igs` files open in the 3D view, read with Open CASCADE Technology 7.9.3.
- IGES wireframes and loose curves show as lines.
- The README notes that a DXF drawing in 3D shows only its first 2,000 fills and 1,000 texts.

### 0.10.0 (build 15)

- **3D view**: STL, OBJ and 3MF models open in a 3D view. One finger turns the model, two fingers move it, pinch zooms, and double-tap fits it back.
- In the 3D view, swiping is off; the ‹ › buttons go to the previous and next file.
- DXF drawings get a **2D | 3D** switch for the main drawing. 3D faces and meshes show as surfaces.
- 3MF objects made of parts in other files, as slicers save them, with their moves and colors.

### 0.9.0 (build 14)

- **DXF viewer**: DXF drawings open in NewExplorer's own viewer, from every location. It handles text and binary files of every AutoCAD version, with lines, polylines, circles, arcs, ellipses, splines, blocks, dimensions, text, hatches, meshes and pictures.
- Layer and object colors, dashed and dotted line types, and line weights. Hidden and frozen layers are left out.
- A sheet button switches between the main drawing and its layouts, with their windows at scale.
- The drawing's size under it, in the file's units.
- DXF thumbnails in the file lists.

### 0.8.2 (build 13)

- Fixed: with the same Windows share open in both panes, cutting a file, pasting it into its own folder and choosing Replace deleted it. Moving a folder into one of its own subfolders on a share deleted the folder. Two connections to the same PC and share now count as one place.
- A move within one Windows share is a rename on the PC: instant, with no download and upload.
- Replace on a Windows share keeps the old item as a hidden backup until the new one has its name.
- After a failed, cancelled or stopped paste, the clipboard keeps only the unfinished items.

### 0.8.1 (build 12)

- Fixed: the Windows sheet stayed locked after tapping a saved share whose PC was offline. **Cancel** and swipe-down now work even while connecting.
- A computer that doesn't answer gives an error within 5 seconds instead of a 1-minute wait. This covers Connect, Show shared folders, saved shares opened from a pane's location menu, and reopening a share at launch.
- The location icon is a little bigger and has a border.
- The location menu lists On My iPhone, iCloud Drive, Open Photos and Connect to Windows first, above a divider.

### 0.8.0 (build 11)

- **Tab mode**: one pane over the whole screen, with a Chrome-style tab for each pane at the bottom. Switch with the button next to the gear.
- **Address bar** with the full path, such as `On My iPhone/Downloads/Documents`, `MSI/shared` or `Photos/Others`. Tap a part to go back to it, and the icon before it opens the location menu. It replaces the A and B pane letters.
- Rows show the date and time for files and photos, plus the size for files.
- **Send to** names the destination's address instead of the pane letter.
- Windows shares show the PC's name. The IP address appears only in Find devices.
- Build: the Files picker and Photos UI tests are reported but no longer block the build.
- Source: the bundle ID is a placeholder, and builds take yours from the `BUNDLE_ID` secret.

### 0.7.0 (build 10)

- Thumbnails for photos, videos and PDFs on this iPhone, and type icons for every other file.
- **Remember this share**: saved shares appear in the location menus and the Windows sheet, with the password in the Keychain. Swipe to forget one.
- Files on a Windows share open in the viewer after downloading and can be swiped.
- Search can include subfolders (first 500 matches). Results keep their folder for opening, Copy, Cut, Send, Share, Info and Show in folder.
- Files from other apps (Open in, Copy to) can be saved where you choose.
- Each pane reopens in the exact folder after a relaunch.
- **Find devices** (Bonjour, plus a port 445 scan of the Wi-Fi with NetBIOS names) and **Show shared folders**.
- Drag and drop between panes was tried and left out.

### 0.6.0 (build 9)

- Copies go straight into the destination: cloned on the same drive, streamed in 4 MB chunks elsewhere. Extract here and Create ZIP write next to the item without a temporary copy.
- **Cut** and Paste move items.
- Name conflicts ask Replace, Keep both or Skip, with "for all" choices, or Stop.
- A transfer bar shows MB and percent and has Cancel, and the panes stay usable.
- Only panes that show a changed location reload, in place.
- Long-press: Send to the other pane, Share and Info (folders show total size and item counts). Extract here works for every browsable archive type, also at the top of On My iPhone and iCloud Drive. **Compress selected items** makes one ZIP.
- Photos: the date order comes from Photos for the whole folder. Name and Kind sorting and search load the whole folder.
- Deleting a mixed selection at the top of On My iPhone or iCloud Drive deletes the top-level items and reports the skipped app folders.
- Selected files show their size and date. Lists are sorted once per change.

### 0.5.1 (build 8)

- **Pictures** holds camera shots, and the new **Others** folder holds every other image. Neither includes screenshots.
- **Show more photos** adds the next 150 and keeps your place.

### 0.5.0 (build 7)

- Photos opens to folders: All, Pictures, Videos, Screenshots and one per album. Pasting into an album folder adds the item to that album.
- The viewer swipes through the list and shows **Info**, with camera data for photos and details for videos.
- ZIP, RAR, TAR, TGZ and ISO archives open like read-only folders.

### 0.4.0 (build 6)

- Photos, videos and files open in NewExplorer's viewer, with Close, Share and **Send to** the other pane.
- Photos copy as Photos shows them: the edited version, and the still image of a Live Photo.
- **Sort by** Name, Date, Size or Kind, remembered per pane.
- The ✓ button shows or hides the selection circles.

### 0.3.0 (build 5)

- **On My iPhone** and **iCloud Drive** as combined lists: the top-level items plus app folders you add once. The lists are kept across relaunches and show real names. iCloud files that aren't downloaded still show and download when needed.
- Files picks work on the iPhone: the bundle ID was set to the signing profile's App ID (see [Signing and the bundle ID](#signing-and-the-bundle-id)). **Browse Files locations** opens the original files again instead of copies.

### 0.2.0 to 0.2.2 (builds 2 to 4)

- 0.2.2: **Open a folder in this pane** and **Browse Files locations**. Each pane remembers its confirmed folder (**Reopen**). Later fixes on 0.2.2:
  - The Files app's own listing opens when a provider returns an empty folder.
  - Picked files come back as copies so Open always delivers them. 0.3.0 replaced this.
- 0.2.1: empty panes offer the folder, Photos and Windows choices. Adds **Show hidden files**, and **Open Settings** when Photos access is limited.
- 0.2.0: New folder, Rename, Delete, Delete selected, selection controls and **Clear temporary transfer files**. Adds the app icon and the first unsigned IPA built by GitHub Actions.

### First builds

- Two panes with the app's own folder, a chosen folder, Photos and Windows shares.
- Copy and Paste between the panes, search, Create ZIP, and the review of duplicate files and empty folders.
- ZIP and RAR extraction.
