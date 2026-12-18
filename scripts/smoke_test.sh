#!/usr/bin/env bash
# Copyright (c) 2026 Qorix GmbH. All rights reserved.
#
# This file is proprietary and confidential. Unauthorized copying,
# modification, distribution, or use of this file, via any medium,
# is strictly prohibited without the prior written permission of
# Qorix GmbH.
#
# Checks a trimmed LLVM archive the way its consumers use it: every kept binary starts, C++ compiles and links
# with lld, ASan, UBSan and TSan report with symbolized frames, coverage reports, and clang-tidy and clang-format work.
# The host provides libstdc++ and the C runtime, as on the Bazel build machines.
#
# Usage: smoke_test.sh out/llvm-19.1.1-trim.1.tar.zst

set -euo pipefail

archive="$(realpath "$1")"
work="$(mktemp -d)"
trap 'rm -rf "${work}"' EXIT

zstd -dc "${archive}" | tar -x -C "${work}"
name="$(basename "${archive}" .tar.zst)"
llvm="${work}/${name}"
version="$(python3 -c 'import json, sys; print(json.load(open(sys.argv[1]))["llvm_version"])' "${llvm}/MANIFEST.json")"
cd "${work}"

failures=0
check() {
  local what="$1"
  shift
  if "$@" > "${work}/check.log" 2>&1; then
    echo "ok    ${what}"
  else
    echo "FAIL  ${what}"
    sed 's/^/      /' "${work}/check.log" | tail -20
    failures=$((failures + 1))
  fi
}

# A run that must fail, as a sanitizer run does, and whose output must name the finding.
expect_report() {
  local pattern="$1"
  shift
  ! "$@" > report.log 2>&1 && grep -Eq "${pattern}" report.log
}

# Every distribution file toolchains_llvm 1.8.0 names (toolchain/internal/common.bzl, toolchain/aliases.bzl and
# toolchain/BUILD.llvm_repo.tpl), except lib/libomp.so, which the official release does not ship either.
# A missing one fails each compile action of the toolchain, not just the target that uses it.
for path in bin/clang bin/clang++ bin/clang-cpp bin/ld.lld bin/llvm-ar bin/llvm-as bin/llvm-dwp bin/llvm-nm \
  bin/llvm-objcopy bin/llvm-objdump bin/llvm-strip bin/llvm-profdata bin/llvm-cov bin/llvm-symbolizer \
  bin/clang-format bin/clang-tidy bin/clangd bin/clang-apply-replacements include/c++/v1 "lib/clang/${version%%.*}/include"; do
  check "toolchains_llvm finds ${path}" test -e "${llvm}/${path}"
done

for tool in "${llvm}"/bin/*; do
  case "$(basename "${tool}")" in
    git-clang-format) continue ;;
    lld) args=(-flavor gnu --version) ;;
    *) args=(--version) ;;
  esac
  check "$(basename "${tool}") starts" "${tool}" "${args[@]}"
done
check "clang reports version ${version}" bash -c "'${llvm}/bin/clang' --version | grep -q 'version ${version}'"
check "clang-tidy reports version ${version}" bash -c "'${llvm}/bin/clang-tidy' --version | grep -q 'version ${version}'"
check "clang-format reports version ${version}" bash -c "'${llvm}/bin/clang-format' --version | grep -q 'version ${version}'"

cat > hello.cpp << 'EOF'
#include <iostream>
#include <string>
int main() { std::cout << std::string("hello") << std::endl; }
EOF
check "C++ compiles and links with lld" "${llvm}/bin/clang++" -fuse-ld=lld -o hello hello.cpp
check "linked program runs" bash -c "./hello | grep -q hello"

cat > asan.cpp << 'EOF'
#include <cstdlib>
__attribute__((noinline)) int read_past_end(int* data, int index) { return data[index]; }
int main(int argc, char**) {
  int* data = static_cast<int*>(std::malloc(4 * sizeof(int)));
  return read_past_end(data, 3 + argc);
}
EOF
check "ASan build links" "${llvm}/bin/clang++" -fuse-ld=lld -g -fsanitize=address -o asan asan.cpp
check "ASan reports a symbolized heap-buffer-overflow" env ASAN_SYMBOLIZER_PATH="${llvm}/bin/llvm-symbolizer" \
  bash -c "$(declare -f expect_report); expect_report 'heap-buffer-overflow' ./asan && grep -q 'read_past_end' report.log"

cat > ubsan.cpp << 'EOF'
#include <climits>
int main(int argc, char**) { int value = INT_MAX; return value + argc; }
EOF
check "UBSan build links" "${llvm}/bin/clang++" -fuse-ld=lld -fsanitize=undefined -fno-sanitize-recover=all -o ubsan ubsan.cpp
check "UBSan reports signed integer overflow" \
  bash -c "$(declare -f expect_report); expect_report 'signed integer overflow' ./ubsan"

cat > tsan.cpp << 'EOF'
#include <thread>
int shared = 0;
__attribute__((noinline)) void increment() { ++shared; }
int main() {
  std::thread first(increment), second(increment);
  first.join();
  second.join();
  return shared == 2 ? 0 : 1;
}
EOF
check "TSan build links" "${llvm}/bin/clang++" -fuse-ld=lld -g -fsanitize=thread -o tsan tsan.cpp
check "TSan reports a symbolized data race" env TSAN_OPTIONS=halt_on_error=1 \
  bash -c "$(declare -f expect_report); expect_report 'ThreadSanitizer: data race' ./tsan && grep -q 'increment' report.log"

check "coverage build links" "${llvm}/bin/clang++" -fuse-ld=lld -fprofile-instr-generate -fcoverage-mapping -o cov hello.cpp
check "coverage report covers main" bash -c "LLVM_PROFILE_FILE=cov.profraw ./cov > /dev/null \
  && '${llvm}/bin/llvm-profdata' merge -o cov.profdata cov.profraw \
  && '${llvm}/bin/llvm-cov' report ./cov -instr-profile=cov.profdata | grep -q TOTAL"

cat > tidy.cpp << 'EOF'
int* pointer() { return 0; }
EOF
check "clang-tidy finds modernize-use-nullptr" bash -c \
  "'${llvm}/bin/clang-tidy' -checks='-*,modernize-use-nullptr' tidy.cpp -- -std=c++17 2>&1 | grep -q 'use nullptr'"

printf 'int  main( ){return 0 ;}\n' > format.cpp
check "clang-format formats with LLVM style" bash -c \
  "test \"\$('${llvm}/bin/clang-format' --style=LLVM format.cpp)\" = 'int main() { return 0; }'"

if ((failures > 0)); then
  echo "${failures} check(s) failed"
  exit 1
fi
echo "all checks passed"
