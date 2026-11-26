#!/bin/bash
set -euo pipefail

app=/Applications/AltTab.app
bundle_id=dev.fusy.alttab
process_pattern='^/Applications/AltTab[.]app/Contents/MacOS/AltTab([[:space:]]|$)'

if [[ ! -x "$app/Contents/MacOS/AltTab" ]] ||
   [[ "$(/usr/libexec/PlistBuddy -c 'Print CFBundleIdentifier' "$app/Contents/Info.plist" 2>/dev/null)" != "$bundle_id" ]]; then
    printf 'Expected the %s build at %s.\n' "$bundle_id" "$app" >&2
    exit 1
fi

if /usr/bin/pgrep -f "$process_pattern" >/dev/null; then
    /usr/bin/pkill -TERM -f "$process_pattern" || true
    for ((attempt = 0; attempt < 12; attempt++)); do
        if ! /usr/bin/pgrep -f "$process_pattern" >/dev/null; then
            break
        fi
        /bin/sleep 0.25
    done
    if /usr/bin/pgrep -f "$process_pattern" >/dev/null; then
        printf 'AltTab is still running. Quit it from the menu bar and run this script again.\n' >&2
        exit 1
    fi
fi

/usr/bin/tccutil reset Accessibility "$bundle_id"
/usr/bin/open "$app"
/usr/bin/open 'x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility'

printf 'Turn on AltTab in Accessibility settings. If it is missing, add %s using the + button.\n' "$app"
