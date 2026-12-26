# Local cnativeapi patches

This directory is a vendored copy of `cnativeapi` 0.6.3, used through
`dependency_overrides` in the app's `pubspec.yaml`. The upstream MIT license is
kept in `LICENSE`.

## Windows GDI+ include-order fix

Backports the Windows GDI+ include-order fix from upstream
`libnativeapi/nativeapi-core` commit `f94fa0d0` ("fix(windows): import
std::min/std::max before gdiplus.h under NOMINMAX"). Without it,
`clipboard_windows.cpp` fails to compile with MSVC 2019 and Windows SDK
10.0.19041 (`GdiplusTypes.h`: `C3861: 'min'/'max': identifier not found`).

Remove this part once a published `cnativeapi` release includes the fix.

## Parallel Android native compilation

`hook/build.dart` previously passed all ~309 C++ sources to a single
`CBuilder.library` invocation, so each Android ABI was compiled serially by one
`clang` driver process (~2 minutes per ABI). For Android dynamic library builds
(the Flutter app configuration), the hook now:

- Compiles each source independently with the same clang flags
  (`--target`, `--sysroot`, `-fPIC`, `-std=c++17`, `-Os`, visibility/section
  flags, `RELEASE`/`NDEBUG` defines, and include paths).
- Runs the per-source compilations in parallel across CPU cores, defaulting to
  `min(Platform.numberOfProcessors, 16)` workers. Set
  `CNATIVEAPI_BUILD_JOBS=<n>` to override the worker count.
- Links all resulting object files in one final shared-library invocation with
  the same linker flags, static `libc++`, NDK libraries, rpath, and export
  version script.
- Keeps the original serial `CBuilder.library` path for non-Android targets and
  for Android configurations outside the fast path (for example sanitizer or
  static link-mode builds).
- Preserves hook dependency tracking for all sources and headers under the
  include directories, and emits the same `cnativeapi.dart` bundle asset.

Remove this part if a future `native_toolchain_c`/`cnativeapi` release provides
equivalent parallel compilation for build hooks (or replace it with the
upstream mechanism). Keep the patch until then.

Tests, examples, and docs from the published package are omitted. Remove this
override once a published `cnativeapi` release includes the needed fixes.
