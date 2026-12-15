#!/bin/bash
# Run from the repository root: /bin/bash Tests/scripts/install.sh
# Exercise the full scripts with a private HOME, fake Applications and only
# allowlisted tools on PATH. Never sign, query real processes or open an app.
set -euo pipefail
export PATH=/bin:/usr/bin
cd "$(dirname "$0")/../.."
sandbox=$(mktemp -d "${TMPDIR:-/tmp}/dictation.XXXXXX")
trap 'rm -rf "$sandbox"' EXIT
mkdir -p "$sandbox/bin" "$sandbox/Scripts" "$sandbox/Resources"
cp Scripts/build-app.sh "$sandbox/Scripts/"
# Redirect the absolute destination only in the disposable installer.
sed "s|/Applications|\$INSTALL_DIR|g" Scripts/install.sh > "$sandbox/Scripts/install.sh"
cd "$sandbox"
touch Resources/Info.plist Resources/AppIcon.icns bin/VoiceDictation
chmod +x bin/VoiceDictation
for tool in bash dirname cp mkdir rm mktemp cat grep head awk sed seq; do
  ln -s "$(type -P "$tool")" "bin/$tool"
done
cat > bin/shim <<'SHIM'
#!/bin/bash
set -eu
case ${0##*/} in
  uname) echo Darwin ;;
  swift) echo "$PATH" ;;
  security)
    case $1 in
      find-identity)
        [[ $scenario != create-read-error ]] || exit 1
        echo '1) ABC123 "VoiceDictation Self-Signed"' ;;
      list-keychains)
        if [[ ${4:-} == -s ]]; then
          shift 4
          printf '%s\n' "$@" > "$HOME/updated"
          [[ $scenario != update-error ]] || exit 1
        else
          case $scenario in
            *read-error) exit 1 ;;
            already-listed) printf '    "%s"\n' "$keychain" ;;
            empty) exit 0 ;;
            *) printf '    "%s"\n' "$HOME/First.keychain-db" "$HOME/Work Keys.keychain-db" ;;
          esac
        fi ;;
    esac ;;
  codesign)
    if [[ $1 == --verify ]]; then
      [[ $2 == --deep && $3 == --strict && $4 == "$INSTALL_DIR/"* && -f $4/Contents/MacOS/VoiceDictation ]] || exit 2
      if [[ $4 != "$app" && ! -e $HOME/quit ]]; then : > "$HOME/staged"; fi
      : > "$HOME/verified"
      [[ $scenario != verify-error ]] || exit 1
    else
      : > "$HOME/signed"
      [[ $scenario != sign-error ]] || exit 1
    fi ;;
  ditto)
    [[ $scenario != copy-error ]] || exit 1
    cp -R "$1" "$2" ;;
  osascript) : > "$HOME/quit" ;;
  pgrep)
    : > "$HOME/polled"
    [[ $scenario != process-error ]] || exit 2
    [[ $scenario == still-running ]] || exit 1 ;;
  mv)
    if [[ $1 == "$app" ]]; then : > "$HOME/moved"; fi
    if [[ $2 == "$app" && ( $scenario == restore-error ||
          ( $scenario == swap-error && -f $1/Contents/MacOS/VoiceDictation ) ) ]]; then
      : > "$HOME/swap-failed"
      exit 1
    fi
    /bin/mv "$@" ;;
  open) [[ $1 == "$app" ]] && : > "$HOME/opened" ;;
  xcode-select|sleep|curl) exit 0 ;;
  *) exit 2 ;;
esac
SHIM
chmod +x bin/shim
for tool in security codesign ditto pgrep osascript open mv swift uname xcode-select sleep curl; do
  ln -s shim "bin/$tool"
done
export PATH="$sandbox/bin" TMPDIR="$sandbox" scenario

check() {
  case $scenario in
    spaces|empty|already-listed|update|fresh)
      [[ $status == 0 && -e opened && -e verified && -x $app/Contents/MacOS/VoiceDictation && ! -e $app/old ]] || return 1 ;;
    restore-error)
      [[ $status != 0 && ! -e opened && -e swap-failed ]] && grep -q 'previous app' output &&
        compgen -G "$INSTALL_DIR/.*/*.app/old" >/dev/null
      return ;;
    *)
      [[ $status != 0 && ! -e opened && -f $app/old ]] || return 1
      [[ $scenario == swap-error || ! -e moved ]] || return 1 ;;
  esac
  # No staged or backup bundle should remain after successful cleanup.
  if compgen -G "$INSTALL_DIR/.[!.]*" >/dev/null; then return 1; fi
  case $scenario in
    spaces) [[ $(<updated) == "$(printf '%s\n' "$HOME/First.keychain-db" "$HOME/Work Keys.keychain-db" "$keychain")" ]] ;;
    empty) [[ $(<updated) == "$keychain" ]] ;;
    already-listed) [[ ! -e updated ]] ;;
    *read-error) [[ ! -e updated && ! -e signed ]] && grep -qi 'read.*keychain' output ;;
    update-error) [[ -e updated && ! -e signed ]] && grep -qi 'update.*keychain' output ;;
    sign-error|copy-error) [[ -e signed && ! -e quit ]] ;;
    verify-error) [[ -e verified && ! -e quit ]] ;;
    still-running|process-error) [[ -e verified && -e quit && -e polled ]] ;;
    update) [[ -e staged && -e quit ]] ;;
    swap-error) [[ -e swap-failed ]] ;;
  esac
}

failures=0
for scenario in spaces empty already-listed read-error create-read-error update-error sign-error \
                copy-error verify-error still-running process-error swap-error restore-error update fresh; do
  export HOME="$sandbox/$scenario" INSTALL_DIR="$sandbox/$scenario/Applications"
  export app="$INSTALL_DIR/VoiceDictation.app" keychain="$HOME/Library/Keychains/voicedictation-signing.keychain-db"
  mkdir -p "$INSTALL_DIR"
  if [[ $scenario != fresh ]]; then mkdir "$app"; : > "$app/old"; fi
  status=0
  /bin/bash Scripts/install.sh > "$HOME/output" 2>&1 || status=$?
  cd "$HOME"
  if check; then
    echo "PASS $scenario"
  else
    echo "FAIL $scenario (exit $status)"
    cat output
    failures=$((failures + 1))
  fi
  cd "$sandbox"
done
echo "Script tests: $failures failed (Bash $BASH_VERSION)"
exit "$failures"
