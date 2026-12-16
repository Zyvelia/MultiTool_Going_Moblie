#!/usr/bin/env python3
"""Info.plist patches for the mobile app (CI scaffolds ios/ each run).

The audio background mode is required for iOS Lock Screen and Control Center
media controls to remain active while the app is backgrounded.
"""
from __future__ import annotations

from pathlib import Path
import plistlib

ROOT = Path(__file__).resolve().parent.parent
PLIST = ROOT / "ios/Runner/Info.plist"


def _insert_after_dict_open(text: str, block: str) -> str:
    needle = "<dict>\n"
    if block.strip() in text:
        return text
    if needle not in text:
        raise SystemExit(f"Could not patch {PLIST}")
    return text.replace(needle, needle + block, 1)


def main() -> None:
    if not PLIST.is_file():
        raise SystemExit(f"{PLIST} missing — run flutter create first")

    text = PLIST.read_text(encoding="utf-8")

    text = _insert_after_dict_open(
        text,
        "\t<key>UIBackgroundModes</key>\n"
        "\t<array>\n"
        "\t\t<string>audio</string>\n"
        "\t</array>\n",
    )

    text = _insert_after_dict_open(
        text,
        "\t<key>NSLocalNetworkUsageDescription</key>\n"
        "\t<string>Used for Wake-on-LAN to your PC, printers on your Wi-Fi, and other local network features.</string>\n"
        "\t<key>NSBonjourServices</key>\n"
        "\t<array>\n"
        "\t\t<string>_ipp._tcp</string>\n"
        "\t\t<string>_ipps._tcp</string>\n"
        "\t</array>\n",
    )

    text = _insert_after_dict_open(
        text,
        "\t<key>NSPhotoLibraryAddUsageDescription</key>\n"
        "\t<string>Save photos and videos received from your PC via Quick Send.</string>\n"
        "\t<key>NSPhotoLibraryUsageDescription</key>\n"
        "\t<string>Pick photos to send to your PC via Quick Send.</string>\n",
    )

    text = _insert_after_dict_open(
        text,
        "\t<key>NSCameraUsageDescription</key>\n"
        "\t<string>Scan a one-time ZMT desktop pairing QR code.</string>\n",
    )

    config = plistlib.loads(text.encode("utf-8"))
    background_modes = config.setdefault("UIBackgroundModes", [])
    if "audio" not in background_modes:
        background_modes.append("audio")
    config["FlutterDeepLinkingEnabled"] = False
    config.setdefault("NSAppTransportSecurity", {})["NSAllowsLocalNetworking"] = True
    url_types = config.setdefault("CFBundleURLTypes", [])
    if not any("zmtremote" in item.get("CFBundleURLSchemes", []) for item in url_types):
        url_types.append({"CFBundleURLName": "com.zsmultitool.mobilelink",
                          "CFBundleURLSchemes": ["zmtremote"]})
    PLIST.write_bytes(plistlib.dumps(config, sort_keys=False))
    print(f"Patched {PLIST}")


if __name__ == "__main__":
    main()
