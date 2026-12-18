#!/bin/bash
# Run from the repository root: /bin/bash Tests/scripts/make-dmg.sh
# Exercise Scripts/make-dmg.sh with fixture bundles and only allowlisted tools on
# PATH. codesign and hdiutil are stand-ins: no keychain, no real disk image.
set -euo pipefail
export PATH=/bin:/usr/bin
cd "$(dirname "$0")/../.."
sandbox=$(mktemp -d "${TMPDIR:-/tmp}/dictation-dmg.XXXXXX")
trap 'rm -rf "$sandbox"' EXIT
mkdir -p "$sandbox/bin" "$sandbox/Scripts"
cp Scripts/make-dmg.sh "$sandbox/Scripts/"
cd "$sandbox"
for tool in bash dirname cat chmod grep mkdir rm mktemp ls ln readlink ditto plutil shasum; do
  ln -s "$(type -P "$tool")" "bin/$tool"
done
cat > bin/shim <<'SHIM'
#!/bin/bash
set -eu
case ${0##*/} in
  codesign)
    [[ $# == 4 && $1 == --verify && $2 == --deep && $3 == --strict && -d $4 ]] || exit 2
    : > "$HOME/verified"
    if [[ $scenario == unsigned ]]; then
      echo "$4: code object is not signed at all" >&2
      exit 1
    fi ;;
  hdiutil)
    case $1 in
      create)
        shift
        vol= src= format= fs= overwrite=
        while (( $# > 1 )); do
          case $1 in
            -volname) vol=$2; shift 2 ;;
            -srcfolder) src=$2; shift 2 ;;
            -format) format=$2; shift 2 ;;
            -fs) fs=$2; shift 2 ;;
            -ov) overwrite=1; shift ;;
            *) exit 2 ;;
          esac
        done
        [[ $vol == "Voice Dictation" && $format == UDZO && $fs == HFS+ && $overwrite == 1 && -d $src ]] || exit 2
        echo "$src" > "$HOME/stage-dir"
        (cd "$src" && ls -A) > "$HOME/stage-entries"
        if [[ -L $src/Applications ]]; then readlink "$src/Applications" > "$HOME/stage-link"; fi
        if [[ -x $src/VoiceDictation.app/Contents/MacOS/VoiceDictation && ! -L $src/VoiceDictation.app ]]; then
          : > "$HOME/stage-app"
        fi
        echo "$1" > "$HOME/created"
        echo "fake image" > "$1" ;;
      verify)
        [[ $# == 2 && -f $2 ]] || exit 2
        : > "$HOME/image-verified"
        [[ $scenario != verify-error ]] || exit 1 ;;
      *) exit 2 ;;
    esac ;;
  *) exit 2 ;;
esac
SHIM
chmod +x bin/shim
for tool in codesign hdiutil; do
  ln -s shim "bin/$tool"
done
export PATH="$sandbox/bin" TMPDIR="$sandbox" scenario

# make_app <dir> <version or empty to omit the key>
make_app() {
  mkdir -p "$1/Contents/MacOS"
  : > "$1/Contents/MacOS/VoiceDictation"
  chmod +x "$1/Contents/MacOS/VoiceDictation"
  {
    echo '<?xml version="1.0" encoding="UTF-8"?>'
    echo '<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">'
    echo '<plist version="1.0"><dict><key>CFBundleIdentifier</key><string>com.example.Dictation</string>'
    if [[ -n $2 ]]; then echo "<key>CFBundleShortVersionString</key><string>$2</string>"; fi
    echo '</dict></plist>'
  } > "$1/Contents/Info.plist"
}

# Shared checks for a successful run: one image named after the bundle version,
# built from a stage that held exactly the app and an Applications link.
check_success() {
  local dmg=$1
  [[ $status == 0 && -e verified && -e image-verified && -f $dmg ]] || return 1
  [[ $(<created) == "$dmg" ]] || return 1
  [[ $(<stage-entries) == "$(printf '%s\n' Applications VoiceDictation.app)" ]] || return 1
  [[ $(<stage-link) == /Applications && -e stage-app ]] || return 1
  [[ ! -e $(<stage-dir) ]] || return 1
  grep -Eq "^[0-9a-f]{64}  $dmg\$" output
}

check() {
  case $scenario in
    explicit) check_success "$HOME/out dir/VoiceDictation-2.3.4.dmg" ;;
    default) check_success "$sandbox/build/VoiceDictation-1.0.0.dmg" ;;
    unsigned)
      [[ $status != 0 && -e verified && ! -e created ]] && ! compgen -G "$HOME/out dir/*.dmg" >/dev/null &&
        grep -q 'unsigned or its signature is invalid' output ;;
    missing-app) [[ $status != 0 && ! -e verified && ! -e created ]] ;;
    missing-version|bad-version) [[ $status != 0 && ! -e created ]] && grep -q CFBundleShortVersionString output ;;
    verify-error)
      [[ $status != 0 && -e image-verified && ! -e "$HOME/out dir/VoiceDictation-2.3.4.dmg" ]] &&
        [[ ! -e $(<stage-dir) ]] ;;
  esac
}

failures=0
for scenario in explicit default unsigned missing-app missing-version bad-version verify-error; do
  export HOME="$sandbox/$scenario"
  mkdir -p "$HOME"
  args=("$HOME/in/VoiceDictation.app" "$HOME/out dir")
  case $scenario in
    default) make_app "$sandbox/build/VoiceDictation.app" 1.0.0; args=() ;;
    missing-app) ;;
    missing-version) make_app "${args[0]}" "" ;;
    bad-version) make_app "${args[0]}" "1.0/../../x" ;;
    *) make_app "${args[0]}" 2.3.4 ;;
  esac
  status=0
  /bin/bash Scripts/make-dmg.sh ${args[@]+"${args[@]}"} > "$HOME/output" 2>&1 || status=$?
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
echo "DMG script tests: $failures failed (Bash $BASH_VERSION)"
exit "$failures"
