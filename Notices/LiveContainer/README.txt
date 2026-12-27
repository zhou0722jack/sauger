Sauger LiveContainer / LiveProcess Architecture Notice
======================================================

License
-------
Sauger is licensed under the GNU Affero General Public License v3.0 or later
(SPDX-License-Identifier: AGPL-3.0-or-later). See the repository root `LICENSE`
file (and `Notices/AGPL-3.0.txt` inside `-LiveProcess` IPA bundles) for the
complete license text.

Upstream Provenance
-------------------
The optional `-LiveProcess` / `--live-process` container extension architecture
(`LiveProcess/` and `Sources/LiveContainerBridge/`) is referenced and
streamlined/ported from:

1. LiveContainer (AGPL-3.0)
   https://github.com/LiveContainer/LiveContainer
2. Nyxian 0.11.4 (commit 0c61cfb57ee3d85d96a7102132db4268bcaa1db3,
   AGPL-3.0-or-later)
   https://github.com/emexlab/Nyxian/tree/0c61cfb57ee3d85d96a7102132db4268bcaa1db3
3. litehook (MIT License)
   Original author: Lars Fröder (opa334)
   Modified in Nyxian 0.11.4 (emexlab) and streamlined for Sauger LiveProcess
   to use clean-room `dsc_minimal.h` without any APSL 2.0 headers.

Ported / Streamlined File Manifest (Phase 2)
--------------------------------------------
- `LiveProcess/main.m` (AGPL-3.0-or-later)
  Extension entry point (`NSExtensionMain`), `ping` probe handler, and `launch`
  Guest bootstrap orchestration (sandbox token consumption, stdio log redirect,
  environment/cwd/argv setup).
- `LiveProcess/Bootstrap/dsc_minimal.h` (AGPL-3.0-or-later)
  Clean-room minimal dyld shared cache ABI offset layout (zero APSL headers).
- `LiveProcess/Bootstrap/litehook.h`, `LiveProcess/Bootstrap/litehook.c` (MIT)
  Mach-O symbol lookup, GOT/auth_got rebinding, and arm64 TPRO helpers.
- `LiveProcess/Bootstrap/Swizzle.h`, `LiveProcess/Bootstrap/Swizzle.c` (AGPL-3.0-or-later)
  Objective-C class/instance method swizzling helper.
- `LiveProcess/Bootstrap/SGUtils.h`, `LiveProcess/Bootstrap/SGUtils.m` (AGPL-3.0-or-later)
  arm64 `builtin_vm_protect`, `aarch64_emulate_adrp_ldr`, `LC_MAIN` entry point
  resolver, and `CFSwap` / `CFBundleSetBinaryType` (fixed 16-byte arm64 CF base).
- `LiveProcess/Bootstrap/DyldHook.h`, `LiveProcess/Bootstrap/DyldHook.m` (AGPL-3.0-or-later)
  Pure dyld4 API vtable hook without external patchcache dependencies.
- `LiveProcess/Bootstrap/LCBootstrap.h`, `LiveProcess/Bootstrap/LCBootstrap.m` (AGPL-3.0-or-later)
  Main `CFBundle`/`NSBundle` swap, dyld4 `_NSGetExecutablePath` slot rewrite
  (iOS 15–27 compatible), and `SGBootstrapGuestExecutable` `dlopen` + entry jump.
- `LiveProcess/Bootstrap/Dyld.m` (AGPL-3.0-or-later)
  Dyld image-table hiding for host extension image, Guest index-0 remapping,
  `MH_EXECUTE` header presentation, and optional SDK version reporting.
- `LiveProcess/Bootstrap/GuestHooks.h`, `LiveProcess/Bootstrap/GuestHooks.m` (AGPL-3.0-or-later)
  Guest `NSUserDefaults` (`Data/Library/Preferences`), `NSFileManager` AppGroup
  (`Data/AppGroups/<groupID>`), and UIKit extension-mode scene/window hooks.

Third-Party MIT License — litehook
----------------------------------
MIT License

Copyright (c) 2022-2024 Lars Fröder
Copyright (c) 2026 emexlab

Permission is hereby granted, free of charge, to any person obtaining a copy
of this software and associated documentation files (the "Software"), to deal
in the Software without restriction, including without limitation the rights
to use, copy, modify, merge, publish, distribute, sublicense, and/or sell
copies of the Software, and to permit persons to whom the Software is
furnished to do so, subject to the following conditions:

The above copyright notice and this permission notice shall be included in all
copies or substantial portions of the Software.

THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS OR
IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF MERCHANTABILITY,
FITNESS FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT. IN NO EVENT SHALL THE
AUTHORS OR COPYRIGHT HOLDERS BE LIABLE FOR ANY CLAIM, DAMAGES OR OTHER
LIABILITY, WHETHER IN AN ACTION OF CONTRACT, TORT OR OTHERWISE, ARISING FROM,
OUT OF OR IN CONNECTION WITH THE SOFTWARE OR THE USE OR OTHER DEALINGS IN THE
SOFTWARE.

Explicit Exclusions & Isolation Boundaries
------------------------------------------
1. All Nyxian main-branch EPSL 1.2 files are strictly excluded.
2. No Apple SDK binaries, private headers, `.tbd` stub files, or APSL 2.0
   headers (including `dyld_cache_format.h`, `fixup-chains.h`, `CFRuntime.h`)
   are included in `LiveProcess/` or `Sources/LiveContainerBridge/`.
3. Nyxian's `Surface`, `ksurface`, `KextLoader`, `LiveShim`, `ServiceKit`,
   `applicationmgmtd`, `ZSign`, `OpenSSL`, and `LindChain` components are
   strictly excluded.
4. `LiveProcess.appex` executes as an independent iOS App Extension process
   and does NOT link `CoreCompiler`, `MobileDevelopmentKit`, or any
   `PrivateFrameworks`. It links only public iOS system frameworks
   (`Foundation`, `UIKit`, `CoreFoundation`, `libobjc`, `libSystem`).
5. `ping` probe requests continue to reply cleanly without launching any
   guest binary; `launch` requests bootstrap only the prepared Guest dylib.
