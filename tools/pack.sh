#!/bin/sh
# Prints src/try.sh with the real files in place of its "@@" lines. Run from the project folder: sh tools/pack.sh
while IFS= read -r line; do
  case $line in
    '@@ '*)       cat "${line#@@ }" ;;
    '@@base64 '*) gzip -9nc "${line#@@base64 }" | base64 -w 110 ;;
    *)            printf '%s\n' "$line" ;;
  esac || exit 1
done < src/try.sh
