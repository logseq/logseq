#!/bin/bash
# Exercise the Linux installer offline with the native tar.gz bundle layout.
set -euo pipefail

installer=$(cd "$(dirname "$0")" && pwd)/install-linux.sh
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
cd "$work"
export HOME="$work/home"
export PATH="$HOME/.local/bin:$PATH"
mkdir -p "$HOME/.local/bin"

make_bundle() {
    local name=$1 output=$2 archive=$3
    mkdir -p "$name/logseq-native/bin" "$name/logseq-native/Resources/icons"
    printf '#!/bin/sh\necho %s\n' "$output" > "$name/logseq-native/bin/LogseqNative"
    chmod +x "$name/logseq-native/bin/LogseqNative"
    printf 'png' > "$name/logseq-native/Resources/icons/logseq.png"
    tar -czf "$archive" -C "$name" logseq-native
}

make_bundle nightly nightly nightly.tar.gz
make_bundle beta beta beta.tar.gz

uname() { echo x86_64; }
curl() {
    [[ "${!#}" == 'https://api.github.com/repos/logseq/logseq/releases?per_page=100' ]] || return 1
    echo '[{"tag_name":"native-nightly-2.0.4-1760000000","assets":[{"name":"Logseq-linux-x64-native-nightly-2.0.4-1760000000.tar.gz","browser_download_url":"https://github.com/logseq/logseq/releases/download/native-nightly-2.0.4-1760000000/Logseq-linux-x64-native-nightly-2.0.4-1760000000.tar.gz"}]}]'
}
wget() {
    case "${!#}" in
        */native-nightly-2.0.4-1760000000/Logseq-linux-x64-native-nightly-2.0.4-1760000000.tar.gz) cp "$work/nightly.tar.gz" logseq.tar.gz ;;
        */native-beta-2.0.4-1760000000/Logseq-linux-x64-native-beta-2.0.4-1760000000.tar.gz) cp "$work/beta.tar.gz" logseq.tar.gz ;;
        *) return 1 ;;
    esac
}
export work
export -f uname curl wget

mkdir 'custom prefix'
touch 'custom prefix/keep'
install_version() {
    bash "$installer" "$1" --user --prefix 'custom prefix'
    [[ -f 'custom prefix/keep' ]]
    grep -Fxq "Exec=\"$HOME/.local/bin/logseq\" %U" "$HOME/.local/share/applications/logseq.desktop"
    grep -Fxq "StartupWMClass=LogseqNative" "$HOME/.local/share/applications/logseq.desktop"
}

install_version nightly
[[ $(logseq) == nightly ]]
link=$(readlink "$HOME/.local/bin/logseq")
[[ "$link" == "$work/custom prefix/logseq-desktop/bin/LogseqNative" ]]
[[ -f 'custom prefix/logseq-desktop/.logseq-installed' ]]
[[ -f 'custom prefix/logseq-desktop/Resources/icons/logseq.png' ]]
[[ -f "$HOME/.local/share/icons/hicolor/512x512/apps/logseq.png" ]]

install_version native-beta-2.0.4-1760000000
[[ $(logseq) == beta ]]
link=$(readlink "$HOME/.local/bin/logseq")
[[ "$link" == "$work/custom prefix/logseq-desktop/bin/LogseqNative" ]]

# An existing directory without the installer's marker belongs to the user.
mkdir -p other/logseq-desktop
touch other/logseq-desktop/keep
if bash "$installer" nightly --user --prefix other; then
    echo "Unexpectedly replaced an unmanaged directory" >&2
    exit 1
fi
[[ -f other/logseq-desktop/keep && $(logseq) == beta ]]
