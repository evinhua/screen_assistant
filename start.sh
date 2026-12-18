#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")"

usage() {
    printf 'Usage: %s [--build-only | --restart | --read | --reset-screen-access]\n' "$0" >&2
    exit 2
}
if [[ $# -gt 1 ]]; then usage; fi
case "${1:-}" in
    ""|--build-only|--restart|--read|--reset-screen-access) ;;
    *) usage ;;
esac

app="$PWD/dist/Screen Assistant.app"
binary="$app/Contents/MacOS/ScreenAssistant"

needs_build() {
    [[ -x "$binary" ]] || return 0
    codesign --verify --strict "$app" 2>/dev/null || return 0
    # Directory timestamps also catch deleted and renamed source files.
    [[ -n "$(find Package.swift Sources Resources scripts/build.sh -newer "$binary" -print -quit)" ]]
}

# A permission repair must keep the same signed binary for the next launch.
if [[ ${1:-} == --reset-screen-access ]]; then
    if needs_build; then
        printf 'Build the current app with ./start.sh --build-only before resetting access.\n' >&2
        exit 1
    fi
    if [[ $(plutil -extract CFBundleIdentifier raw "$app/Contents/Info.plist") != local.screenassistant.reader ]]; then
        printf 'Unexpected app identifier. Screen Recording access was left unchanged.\n' >&2
        exit 1
    fi
    ./stop.sh
    if ! /usr/bin/tccutil reset ScreenCapture local.screenassistant.reader; then
        printf 'Automatic reset failed. Select Screen Assistant in Settings and remove it with the minus button.\n' >&2
    fi
    printf 'In Screen & System Audio Recording, use + to add this app and enable it:\n%s\n' "$app"
    printf 'After granting access, run ./start.sh --read. Do not repeat the reset.\n'
    /usr/bin/open -R "$app" || printf 'Use Command-Shift-G in the file picker to enter the path above.\n' >&2
    /usr/bin/open 'x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture'
    exit 0
fi

if [[ ${1:-} == --build-only ]] || needs_build; then
    # SwiftPM cannot start a nested sandbox inside the Codex macOS sandbox.
    if [[ ${CODEX_SANDBOX:-} == seatbelt ]]; then
        ./scripts/build.sh --disable-sandbox
    else
        ./scripts/build.sh
    fi
fi

if [[ ${1:-} == --build-only ]]; then
    exit 0
fi

mode=auto
launch_args=(--confirm-launch)
expected=ready
if [[ ${1:-} == --restart ]]; then mode=restart; fi
if [[ ${1:-} == --read ]]; then
    mode=restart
    launch_args+=(--read)
    expected=reading
    printf 'Starting reading in allowed apps. Hovering can send window content to Azure OpenAI.\n'
fi
if [[ -z "${AZURE_OPENAI_API_KEY:-}" ]]; then
    printf 'AZURE_OPENAI_API_KEY is not set in this shell. If no key is saved yet, paste it in Settings → Azure OpenAI.\n'
fi
version=$(plutil -extract CFBundleShortVersionString raw "$app/Contents/Info.plist")
current_pid=$(CLANG_MODULE_CACHE_PATH="$PWD/.build/ModulesCache" swift scripts/quit-for-restart.swift "$app" "$mode")
if [[ -n "$current_pid" ]]; then
    env -u AZURE_OPENAI_API_KEY /usr/bin/open "$app"
    printf 'Screen Assistant %s is already running (PID %s). Use --restart for a new session.\n' "$version" "$current_pid"
else
    # A successful open alone doesn't mean the updated panel appeared.
    receipt=$(mktemp "${TMPDIR:-/tmp}/screen-assistant-launch.XXXXXXXX")
    key_file=
    trap 'rm -f "$receipt" "$key_file"' EXIT
    open_args=(-n --stdout "$receipt")
    # argv and the environment are visible to other processes, and open forwards
    # this shell's environment to the app. Hand over a private file path instead
    # and strip the variable below; the app moves the key to the Keychain and
    # deletes the file.
    if [[ -n "${AZURE_OPENAI_API_KEY:-}" ]]; then
        key_file=$(umask 077; mktemp "${TMPDIR:-/tmp}/screen-assistant-key.XXXXXXXX")
        chmod 600 "$key_file"
        printf '%s' "$AZURE_OPENAI_API_KEY" > "$key_file"
        open_args+=(--env "SCREEN_ASSISTANT_KEY_FILE=$key_file")
    fi
    if ! env -u AZURE_OPENAI_API_KEY /usr/bin/open "${open_args[@]}" "$app" --args "${launch_args[@]}"; then
        printf 'macOS could not open Screen Assistant %s from this session. In Finder, open %s\n' "$version" "$app" >&2
        exit 1
    fi
    # Ten seconds, or three minutes once the app reports that it is waiting for
    # the macOS Keychain prompt that follows a rebuild.
    limit=100
    for ((attempt = 0; attempt < limit; attempt++)); do
        if [[ -s "$receipt" ]]; then
            line=$(tail -n 1 "$receipt")
            if [[ $limit -eq 100 && "$line" == "Screen Assistant $version keychain "* ]]; then
                limit=1800
                printf 'Waiting for the saved API key. If macOS asks about the Keychain, answer the prompt.\n'
            fi
            if [[ "$line" == "Screen Assistant $version blocked "* ]]; then
                printf 'Reading could not start. %s\n' "${line#* blocked * }" >&2
                if [[ "$line" == *"screen access"* ]]; then
                    printf 'In macOS Screen Recording, enable this exact app and reopen it:\n%s\n' "$app" >&2
                fi
                exit 1
            fi
            pid=${line##* }
            if [[ "$line" == "Screen Assistant $version $expected $pid" && "$pid" =~ ^[0-9]+$ ]] && kill -0 "$pid" 2>/dev/null; then
                if [[ "$expected" == reading ]]; then
                    printf 'Screen Assistant %s enabled reading (PID %s). Switch to an allowed app and hover over text.\n' "$version" "$pid"
                else
                    printf 'Screen Assistant %s opened (PID %s). Click Start reading, then switch to an allowed app.\n' "$version" "$pid"
                fi
                exit 0
            fi
        fi
        sleep 0.1
    done
    printf 'Could not confirm startup for Screen Assistant %s. Check the panel and any macOS permission or Keychain prompt.\n' "$version" >&2
    exit 1
fi
