#!/bin/zsh
set -eu
benchmark_dir=${0:A:h}
benchmark_root=${1:-${benchmark_dir:h}}
benchmark_build=$(mktemp -d /tmp/gyrus-saving-benchmark.XXXXXX)
trap 'rm -rf "$benchmark_build"' EXIT
cd "$benchmark_root"
sources=(Gyrus/**/*.swift)
sources=(${sources:#Gyrus/App/GyrusApp.swift})
swiftc -O -whole-module-optimization -default-isolation MainActor -o "$benchmark_build/check" "${sources[@]}" "$benchmark_dir/SavingBenchmarks/main.swift"
/usr/bin/time -l "$benchmark_build/check"
