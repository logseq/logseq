"""Sign a notarized Native zip and its architecture-specific Sparkle feed."""

import os
from pathlib import Path
import plistlib
import subprocess
import sys
from xml.etree import ElementTree as ET

SPARKLE = "http://www.andymatuschak.org/xml-namespaces/sparkle"
ET.register_namespace("sparkle", SPARKLE)


def main(app, archive, tag):
    info = plistlib.loads((app / "Contents/Info.plist").read_bytes())
    version = info["CFBundleShortVersionString"]
    build = info["CFBundleVersion"]
    feed = archive.parent / info["SUFeedURL"].split("/")[-1]
    signer = Path(__file__).resolve().parents[1] / "_build/sparkle"
    from build import SPARKLE_VERSION
    tool = signer / SPARKLE_VERSION / "bin/sign_update"
    key = os.environ.pop("LOGSEQ_NATIVE_SPARKLE_PRIVATE_KEY", None)
    args = [tool, "--ed-key-file", "-"] if key else [tool, "--account", info["CFBundleIdentifier"]]

    def sign(*options):
        return subprocess.check_output([*args, *options], text=True, input=key).strip()

    signature = sign("-p", archive)
    # A replacement CI secret must match the key embedded in installed apps.
    subprocess.run(["xcrun", "swift", "-", info["SUPublicEDKey"], signature, archive],
                   check=True, text=True, input="""
import CryptoKit
import Foundation
let args = CommandLine.arguments
let key = try Curve25519.Signing.PublicKey(rawRepresentation: Data(base64Encoded: args[1])!)
let archive = try Data(contentsOf: URL(fileURLWithPath: args[3]), options: .mappedIfSafe)
guard key.isValidSignature(Data(base64Encoded: args[2])!, for: archive) else {
    FileHandle.standardError.write(Data("Sparkle public key mismatch".utf8))
    exit(1)
}
""")
    rss = ET.Element("rss", version="2.0")
    channel = ET.SubElement(rss, "channel")
    ET.SubElement(channel, "title").text = "Logseq Native"
    ET.SubElement(channel, f"{{{SPARKLE}}}bundleIdentifier").text = info["CFBundleIdentifier"]
    item = ET.SubElement(channel, "item")
    ET.SubElement(item, "title").text = f"Logseq Native {version} ({build})"
    for field, value in [("version", build), ("shortVersionString", version),
                         ("minimumSystemVersion", info["LSMinimumSystemVersion"])]:
        ET.SubElement(item, f"{{{SPARKLE}}}{field}").text = value
    ET.SubElement(item, "enclosure", {
        "url": f"https://github.com/logseq/logseq/releases/download/{tag}/{archive.name}",
        "length": str(archive.stat().st_size), "type": "application/octet-stream",
        f"{{{SPARKLE}}}edSignature": signature,
    })
    ET.ElementTree(rss).write(feed, encoding="utf-8", xml_declaration=True)
    sign(feed)
    sign("--verify", feed)


if __name__ == "__main__":
    main(Path(sys.argv[1]), Path(sys.argv[2]), sys.argv[3])
