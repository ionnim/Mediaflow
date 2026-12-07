#!/usr/bin/env bash
set -euo pipefail

if [[ "${1:-}" == --prepare-xcode-build ]]; then
  if [[ "${CONFIGURATION:?}" == Testing ]]; then
    exit 0
  fi
  bundle="${TARGET_BUILD_DIR:?}/${WRAPPER_NAME:?}"
  prepare=1
else
  bundle="${1:?Usage: check-app-bundle.sh path/to/Mediaflow.app}"
  prepare=0
fi

if [[ "$bundle" != *.app || ! -d "$bundle" || -L "$bundle" ]]; then
  printf 'error: Expected an application bundle at %s\n' "$bundle" >&2
  exit 1
fi

cd -- "$bundle"
info=Info.plist
if [[ -f Contents/Info.plist ]]; then
  info=Contents/Info.plist
fi
platform=$(/usr/libexec/PlistBuddy -c 'Print :DTPlatformName' "$info")
executable=$(/usr/libexec/PlistBuddy -c 'Print :CFBundleExecutable' "$info")
if [[ -z "$executable" || "$executable" == */* ]]; then
  printf 'error: Invalid executable name in %s\n' "$bundle" >&2
  exit 1
fi

if (( prepare )); then
  # A build in a previously shared output directory can inherit files from an XCTest run.
  # Xcode signs the application after this phase, including any files left in PlugIns.
  for plugins in PlugIns Contents/PlugIns; do
    [[ -d "$plugins" && ! -L "$plugins" ]] || continue
    for artifact in "$plugins"/*.xctest "$plugins"/*.xctest.dSYM; do
      if [[ -e "$artifact" || -L "$artifact" ]]; then
        printf 'Removing leftover test product %s\n' "$artifact"
        rm -rf -- "$artifact"
      fi
    done
  done
  case "$platform" in
    iphoneos|appletvos)
      if [[ "${ENABLE_DEBUG_DYLIB:-NO}" != YES ]]; then
        rm -f -- "${executable}.debug.dylib" __preview.dylib
      fi
      ;;
  esac
fi

unexpected=$(find . \( -name '*.xctest' -o -name 'XCTest*.framework' -o -name 'libXCTest*.dylib' -o \
  -name 'XCTAutomationSupport.framework' -o -name '*.dSYM' -o -name '*.xcframework' -o \
  -name '*.xcresult' -o -name '*.xcarchive' -o -name '*.xctestplan' -o -name '*.profraw' -o \
  -name '.DS_Store' \) -prune -print)
if [[ -n "$unexpected" ]]; then
  printf 'error: Unexpected build artifacts in %s:\n%s\n' "$bundle" "$unexpected" >&2
  exit 1
fi

case "$platform" in
  iphoneos|appletvos)
    if [[ -e "${executable}.debug.dylib" || -e __preview.dylib ]]; then
      printf 'error: Unexpected Xcode preview executable in the device package %s\n' "$bundle" >&2
      exit 1
    fi
    ;;
esac

printf 'Verified %s package (%s KiB on disk)\n' "$platform" "$(du -sk . | cut -f 1)"
