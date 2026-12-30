#!/bin/bash
set -eu
mkdir -p .blood/mac
for pkg in installer fixture; do
    blood --frozen build "$pkg" --emit staticlib --emit-header ".blood/mac/$pkg.h" -o ".blood/mac/$pkg.a"
done
common=(-mmacosx-version-min=15 -fobjc-arc -Wall -Wextra -Werror -I.blood/mac -Iself_update -framework AppKit -framework Security)
clang "${common[@]}" installer/main.m .blood/mac/installer.a -o .blood/mac/Installer
clang "${common[@]}" fixture/main.m self_update/mac.m .blood/mac/fixture.a -o .blood/mac/Demo
