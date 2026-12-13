# dmgbuild settings. Run via scripts/make-dmg.sh, which passes -D app=... -D background=...
import os.path

app = defines["app"]  # noqa: F821
files = [app]
symlinks = {"Applications": "/Applications"}
icon = os.path.join(app, "Contents", "Resources", "AppIcon.icns")
format = "UDZO"
compression_level = 9
filesystem = "HFS+"

background = defines["background"]  # noqa: F821  (a bg@2x.png beside it is picked up for Retina)
window_rect = ((200, 640), (660, 422))
default_view = "icon-view"
show_status_bar = show_tab_view = show_toolbar = show_pathbar = show_sidebar = False
icon_size = 128
text_size = 13
arrange_by = None
# Centres match the arrow in Design/DMGBackground.svg.
icon_locations = {os.path.basename(app): (170, 210), "Applications": (490, 210)}
