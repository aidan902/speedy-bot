#!/bin/bash
# Speedy Bot: set up 1Password on this Mac in one command, pasted into Terminal:
#
#     curl -fsSL https://github.com/aidan902/speedy-bot/releases/latest/download/setup-1password.sh | bash
#
#   check only : ... | bash -s -- --check    (downloads and checks, but installs, opens and changes nothing)
#
# It does what Speedy Bot's Set Up 1Password window walks through, and skips whatever is done already:
#   1. 1Password itself: if it is missing, 1Password's own installer is downloaded, its signature checked and opened
#      (it fetches 1Password and puts it in Applications); then you sign in.
#   2. 1Password's command-line tool (op): with Homebrew if this Mac has it, otherwise with 1Password's own
#      installer (signature checked). That one goes into /usr/local/bin, so macOS asks for the Mac's password.
#   3. Opens 1Password's Developer settings and waits until "Integrate with 1Password CLI" is ticked.
#   4. With more than one 1Password account on this Mac, asks which one Speedy Bot should use.
#   5. Installs or updates Speedy Bot if needed (asks first), then opens its Set Up 1Password window.
#
# Nothing here reads a login: the only questions put to 1Password are "can you be reached?" and "which accounts
# are signed in?". Everything downloaded must be signed by AgileBits (1Password's maker, team 2BUA8C4S2C) and
# accepted by macOS, or nothing is installed.
#
# Needs only what ships with macOS (bash 3.2, curl, ditto, codesign, spctl, pkgutil, installer, osascript).
set -euo pipefail

AGILEBITS_TEAM="2BUA8C4S2C"
APP_ZIP_URL="https://downloads.1password.com/mac/1Password.zip"
CLI_VERSION_URL="https://app-updates.agilebits.com/check/1/0/CLI2/en/2.0.0/N"
CLI_FALLBACK_VERSION="2.44.0"
SPEEDYBOT_INSTALLER="https://github.com/aidan902/speedy-bot/releases/latest/download/install.sh"
SPEEDYBOT_MIN_BUILD=20          # the first build that takes --set-1password-account and speedybot://setup-1password

CHECK=0
for arg in "$@"; do
  case "$arg" in
    --check|--dry-run) CHECK=1 ;;
    *) printf 'Unknown option: %s (the only option is --check)\n' "$arg" >&2; exit 2 ;;
  esac
done

say()  { printf '\n==> %s\n' "$*"; }
note() { printf '    %s\n' "$*"; }
die()  { printf '\n1Password is NOT set up yet: %s\n' "$*" >&2; exit 1; }

# Questions go to the keyboard, not to stdin: with "curl ... | bash", stdin is this script.
has_tty() { { : < /dev/tty; } 2>/dev/null; }
ask_yes() {   # ask_yes "Question?"  -> success for yes (Return alone means yes)
  local answer=""
  has_tty || return 1
  printf '    %s [Y/n] ' "$1" > /dev/tty
  read -r answer < /dev/tty || true
  case "$answer" in [Nn]*) return 1 ;; *) return 0 ;; esac
}
wait_for_return() {
  has_tty || die "this step needs you at the keyboard. Run the command in Terminal."
  printf '    %s ' "$1" > /dev/tty
  read -r _ < /dev/tty || true
}

[ "$(uname -s)" = "Darwin" ] || die "this is for macOS."
[ "$(id -u)" != "0" ] || die "run it as yourself, not with sudo (it asks for the password itself when it has to)."

WORK="$(mktemp -d -t speedybot-1password)"
trap 'rm -rf "$WORK"' EXIT

if [ "$CHECK" = 1 ]; then say "Check only: nothing will be installed, opened or changed."; fi

# ------------------------------------------------------------------ 1. 1Password
find_1password() {
  local p
  for p in "/Applications/1Password.app" "$HOME/Applications/1Password.app"; do
    [ -d "$p" ] && { printf '%s\n' "$p"; return 0; }
  done
  return 1
}

# The app is AgileBits' own and macOS accepts it (Developer ID, notarized).
signed_by_agilebits() {
  codesign --verify --deep --strict "$1" 2>/dev/null || return 1
  codesign -dv "$1" 2>&1 | grep -q "^TeamIdentifier=$AGILEBITS_TEAM\$" || return 1
  spctl -a -t exec "$1" 2>/dev/null
}

say "1Password"
if APP="$(find_1password)"; then
  note "Installed: $APP"
