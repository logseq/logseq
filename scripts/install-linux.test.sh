#!/bin/bash
# Exercise the Linux installer offline with both published archive layouts.
set -euo pipefail

installer=$(cd "$(dirname "$0")" && pwd)/install-linux.sh
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
cd "$work"
export HOME="$work/home"
export PATH="$HOME/.local/bin:$PATH"
mkdir -p "$HOME/.local/bin" nightly/resources legacy/Logseq-linux-x64/resources/app
touch nightly/resources/app.asar legacy/Logseq-linux-x64/resources/app/package.json
printf '#!/bin/sh\necho nightly\n' > nightly/logseq
printf '#!/bin/sh\necho legacy\n' > legacy/Logseq-linux-x64/Logseq
(cd nightly && zip -qr ../nightly.zip .)
(cd legacy && zip -qr ../legacy.zip .)

uname() { echo x86_64; }
curl() {
    [[ "${!#}" == https://api.github.com/repos/logseq/logseq/releases/tags/nightly ]] || return 1
    echo '{"browser_download_url":"https://github.com/logseq/logseq/releases/download/nightly/Logseq-linux-x86_64-2.0.4-alpha%2Bnightly.zip"}'
}
wget() {
    case "${!#}" in
        */nightly/Logseq-linux-x86_64-2.0.4-alpha%2Bnightly.zip) cp "$work/nightly.zip" logseq.zip ;;
        */0.10.14/Logseq-linux-x64-0.10.14.zip) cp "$work/legacy.zip" logseq.zip ;;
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
}

install_version nightly
[[ $(logseq) == nightly ]]
app=$(dirname "$(readlink "$HOME/.local/bin/logseq")")
[[ "$app" == "$work/custom prefix/"* && -f "$app/resources/app.asar" ]]

install_version 0.10.14
[[ $(logseq) == legacy ]]
app=$(dirname "$(readlink "$HOME/.local/bin/logseq")")
[[ -f "$app/resources/app/package.json" && ! -e "$app/resources/app.asar" ]]

# An existing directory without the installer's marker belongs to the user.
mkdir -p other/logseq-desktop
touch other/logseq-desktop/keep
if bash "$installer" nightly --user --prefix other; then
    echo "Unexpectedly replaced an unmanaged directory" >&2
    exit 1
fi
[[ -f other/logseq-desktop/keep && $(logseq) == legacy ]]
