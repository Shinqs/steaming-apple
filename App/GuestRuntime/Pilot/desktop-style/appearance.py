"""Edit the running Plasma desktop and display the values it returns."""

import json
import os
from pathlib import Path
import stat
import subprocess
import tempfile
from threading import Thread

import gi

gi.require_version("Gtk", "3.0")
gi.require_version("Gdk", "3.0")
gi.require_version("GdkPixbuf", "2.0")
from gi.repository import Gdk, GdkPixbuf, Gio, GLib, Gtk


OPTIONS = {
    "location": ("Position", {"bottom": "Unten", "top": "Oben", "left": "Links", "right": "Rechts"}),
    "lengthMode": ("Länge", {"fit": "Kompakt", "fill": "Ganze Bildschirmkante", "custom": "Benutzerdefiniert"}),
    "opacity": ("Material", {"translucent": "Glas", "adaptive": "Automatisch", "opaque": "Deckend"}),
    "hiding": ("Sichtbarkeit", {"none": "Immer sichtbar", "autohide": "Automatisch ausblenden",
                                "dodgewindows": "Fenstern ausweichen"}),
}
POSITIONS = OPTIONS["location"][1]
WALLPAPERS = {
    "steaming-blue-hour": "Blaue Stunde",
    "steaming-pine-mist": "Nebelwald",
    "steaming-ember-coast": "Abendküste",
}
WALLPAPER_ROOT = Path("/usr/local/share/wallpapers")
SCRIPT = Path(__file__).with_suffix(".js")
UNTURNED_LAUNCHER = Path("/run/steaming-lab/alpine/diagnostics/unturned-venus/launch.sh")
UNTURNED_LAYER = Path("/usr/lib/libMangoHud.so")
UNTURNED_FPS = Path.home() / ".config/steaming-apple/unturned-fps"
UNTURNED_LIMIT_HELPER = UNTURNED_LAUNCHER.with_name("allow-75.py")
UNTURNED_LIMIT_75 = UNTURNED_FPS.with_name("unturned-limit-75")
UNTURNED_LIMIT_VALUE = b"75\n"

CSS = b"""
.appearance, .appearance viewport, .appearance-header { background: #141c2b; color: #e8f0fc; }
.appearance-header { box-shadow: none; border: 0; padding: 3px 14px; }
.section { font-size: 15px; font-weight: 700; color: #e8f0fc; }
.appearance-row { border-bottom: 1px solid #29364a; }
.appearance-panel { background: #1c2739; border: 1px solid #33425a; border-radius: 12px; }
.appearance button { background-image: none; background-color: #273750; color: #edf4ff;
    border: 1px solid #405672; border-radius: 8px; padding: 5px 10px; text-shadow: none; box-shadow: none; }
.appearance button:hover { background-color: #354c6d; }
.appearance button:disabled { background-color: #222d3f; color: #9daec6; border-color: #34425a; }
.appearance button.primary { background-color: #315e9d; color: #f0f6ff; }
.appearance button.primary:hover { background-color: #3c72bb; }
.appearance button.primary:disabled { background-color: #222d3f; color: #9daec6; }
.appearance button.wallpaper { padding: 5px; }
.appearance button.wallpaper.selected { border-color: #9cc9ff; background-color: #334d72; }
.status { color: #a7bdd9; }
.status.error { color: #ffbea9; }
"""


def unturned_setting_enabled(marker):
    if marker != UNTURNED_LIMIT_75:
        return marker.is_file()
    try:
        if marker.parent.resolve() != marker.parent:
            return False
        descriptor = os.open(marker, os.O_RDONLY | os.O_CLOEXEC | os.O_NOFOLLOW | os.O_NONBLOCK)
        with os.fdopen(descriptor, "rb") as record:
            info = os.fstat(record.fileno())
            return (stat.S_ISREG(info.st_mode) and info.st_uid == os.getuid() and info.st_nlink == 1
                    and stat.S_IMODE(info.st_mode) == 0o600 and info.st_size == len(UNTURNED_LIMIT_VALUE)
                    and record.read(len(UNTURNED_LIMIT_VALUE) + 1) == UNTURNED_LIMIT_VALUE)
    except (OSError, RuntimeError):
        return False


