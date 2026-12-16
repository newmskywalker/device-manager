#!/bin/zsh
# Builds dmctl and installs it, with the scrcpy server it streams Android phones through, so `dmctl` is on the PATH.
#
#   Scripts/install-dmctl.sh                 # into ~/.local (dmctl in ~/.local/bin)
#   Scripts/install-dmctl.sh /usr/local      # or another prefix (may need sudo)
#   Scripts/install-dmctl.sh --uninstall [prefix]
#
# Files go in <prefix>/libexec/device-manager, and <prefix>/bin/dmctl links to them.
set -euo pipefail

uninstall=false
if [[ "${1:-}" == "--uninstall" ]]; then uninstall=true; shift; fi
prefix="${1:-$HOME/.local}"
libexec="$prefix/libexec/device-manager"
bin="$prefix/bin"

if $uninstall; then
    rm -f "$bin/dmctl"
    rm -rf "$libexec"
    echo "Removed dmctl from $prefix"
    exit 0
fi

root="$(cd "$(dirname "$0")/.." && pwd)"
cd "$root"
swift build -c release --product dmctl
mkdir -p "$libexec" "$bin"
install -m 755 .build/release/dmctl "$libexec/dmctl"
install -m 644 Resources/scrcpy-server Resources/scrcpy-LICENSE LICENSE "$libexec/"
ln -sf "$libexec/dmctl" "$bin/dmctl"
echo "Installed $bin/dmctl"

case ":$PATH:" in
    *":$bin:"*) ;;
    *) echo "$bin isn't on your PATH. Add it, for example: echo 'export PATH=\"$bin:\$PATH\"' >> ~/.zprofile" ;;
esac
