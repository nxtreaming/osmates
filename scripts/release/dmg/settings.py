# dmgbuild's settings for the release's disk image (ADR-0213). dmg.sh passes the app and the background as defines.
import os.path
import plistlib
import struct

app = defines["app"]
background = defines["background"]

# A PNG's width and height are the first fields of its IHDR chunk.
with open(background, "rb") as file:
    width, height = struct.unpack(">II", file.read(24)[16:24])
with open(os.path.join(app, "Contents/Info.plist"), "rb") as file:
    icon_file = plistlib.load(file)["CFBundleIconFile"]

format = "ULFO"
filesystem = "APFS"
files = [app]
symlinks = {"Applications": "/Applications"}
# The icon Xcode compiled from Icon/OSMates.icon into the app.
icon = os.path.join(app, "Contents/Resources", icon_file if icon_file.endswith(".icns") else icon_file + ".icns")

# The frame is the background's size; Finder keeps a window on the screen it opens on.
window_rect = ((180, 400), (width, height))
default_view = "icon-view"
show_toolbar = False
show_sidebar = False
show_pathbar = False
show_status_bar = False
show_tab_view = False
icon_size = 128
text_size = 14
# The places background.svg draws the arrow between.
icon_locations = {
    "OSMates.app": (160, 199),
    "Applications": (480, 199),
}