def save_unturned_setting(marker, enabled):
    limit = marker == UNTURNED_LIMIT_75
    if limit and marker.parent.resolve() != marker.parent:
        raise OSError("Unturned settings directory is a symbolic link.")
    if not enabled:
        marker.unlink(missing_ok=True)
        return
    marker.parent.mkdir(parents=True, mode=0o700, exist_ok=True)
    if not limit:
        marker.touch()
        return
    if os.path.lexists(marker):
        if not unturned_setting_enabled(marker):
            raise OSError("Unexpected existing Unturned frame-limit marker.")
        return
    with tempfile.NamedTemporaryFile(dir=marker.parent, prefix=".unturned-limit-", delete=False) as record:
        temporary = Path(record.name)
        try:
            record.write(UNTURNED_LIMIT_VALUE)
            record.flush()
            temporary.replace(marker)
        finally:
            temporary.unlink(missing_ok=True)


def shell_state(payload):
    source = SCRIPT.read_text(encoding="utf-8")
    invocation = "\nprint(JSON.stringify(customizeDesktop(" + json.dumps(payload) + ")));"
    bus = Gio.bus_get_sync(Gio.BusType.SESSION, None)
    answer, = bus.call_sync(
        "org.kde.plasmashell", "/PlasmaShell", "org.kde.PlasmaShell", "evaluateScript",
        GLib.Variant("(s)", (source + invocation,)), GLib.VariantType.new("(s)"),
        Gio.DBusCallFlags.NONE, 4000, None,
    ).unpack()
    return json.loads(answer)


def label(text, style=None):
    item = Gtk.Label(label=text, xalign=0)
    if style:
        item.get_style_context().add_class(style)
    return item


def stack(spacing=0):
    return Gtk.Box(orientation=Gtk.Orientation.VERTICAL, spacing=spacing)


def wallpaper_path(key):
    return WALLPAPER_ROOT / key / "contents/images/3840x2160.jpg"