else
  note "Not installed. Downloading 1Password's installer..."
  curl -fL --progress-bar -o "$WORK/1Password.zip" "$APP_ZIP_URL" || die "the download from 1Password failed. Check the internet connection and try again."
  mkdir "$WORK/app"
  ditto -x -k "$WORK/1Password.zip" "$WORK/app" || die "the download could not be unpacked."
  INSTALLER="$WORK/app/1Password Installer.app"
  [ -d "$INSTALLER" ] || die "the download did not hold 1Password's installer."
  signed_by_agilebits "$INSTALLER" || die "the installer is not signed by AgileBits, 1Password's maker. Nothing was installed."
  note "Checked: signed by AgileBits and accepted by macOS."
  APP=""
  if [ "$CHECK" = 1 ]; then
    note "(check only: not run)"
  else
    open "$INSTALLER"          # 1Password's own installer: it downloads 1Password and puts it in Applications
    note "1Password's installer is open. Click through it; it puts 1Password in Applications."
    note "Waiting for 1Password... (Ctrl+C stops this)"
    tries=0
    until APP="$(find_1password)" && signed_by_agilebits "$APP"; do
      sleep 3
      tries=$((tries + 1))
      [ "$tries" -lt 200 ] || die "1Password was not installed within 10 minutes. Run this again once it is."
    done
    note "Installed: $APP"
    pgrep -x 1Password >/dev/null 2>&1 || open -a "$APP"
    note "Sign in to your 1Password account in its window."
    wait_for_return "Press Return here once you are signed in and can see your logins..."
  fi
fi
if [ -n "$APP" ] && ! pgrep -x 1Password >/dev/null 2>&1; then
  if [ "$CHECK" = 1 ]; then
    note "Not running. (check only: not opened)"
  else
    note "Opening it..."
    open -a "$APP"
    sleep 3
  fi
fi

# ------------------------------------------------------------------ 2. the command-line tool
find_op() {
  local p
  for p in /opt/homebrew/bin/op /usr/local/bin/op; do    # where Speedy Bot looks for it
    [ -x "$p" ] && { printf '%s\n' "$p"; return 0; }
  done
  return 1
}

install_op_with_installer() {
  local version url sig
  version="$(curl -fsSL -m 20 "$CLI_VERSION_URL" 2>/dev/null | sed -n 's/.*"version":"\([0-9][0-9.]*\)".*/\1/p' || true)"
  [ -n "$version" ] || version="$CLI_FALLBACK_VERSION"
  url="https://cache.agilebits.com/dist/1P/op2/pkg/v$version/op_apple_universal_v$version.pkg"
  note "Downloading 1Password's installer for it (version $version)..."
  curl -fL --progress-bar -o "$WORK/op.pkg" "$url" || die "the download from 1Password failed. Check the internet connection and try again."
  sig="$(pkgutil --check-signature "$WORK/op.pkg" 2>&1 || true)"
  printf '%s\n' "$sig" | grep -q "Developer ID Installer: AgileBits Inc. ($AGILEBITS_TEAM)" \
    || die "the installer is not signed by AgileBits, 1Password's maker. Nothing was installed."
  spctl -a -t install "$WORK/op.pkg" 2>/dev/null || die "macOS does not accept the installer. Nothing was installed."
  note "Checked: signed by AgileBits and accepted by macOS."
  if [ "$CHECK" = 1 ]; then note "(check only: not installed)"; return 0; fi
  note "It goes into /usr/local/bin, so macOS asks for this Mac's password (nothing shows as you type it)."
  sudo installer -pkg "$WORK/op.pkg" -target / >/dev/null || die "1Password's installer did not finish."
}

say "1Password's command-line tool"
if OP="$(find_op)"; then
  note "Installed: $OP ($("$OP" --version 2>/dev/null || echo "version unknown"))"
else
  BREW="$(command -v brew 2>/dev/null || true)"
  for b in /opt/homebrew/bin/brew /usr/local/bin/brew; do
    if [ -z "$BREW" ] && [ -x "$b" ]; then BREW="$b"; fi
  done
  if [ -n "$BREW" ] && [ "$CHECK" = 0 ] && "$BREW" install --cask 1password-cli; then
    note "Installed with Homebrew."
  else
    if [ -n "$BREW" ] && [ "$CHECK" = 0 ]; then note "Homebrew could not install it; using 1Password's own installer instead."; fi
    install_op_with_installer
  fi
  if [ "$CHECK" = 0 ]; then
    OP="$(find_op)" || die "the tool is still not in /usr/local/bin or /opt/homebrew/bin."
    note "Installed: $OP ($("$OP" --version 2>/dev/null || echo "version unknown"))"
  else
    OP=""
  fi
fi

# ------------------------------------------------------------------ 3. let the tool talk to 1Password
# "op whoami" never asks for Touch ID. With the setting on it either names an account, says none has been approved
# yet ("not signed in") or that there are several to choose from; with it off it finds no account at all.
op_reaches_app() {
  local err
  if err="$("$OP" whoami 2>&1 >/dev/null)"; then return 0; fi
  case "$(printf '%s' "$err" | tr '[:upper:]' '[:lower:]')" in
    *"not signed in"*|*"multiple accounts"*) return 0 ;;
  esac
  return 1
}

say "Let the tool talk to 1Password"
if [ -z "$OP" ] || [ -z "$APP" ]; then
  note "Comes after the steps above. (check only)"
elif op_reaches_app; then
  note "On: \"Integrate with 1Password CLI\" is ticked."
elif [ "$CHECK" = 1 ]; then
  note "Not on yet: in 1Password, Settings > Developer > tick \"Integrate with 1Password CLI\"."
