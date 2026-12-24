# Window layout for dmgbuild. Paths come from build-dmg.sh.
import os

root = defines["root"]
app = defines["app"]

format = "UDZO"
files = [app]
for source, name in [("LICENSE", "LICENSE.txt"), ("PRIVACY.md", "Privacy Policy.md"),
                     ("THIRD_PARTY_NOTICES.md", "Third-Party Notices.md"),
                     ("ThirdPartyLicenses", "Third-Party Licenses")]:
    files.append((os.path.join(root, source), "Licenses/" + name))
symlinks = {"Applications": "/Applications"}
icon = os.path.join(app, "Contents/Resources/new_icon.icns")

background = os.path.join(root, "Tools/dmg/background.tiff")
window_rect = ((200, 200), (660, 480))
default_view = "icon-view"
show_status_bar = False
show_tab_view = False
show_toolbar = False
show_pathbar = False
show_sidebar = False
arrange_by = None
icon_size = 128
text_size = 12
# The licenses sit below the visible part of the window.
icon_locations = {
    "Wallpaper Silicon.app": (170, 180),
    "Applications": (490, 180),
    "Licenses": (330, 620),
    # Only seen by people who show hidden files.
    ".background.tiff": (90, 900),
    ".VolumeIcon.icns": (250, 900),
    ".DS_Store": (410, 900),
    ".fseventsd": (570, 900),
}
# hide_extensions would add Finder information to the app, and its signature would no longer verify.
