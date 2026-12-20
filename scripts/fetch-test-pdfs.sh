#!/bin/sh
set -eu

cd "$(dirname "$0")/../Tests/Assets"
base="https://raw.githubusercontent.com/mozilla/pdf.js/c255a29906e61a48d57f8c25465a81b2a1b24833/test/pdfs"

while read -r sum name; do
    if ! echo "$sum  $name" | shasum -a 256 -c - >/dev/null 2>&1; then
        curl -fsSL --retry 3 -o "$name.part" "$base/$name"
        echo "$sum  $name.part" | shasum -a 256 -c -
        mv "$name.part" "$name"
    fi
    cmp -s "$name" "../NightPdfTests/$name" || cp "$name" "../NightPdfTests/$name"
done < SHA256SUMS