else
  open "onepassword://settings/developers"
  note "1Password's Developer settings are open. Tick \"Integrate with 1Password CLI\"."
  note "While you are in Settings, turn on Touch ID under Security too: then one touch approves Speedy Bot."
  note "Waiting for the tick... (Ctrl+C stops this)"
  tries=0
  until op_reaches_app; do
    sleep 2
    tries=$((tries + 1))
    if [ "$tries" = 15 ]; then
      note "Still waiting. 1Password has to be signed in and unlocked, and the box ticked."
      note "If macOS asks whether to let 1Password share data, click Allow."
    fi
    [ "$tries" -lt 150 ] || die "the setting was not turned on within 5 minutes. Run this again once it is."
  done
  note "On."
fi

# ------------------------------------------------------------------ 4. which account
CHOSEN_ACCOUNT=""
if [ -n "$OP" ] && [ -n "$APP" ] && op_reaches_app; then
  accounts="$("$OP" account list --format json 2>/dev/null || echo "[]")"
  # One line per account: id <tab> email <tab> address. (osascript ships with macOS; jq and python may not.)
  rows="$(osascript -l JavaScript -e 'function run(argv) { var a = []; try { a = JSON.parse(argv[0]) } catch (e) {}
    return a.filter(function (x) { return /^[A-Za-z0-9]+$/.test(x.account_uuid || "") })
      .map(function (x) { return x.account_uuid + "\t" + (x.email || "") + "\t" + (x.url || "") }).join("\n") }' "$accounts" 2>/dev/null || true)"
  count="$(printf '%s' "$rows" | grep -c . || true)"
  if [ "$count" -gt 1 ]; then
    say "Which 1Password account has your work logins?"
    printf '%s\n' "$rows" | awk -F '\t' '{ printf "    %d. %s   %s\n", NR, $2, $3 }'
    if [ "$CHECK" = 1 ] || ! has_tty; then
      note "(Choose it in Speedy Bot's Set Up 1Password window.)"
    else
      while :; do
        printf '    Type its number and press Return: ' > /dev/tty
        read -r pick < /dev/tty || pick=""
        case "$pick" in
          ''|*[!0-9]*) ;;
          *) if [ "$pick" -ge 1 ] && [ "$pick" -le "$count" ]; then break; fi ;;
        esac
        note "Type a number from 1 to $count."
      done
      CHOSEN_ACCOUNT="$(printf '%s\n' "$rows" | sed -n "${pick}p" | cut -f1)"
    fi
  fi
fi

# ------------------------------------------------------------------ 5. Speedy Bot
find_speedybot() {
  local p
  for p in "/Applications/Speedy Bot.app" "$HOME/Applications/Speedy Bot.app"; do
    [ -x "$p/Contents/MacOS/Speedy Bot" ] && { printf '%s\n' "$p"; return 0; }
  done
  return 1
}
speedybot_build() { defaults read "$1/Contents/Info" CFBundleVersion 2>/dev/null || echo 0; }

say "Speedy Bot"
SB="$(find_speedybot || true)"
build=0
if [ -n "$SB" ]; then build="$(speedybot_build "$SB")"; fi
case "$build" in ''|*[!0-9]*) build=0 ;; esac
if [ -n "$SB" ] && [ "$build" -ge "$SPEEDYBOT_MIN_BUILD" ]; then
  note "Installed: $SB"
elif [ "$CHECK" = 1 ]; then
  if [ -n "$SB" ]; then note "Out of date: $SB (build $build). (check only: not updated)"; else note "Not installed. (check only: not installed)"; fi
else
  if [ -n "$SB" ]; then q="Speedy Bot is out of date. Update it now?"; else q="Speedy Bot is not installed. Install it now?"; fi
  if ask_yes "$q"; then
    curl -fsSL "$SPEEDYBOT_INSTALLER" | bash || die "Speedy Bot's installer did not finish (1Password itself is set up)."
    SB="$(find_speedybot || true)"
    if [ -n "$SB" ]; then build="$(speedybot_build "$SB")"; fi
  else
    note "Skipped. Install it later with:"
    note "curl -fsSL $SPEEDYBOT_INSTALLER | bash"
  fi
fi

if [ -n "$SB" ] && [ "$build" -ge "$SPEEDYBOT_MIN_BUILD" ] && [ "$CHECK" = 0 ]; then
  if [ -n "$CHOSEN_ACCOUNT" ]; then
    "$SB/Contents/MacOS/Speedy Bot" --set-1password-account "$CHOSEN_ACCOUNT" >/dev/null && note "Speedy Bot will use that account."
  fi
  open "speedybot://setup-1password"
  note "Speedy Bot's Set Up 1Password window is open: the steps above should all be ticked."
fi

if [ "$CHECK" = 1 ]; then
  say "Check finished. Nothing was changed."
else
  say "Done."
  note "In a ScreenConnect session, press Control+Space and pick a login."
  note "The first time, 1Password asks you to approve Speedy Bot with Touch ID or your password."
fi
