# Rock’n’Roll for Windows (`NativeWindowsGuest`)

WinUI 3 (.NET 8+ / C#) desktop shell + C++/WinRT `RockNRoll.MediaBridge` native hardware layer backed by `CoreRust` (`rocknroll_core.dll` via UniFFI C# bindings).

## Windows Prerequisites (`x64` or `ARM64`)

- Windows 10 version 2004+ (build `19041`) or Windows 11
- Visual Studio 2022 with:
  - `.NET Desktop Development` + **Windows App SDK C# Templates**
  - `Desktop development with C++` + **Windows 11 SDK (`10.0.22621+`)** + **C++/WinRT**
- .NET 8 SDK (`net8.0-windows10.0.19041.0`)
- Rust (`x86_64-pc-windows-msvc` and/or `aarch64-pc-windows-msvc`)
- `uniffi-bindgen-cs` (generates `RockNRoll.WinUI/Interop/Generated/RockNRollCore.cs` from `CoreRust/uniffi.toml`)
- Velopack CLI (`dotnet tool install -g vpk`)

## Build Order on Windows

```powershell
# 1. Build CoreRust DLL + workers
cargo build --manifest-path CoreRust\Cargo.toml --release -p rocknroll-ffi -p rocknroll-mcp-bin -p rock-voice-worker

# 2. Generate UniFFI C# bindings
uniffi-bindgen-cs --out-dir NativeWindowsGuest\RockNRoll.WinUI\Interop\Generated CoreRust\target\release\rocknroll_core.dll

# 3. Build Solution (x64 or ARM64)
msbuild NativeWindowsGuest\NativeWindowsGuest.sln /p:Configuration=Release /p:Platform=x64
```

## VM Packaging, Smoke Tests & Release Guide

See [`NativeWindowsGuest/distribution/README.md`](distribution/README.md) and [`ship_vm.py`](distribution/ship_vm.py) for the one-command Win11 ARM64 VM build/test/smoke/package pipeline (`win-arm64` + `win-x64`).