class Appearance(Gtk.ApplicationWindow):
    def __init__(self, application):
        super().__init__(application=application, title="Desktop gestalten")
        self.set_default_size(710, 645)
        self.get_style_context().add_class("appearance")
        titlebar = Gtk.HeaderBar(title="Desktop gestalten", show_close_button=True)
        titlebar.get_style_context().add_class("appearance-header")
        self.set_titlebar(titlebar)
        self.state = {"panels": [], "wallpaper": None}
        self.busy = False
        self.updating = False

        content = stack(14)
        content.set_border_width(22)
        scroller = Gtk.ScrolledWindow()
        scroller.set_policy(Gtk.PolicyType.NEVER, Gtk.PolicyType.AUTOMATIC)
        scroller.add(content)
        self.add(scroller)

        panel_header = Gtk.Box(spacing=10)
        panel_header.pack_start(label("Taskleiste", "section"), True, True, 0)
        self.panel_choice = Gtk.ComboBoxText()
        self.panel_choice.set_no_show_all(True)
        self.panel_choice.connect("changed", self.panel_changed)
        panel_header.pack_end(self.panel_choice, False, False, 0)
        content.pack_start(panel_header, False, False, 0)

        self.panel_controls = stack()
        self.panel_controls.set_border_width(11)
        self.panel_controls.get_style_context().add_class("appearance-panel")
        content.pack_start(self.panel_controls, False, False, 0)
        self.controls = {}
        self.rows = {}
        for key, (title, items) in OPTIONS.items():
            widget = Gtk.ComboBoxText()
            for value, name in items.items():
                widget.append(value, name)
            widget.connect("changed", self.refresh_apply)
            self.controls[key] = widget
            self.rows[key] = self.add_row(title, widget)
        self.rows["opacity"].set_no_show_all(True)

        height = Gtk.SpinButton.new_with_range(30, 78, 2)
        height.set_numeric(True)
        height.connect("value-changed", self.refresh_apply)
        self.controls["height"] = height
        self.add_row("Größe in Pixeln", height)
        floating = Gtk.Switch()
        floating.set_valign(Gtk.Align.CENTER)
        floating.connect("notify::active", self.refresh_apply)
        self.controls["floating"] = floating
        self.add_row("Schwebende Taskleiste", floating)

        apply_row = Gtk.Box(spacing=10)
        self.apply = Gtk.Button(label="Taskleiste übernehmen")
        self.apply.get_style_context().add_class("primary")
        self.apply.connect("clicked", self.apply_panel)
        apply_row.pack_end(self.apply, False, False, 0)
        content.pack_start(apply_row, False, False, 0)

        if UNTURNED_LAUNCHER.is_file():
            show_hud = UNTURNED_LAYER.is_file()
            show_limit = UNTURNED_LIMIT_HELPER.is_file() and not UNTURNED_LIMIT_HELPER.is_symlink()
            if show_hud or show_limit:
                content.pack_start(label("Spielanzeige", "section"), False, False, 0)
            if show_hud:
                self.unturned_fps = Gtk.CheckButton(label="FPS und Framezeit in Unturned anzeigen")
                self.unturned_fps.set_active(unturned_setting_enabled(UNTURNED_FPS))
                self.unturned_fps.connect("toggled", self.toggle_unturned_setting, UNTURNED_FPS)
                content.pack_start(self.unturned_fps, False, False, 0)
            if show_limit:
                self.unturned_limit = Gtk.CheckButton(label="Unturned auf 75 FPS begrenzen")
                self.unturned_limit.set_tooltip_text(
                    "Gilt beim nächsten Spielstart. VSync sowie eigene Spiel- und Startlimits haben Vorrang.")
                self.unturned_limit.set_active(unturned_setting_enabled(UNTURNED_LIMIT_75))
                self.unturned_limit.connect("toggled", self.toggle_unturned_setting, UNTURNED_LIMIT_75)
                content.pack_start(self.unturned_limit, False, False, 0)

        wallpaper_header = Gtk.Box(spacing=10)
        wallpaper_header.pack_start(label("Hintergrund", "section"), True, True, 0)
        custom = Gtk.Button(label="Eigenes Bild …")
        custom.connect("clicked", self.open_wallpaper_settings)
        wallpaper_header.pack_end(custom, False, False, 0)
        content.pack_start(wallpaper_header, False, False, 0)

        wallpapers = Gtk.Box(spacing=12, homogeneous=True)
        self.thumbnails = {}
        for key, name in WALLPAPERS.items():
            button = Gtk.Button()
            button.get_style_context().add_class("wallpaper")
            preview = stack(5)
            try:
                image = GdkPixbuf.Pixbuf.new_from_file_at_scale(str(wallpaper_path(key)), 166, 94, True)
                preview.pack_start(Gtk.Image.new_from_pixbuf(image), False, False, 0)
            except GLib.Error:
                button.set_sensitive(False)
            caption = Gtk.Label(label=name)
            preview.pack_start(caption, False, False, 0)
            button.add(preview)
            button.connect("clicked", self.set_wallpaper, key)
            wallpapers.pack_start(button, True, True, 0)
            self.thumbnails[key] = button
        content.pack_start(wallpapers, False, False, 0)

        self.status = label("", "status")
        self.status.set_line_wrap(True)
        content.pack_start(self.status, False, False, 0)
        self.request({})

    def toggle_unturned_setting(self, button, marker):
        try:
            save_unturned_setting(marker, button.get_active())
        except (OSError, RuntimeError):
            button.handler_block_by_func(self.toggle_unturned_setting)
            button.set_active(unturned_setting_enabled(marker))
            button.handler_unblock_by_func(self.toggle_unturned_setting)
            self.set_status("Die Einstellung konnte nicht gespeichert werden.", error=True)
        else:
            self.set_status("Die Änderung gilt beim nächsten Start von Unturned.")

    def add_row(self, text, control):
        row = Gtk.Box(spacing=10)
        row.set_margin_start(5)
        row.set_margin_end(5)
        row.set_size_request(-1, 38)
        row.get_style_context().add_class("appearance-row")
        row.pack_start(label(text), True, True, 0)
        row.pack_end(control, False, False, 0)
        self.panel_controls.pack_start(row, False, False, 0)
        return row

    def set_status(self, text, error=False):
        self.status.set_text(text)
        context = self.status.get_style_context()
        if error:
            context.add_class("error")
        else:
            context.remove_class("error")

    def request(self, payload):
        self.busy = True
        self.panel_choice.set_sensitive(False)
        self.panel_controls.set_sensitive(False)
        self.apply.set_sensitive(False)
        for button in self.thumbnails.values():
            button.set_sensitive(False)

        def finish():
            try:
                data = shell_state(payload)
                GLib.idle_add(self.receive, payload, data)
            except (GLib.Error, OSError, ValueError):
                GLib.idle_add(self.receive, payload, None)

        Thread(target=finish, daemon=True).start()

    def receive(self, payload, data):
        self.busy = False
        if data is None:
            self.set_status("Die Desktop-Einstellungen konnten nicht gelesen werden.", error=True)
        else:
            self.state = data
            selected = self.panel_choice.get_active_id()
            self.updating = True
            self.panel_choice.remove_all()
            for index, panel in enumerate(data["panels"], 1):
                position = POSITIONS.get(panel["location"], "Eigene Position")
                self.panel_choice.append(str(panel["id"]), f"Taskleiste {index} · {position}")
            if selected is None or not self.panel_choice.set_active_id(selected):
                self.panel_choice.set_active(0)
            self.updating = False
            self.set_status("")
            if "panel" in payload:
                request = payload["panel"]
                panel = next((p for p in data["panels"] if p["id"] == request["id"]), {})
                confirmed = all(panel.get(key) == value for key, value in request["changes"].items())
                self.set_status("Taskleiste aktualisiert." if confirmed else "Einige Einstellungen konnten nicht übernommen werden.", not confirmed)
            if "wallpaper" in payload:
                confirmed = data["wallpaper"] == payload["wallpaper"]
                self.set_status("Hintergrund aktualisiert." if confirmed else "Der Hintergrund konnte nicht übernommen werden.", not confirmed)

        self.panel_choice.set_sensitive(True)
        self.panel_choice.set_visible(len(self.state["panels"]) > 1)
        for key, button in self.thumbnails.items():
            button.set_sensitive(wallpaper_path(key).is_file())
            context = button.get_style_context()
            if self.state["wallpaper"] == wallpaper_path(key).as_uri():
                context.add_class("selected")
            else:
                context.remove_class("selected")
        self.panel_changed()
        return GLib.SOURCE_REMOVE

    def active_panel(self):
        selection = self.panel_choice.get_active_id()
        return next((panel for panel in self.state["panels"] if str(panel["id"]) == selection), None)

    def panel_changed(self, *_):
        if self.updating:
            return
        panel = self.active_panel()
        self.panel_controls.set_sensitive(bool(panel and not panel["locked"]))
        if not panel:
            self.rows["opacity"].hide()
            self.refresh_apply()
            return

        self.updating = True
        for key in OPTIONS:
            control = self.controls[key]
            if panel[key] is None or not control.set_active_id(panel[key]):
                control.set_active(-1)
            control.set_sensitive(panel[key] is not None)
        height = panel["height"]
        self.controls["height"].set_range(min(30, height), max(78, height))
        self.controls["height"].set_value(height)
        self.controls["floating"].set_active(bool(panel["floating"]))
        self.controls["floating"].set_sensitive(panel["floating"] is not None)
        opacity_row = self.rows["opacity"]
        if panel["opacity"] is not None:
            opacity_row.set_no_show_all(False)
            opacity_row.show_all()
        else:
            opacity_row.set_no_show_all(True)
            opacity_row.hide()
        self.updating = False
        self.refresh_apply()

    def panel_changes(self, panel):
        values = {key: self.controls[key].get_active_id() for key in OPTIONS}
        values["height"] = self.controls["height"].get_value_as_int()
        if panel["floating"] is not None:
            values["floating"] = self.controls["floating"].get_active()
        return {key: value for key, value in values.items() if value is not None and value != panel[key]}

    def refresh_apply(self, *_):
        if self.updating:
            return
        panel = self.active_panel()
        self.apply.set_sensitive(bool(not self.busy and panel and not panel["locked"] and self.panel_changes(panel)))

    def apply_panel(self, _):
        panel = self.active_panel()
        if panel and not self.busy:
            self.request({"panel": {"id": panel["id"], "changes": self.panel_changes(panel)}})

    def set_wallpaper(self, _, key):
        if not self.busy:
            self.request({"wallpaper": wallpaper_path(key).as_uri()})

    def open_wallpaper_settings(self, _):
        try:
            subprocess.Popen(["/usr/bin/systemsettings", "kcm_wallpaper"], start_new_session=True)
        except OSError:
            self.set_status("Die Hintergrund-Auswahl konnte nicht geöffnet werden.", error=True)


def activate(app):
    window = app.get_active_window()
    if window is None:
        provider = Gtk.CssProvider()
        provider.load_from_data(CSS)
        Gtk.StyleContext.add_provider_for_screen(Gdk.Screen.get_default(), provider, Gtk.STYLE_PROVIDER_PRIORITY_APPLICATION)
        window = Appearance(app)
        window.show_all()
    window.present()


if __name__ == "__main__":
    application = Gtk.Application(application_id="local.steamingapple.Appearance")
    application.connect("activate", activate)
    raise SystemExit(application.run([]))
