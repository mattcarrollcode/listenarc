#!/bin/sh
set -eu

# Keep one predictable DerivedData directory for local app builds. Pass an
# explicit path to clean a different audit/build directory.
build_dir="${1:-.build}"
case "$build_dir" in
  .build|.build-app-audit|.build-tests) ;;
  *)
    echo "Refusing to remove unexpected path: $build_dir" >&2
    exit 2
    ;;
esac

if [ -d "$build_dir" ]; then
  rm -rf -- "$build_dir"
fi
