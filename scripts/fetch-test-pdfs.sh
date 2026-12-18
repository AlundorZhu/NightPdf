#!/bin/sh
set -eu

cd "$(dirname "$0")/.."
base="https://raw.githubusercontent.com/AlundorZhu/NightPdf/20cd7eb623612cd90d83392ffc8c6019abdf21f5"

while read -r sum path; do
    [ -f "$path" ] && continue
    curl -fsSL --retry 3 -o "$path.part" "$base/$path"
    echo "$sum  $path.part" | shasum -a 256 -c -
    mv "$path.part" "$path"
done <<EOF
f703f11279487325f20366211a7d203ec18c15254be9f95af7dee8cb34d6b378 Tests/Assets/sample.pdf
a248d3d39fecf0f85082cb6254624bd99633b119473fc8642a39a44adda8294f Sources/NightPdfCore/nightpdf-core/tests/fixtures/enc-user-aes128.pdf
EOF

[ -f Tests/NightPdfTests/sample.pdf ] || cp Tests/Assets/sample.pdf Tests/NightPdfTests/sample.pdf
