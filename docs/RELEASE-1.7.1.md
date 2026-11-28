# PocketGB 1.7.1

**Release candidate:** November 28, 2026. Final release is published only after the Windows and Android workflows pass.

## What changed

- Removed explicit ImGui child-window begin/end calls from the welcome screen, ROM browser and serial-log debugger. These windows previously reached the native cimgui assertion that the current window must have the child-window flag.
- The ROM browser now paginates directory entries (14 items per page) instead of using a child scrolling region.
- Recent games and serial output use bounded lists; the serial panel shows the latest 20 lines by default.
- Added a CI source check that fails if a manual ImGui child-window call is reintroduced.
- Enabled safe .NET framework trimming in partial mode in addition to the compressed self-contained single-file publish.
- Retained the maximum-compression LZMA2 solid 7z and LZMA2/ultra64 solid installer packaging.

## Validation

The Windows workflow runs the mGBA native build, managed and native emulator tests, cross-platform loader tests, the ImGui child-window source guard, trimmed single-file publish, installer compilation, ZIP and 7z packaging. The Android workflow builds and verifies the universal four-ABI APK.

Automated CI cannot prove compatibility with every retail ROM or every GPU driver. The release will be marked complete only after both CI workflows succeed. No copyrighted ROMs or BIOS files are included.
