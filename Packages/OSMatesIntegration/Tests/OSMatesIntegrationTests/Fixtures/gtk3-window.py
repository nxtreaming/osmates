# A GTK 3 window titled by its argument, with two check buttons and a button, for the Hyprland rows' boxes.
import sys

import gi

gi.require_version("Gtk", "3.0")
from gi.repository import Gtk

window = Gtk.Window(title=sys.argv[1])
box = Gtk.Box(orientation=Gtk.Orientation.VERTICAL, spacing=12)
box.set_border_width(24)
for name in ["Apples", "Pears"]:
    box.add(Gtk.CheckButton(label=name))
box.add(Gtk.Button(label="Done"))
window.add(box)
window.connect("destroy", Gtk.main_quit)
window.show_all()
Gtk.main()
