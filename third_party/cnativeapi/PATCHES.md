# Local cnativeapi patch

This directory is a vendored copy of `cnativeapi` 0.6.3, used through
`dependency_overrides` in the app's `pubspec.yaml`.

It backports the Windows GDI+ include-order fix from upstream
`libnativeapi/nativeapi-core` commit `f94fa0d0` ("fix(windows): import
std::min/std::max before gdiplus.h under NOMINMAX"). Without it,
`clipboard_windows.cpp` fails to compile with MSVC 2019 and Windows SDK
10.0.19041 (`GdiplusTypes.h`: `C3861: 'min'/'max': identifier not found`).

Tests, examples, and docs from the published package are omitted. Remove this
override once a published `cnativeapi` release includes the fix.
