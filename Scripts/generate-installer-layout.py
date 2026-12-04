#!/usr/bin/env python3
"""Write the Finder view; resolve any guide image on the mounted volume."""
import argparse
from pathlib import Path

from ds_store import DSStore
from mac_alias import ALIAS_EJECTABLE_DISK, Alias


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("output")
    parser.add_argument("--background", type=Path)
    args = parser.parse_args()

    # Finder stores icon locations relative to the visible icon view, while
    # WindowBounds is a screen rectangle in points. No host path is embedded.
    with DSStore.open(args.output, "w+") as store:
        store["."]["bwsp"] = {
            "WindowBounds": "{{180, 180}, {560, 290}}",
            "ShowSidebar": False,
            "ShowToolbar": False,
            "ShowStatusBar": False,
            "ShowPathbar": False,
            "ShowTabView": False,
            "ContainerShowSidebar": False,
        }
        store["."]["icvl"] = ("type", "icnv")
        store["."]["vSrn"] = ("long", 1)
        view_options = {
            "viewOptionsVersion": 1,
            "arrangeBy": "none",
            "iconSize": 96.0,
            "textSize": 13.0,
            "gridSpacing": 90.0,
            "gridOffsetX": 0.0,
            "gridOffsetY": 0.0,
            "scrollPositionX": 0.0,
            "scrollPositionY": 0.0,
            "labelOnBottom": True,
            "showIconPreview": True,
            "showItemInfo": False,
            "backgroundType": 0,
        }
        # Finder resolves this alias by the final volume and file identity,
        # not by the packager's temporary mount path.
        if args.background:
            alias = Alias.for_file(str(args.background.resolve()))
            alias.volume.posix_path = f"/Volumes/{alias.volume.name}"
            alias.volume.disk_type = ALIAS_EJECTABLE_DISK
            alias.target.folder_name = None
            view_options["backgroundType"] = 2
            view_options["backgroundImageAlias"] = alias.to_bytes()
            view_options.update(backgroundColorRed=1.0, backgroundColorGreen=1.0, backgroundColorBlue=1.0)
        store["."]["icvp"] = view_options
        store["TokenViewer.app"]["Iloc"] = (145, 115)
        store["Applications"]["Iloc"] = (415, 115)


if __name__ == "__main__":
    main()
