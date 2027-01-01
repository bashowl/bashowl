#!/bin/sh
# Prints src/try.sh with the real files in place of its "@@" lines. Run from the project folder: sh tools/pack.sh
while IFS= read -r line; do
  case $line in
    '@@ '*)       cat "${line#@@ }" ;;
    '@@rules')    for f in src/rules/*.bash; do
                    printf "cat > \"\$1/%s\" <<'END_OF_THIS_PART' || return\n" "${f##*/}" && cat "$f" && echo END_OF_THIS_PART || exit 1
                  done ;;
    '@@base64 '*) gzip -9nc "${line#@@base64 }" | base64 -w 110 ;;
    *)            printf '%s\n' "$line" ;;
  esac || exit 1
done < src/try.sh
