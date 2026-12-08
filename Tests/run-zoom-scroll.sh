#!/bin/zsh
set -eu
cd "${0:A:h:h}"
zoom_test_build=$(mktemp -d /tmp/gyrus-zoom-scroll.XXXXXX)
trap 'rm -rf "$zoom_test_build"' EXIT
swiftc Gyrus/Features/Workspace/Reader/ZoomScrollControl.swift Tests/ZoomScroll/main.swift -o "$zoom_test_build/check"
"$zoom_test_build/check"
