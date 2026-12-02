# Pyidaungsu & MM Keyboard (iOS 8)

All-in-one **iOS 8.x (32-bit armv7 & 64-bit arm64)** Cydia package combining:
1. **Myanmar Unicode Font Fallback** (`Pyidaungsu.ttf` -> `Pyidaungsu`) patched cleanly into `CGFontCache.plist` and `DefaultFontFallbacks.plist` via native `mmfontpatch`.
2. **Myanmar Unicode Keyboard Overlay** (`MMKeyboard8.dylib`) activated when you switch to **Estonian (et_EE)** (`et`).

---

## Important Note About Your Font File (`Pyidaungsu.ttf`)

Before pushing to GitHub, place an **AAT (`morx`)-enabled** Myanmar Unicode font at:

```
layout/System/Library/Fonts/Cache/Pyidaungsu.ttf
```

Standard OpenType-only `Pyidaungsu.ttf` files will display characters, but vowel reordering (`ေ`, `ြ`, `ွ`) and stacked consonants require an Apple AAT `morx` table on iOS 8 CoreText.

---

## Windows 10 -> GitHub Actions Build Steps (No Mac Needed)

1. Create a new repository on GitHub (e.g. `mmios8-myanmar-deb`).
2. Extract this ZIP on Windows 10 and verify your AAT `Pyidaungsu.ttf` is inside `layout/System/Library/Fonts/Cache/`.
3. Upload all files (including the hidden `.github/workflows/build-ios8.yml` folder!) to your GitHub repo.
4. Open the **Actions** tab on GitHub -> click **Build iOS 8 (armv7 + arm64) (.deb)** -> **Run workflow**.
5. Once finished, download the `ios8-myanmar-deb` artifact ZIP and extract the `.deb` file.
6. Copy the `.deb` file to your jailbroken iOS 8 device via 3uTools / iFunBox / WinSCP, open **Filza** (or **iFile**), tap the `.deb` -> **Install**.
7. Go to **Settings > General > Keyboard > Keyboards > Add New Keyboard...** and add **Estonian (et_EE)**, then **Reboot** your device.

## Safety & Uninstall
- On install, `mmfontpatch` backs up your original plists to `/var/mobile/Library/MMiOS8Backup/`.
- Always have **OpenSSH** and **Apple File Conduit "2"** installed before modifying system fonts.
- Uninstalling the package from Cydia automatically restores your original backups.
