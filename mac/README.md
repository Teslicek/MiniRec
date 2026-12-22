# MiniRec for Mac

The same app as the Windows version, written in Swift with only what macOS ships. It shares nothing with the Rust code except the version number in `Cargo.toml`.

Needs macOS 15.2 or later. To use it without building, see [Mac in the main README](../README.md#mac).

## Build

With the Xcode command line tools installed (`xcode-select --install`):

```bash
git clone https://github.com/Teslicek/MiniRec.git
cd MiniRec/mac
./build.sh
```

This makes `build/MiniRec.app`. Move it to Applications and open it. macOS asks for Screen & System Audio Recording, and for Microphone if it is on. Restart MiniRec after allowing screen recording.

macOS forgets these permissions after a rebuild unless the app is always signed with the same certificate. To keep them, make a self-signed Code Signing certificate named `MiniRec Local` in Keychain Access (Certificate Assistant). `build.sh` uses it when it is there.

## Where things are

- Recordings, clips and screenshots: `~/Movies/MiniRec`, or the folder you pick under Save to
- Settings: `~/Library/Application Support/MiniRec/MiniRec.ini`

## Different from Windows

- System audio is always everything the Mac plays. There is no output device to choose.
- A captured program includes its title bar.
- Everything is saved straight into the Save to folder, without Videos, Buffers and Screenshots subfolders.
- Screenshots use Ctrl+Option+A. The Mac's own screenshot keys are left alone.
- Exit in the menu bar menu hides MiniRec, Cmd+Q quits it.
- AV1 videos only open on Macs that can decode them in hardware (M3 or later).
