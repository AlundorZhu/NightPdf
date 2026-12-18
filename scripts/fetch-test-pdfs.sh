#!/bin/sh
set -eu

cd "$(dirname "$0")/.."
url="https://raw.githubusercontent.com/apache/pdfbox/88e192e1c4998b23a6aa123511d4534b20f586c4/pdfbox/src/test/resources/input/merge/PDFBOX-5762-722238.pdf"
path=Tests/Assets/sample.pdf
sum=3b92a366939b3bcc0193c16e5f4d33c6ad3cb89417129a6d37a7d40e9aa8cb28

if [ ! -f "$path" ]; then
    curl -fsSL --retry 3 -o "$path.part" "$url"
    echo "$sum  $path.part" | shasum -a 256 -c -
    mv "$path.part" "$path"
fi

[ -f Tests/NightPdfTests/sample.pdf ] || cp Tests/Assets/sample.pdf Tests/NightPdfTests/sample.pdf
