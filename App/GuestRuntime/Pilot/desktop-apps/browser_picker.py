"""Steaming Apple's desktop browser picker."""

from configparser import ConfigParser, Error as ConfigError
import os
from pathlib import Path
import shlex
import shutil
import subprocess
from threading import Thread

import gi

gi.require_version("Gtk", "3.0")
gi.require_version("Gdk", "3.0")
from gi.repository import Gdk, GLib, Gtk


DEFAULT_APPS = ["/usr/bin/systemsettings", "kcm_componentchooser"]
THEME_ICONS = {
    "org.mozilla.firefox": ("firefox", "org.mozilla.firefox"),
    "com.google.Chrome": ("com.google.Chrome", "google-chrome"),
    "org.chromium.Chromium": ("org.chromium.Chromium", "chromium"),
}
DESKTOP_IDS = {
    "firefox.desktop": "org.mozilla.firefox",
    "google-chrome.desktop": "com.google.Chrome",
    "google-chrome-stable.desktop": "com.google.Chrome",
    "chromium.desktop": "org.chromium.Chromium",
}

CSS = b"""
.browser-picker, .browser-caption {
    background-color: #202124;
    color: #e8eaed;
}
.browser-caption {
    border: 0;
    border-bottom: 1px solid #3c4047;
    box-shadow: none;
    padding: 5px 16px;
}
.browser-caption .title { color: #e8eaed; font-size: 15px; font-weight: 600; }
.browser-list { background-color: #202124; }
.browser-row { padding: 10px 0; min-height: 42px; }
.browser-row + .browser-row { border-top: 1px solid #3c4047; }
.browser-icon { color: #c6cbd3; }
.browser-name { color: #e8eaed; font-size: 15px; font-weight: 600; }
.browser-state, .browser-note { color: #b7bdc8; font-size: 12px; }
.browser-state.default { color: #b7d0fa; }
.browser-note.error { color: #f9b9ae; }
.browser-footer { border-top: 1px solid #3c4047; padding-top: 10px; }
.browser-picker button.browser-action {
    background-image: none;
    background-color: #303238;
    color: #e8eaed;
    min-height: 34px;
    min-width: 76px;
    border: 1px solid #484c54;
    border-radius: 8px;
    padding: 0 11px;
    box-shadow: none;
    text-shadow: none;
    font-weight: 600;
}
.browser-picker button.browser-action:hover { background-color: #3a3e45; }
.browser-picker button.browser-action.open { background-color: #b7d0fa; color: #142946; border-color: #b7d0fa; }
.browser-picker button.browser-action.open:hover { background-color: #c8ddfb; }
.browser-picker button.browser-action.secondary, .browser-picker button.browser-action.settings {
    background-color: transparent;
    border-color: transparent;
    color: #b7d0fa;
    font-weight: 500;
}
.browser-picker button.browser-action.secondary:hover, .browser-picker button.browser-action.settings:hover {
    background-color: #30343c;
}
.browser-picker button.browser-action:focus { outline: 2px solid #c8ddfb; outline-offset: 2px; }
.browser-picker button.browser-action:disabled {
    background-color: transparent;
    color: #a4a9b3;
    border-color: #3c4047;
}
"""


def _label(text, style):
    label = Gtk.Label(label=text, xalign=0)
    label.get_style_context().add_class(style)
    return label


def _xdg_settings(*arguments):
    result = subprocess.run(["/usr/bin/xdg-settings", *arguments], capture_output=True, text=True, timeout=4)
    return result.stdout.strip() if result.returncode == 0 else None


def _default_app():
    current = _xdg_settings("get", "default-web-browser")
    if current and (_xdg_settings("check", "default-web-browser", current) != "yes"
                    or any(_xdg_settings("get", "default-url-scheme-handler", scheme) != current
                           for scheme in ("http", "https"))):
        return None
    return current


def _set_default_app(desktop_id):
    return (_xdg_settings("set", "default-web-browser", desktop_id) is not None
            and _default_app() == desktop_id)


def _desktop_files():
    home = Path(os.environ.get("XDG_DATA_HOME", ""))
    if not home.is_absolute():
        home = Path.home() / ".local/share"
    directories = (os.environ.get("XDG_DATA_DIRS") or "/usr/local/share:/usr/share").split(":")
    files = {}
    for data in (home, *map(Path, directories)):
        if data.is_absolute():
            for path in sorted((data / "applications").glob("*.desktop")):
                files.setdefault(path.name, path)
    return files


def _browser_desktop_id(app_id, command):
    if not command:
        return None
    executable = shutil.which(command[0])
    if executable is None:
        return None
    flatpak = command[:2] == ["/usr/bin/flatpak", "run"]
    expected_flatpak = app_id if flatpak else None
    ids = [f"{app_id}.desktop", *(alias for alias, browser in DESKTOP_IDS.items() if browser == app_id)]
    files = _desktop_files()
    if not flatpak:
        ids.extend(files)
    for desktop_id in dict.fromkeys(ids):
        if desktop_id not in files:
            continue
        try:
            path = files[desktop_id]
            if not path.is_file() or path.stat().st_size > 1_048_576:
                continue
            config = ConfigParser(interpolation=None)
            config.optionxform = str
            with path.open(encoding="utf-8") as file:
                config.read_file(file)
            entry = config["Desktop Entry"]
            if (entry.get("Type") != "Application" or entry.getboolean("Hidden", fallback=False)
                    or entry.get("X-Flatpak") != expected_flatpak
                    or not {"x-scheme-handler/http", "x-scheme-handler/https"}.issubset(entry.get("MimeType", "").split(";"))):
                continue
            argv = shlex.split(entry.get("Exec", ""))
            launcher = shutil.which(argv[0]) if argv else None
            try_exec = entry.get("TryExec")
            if launcher and (not try_exec or shutil.which(try_exec)) and Path(launcher).resolve() == Path(executable).resolve():
                return desktop_id
        except (ConfigError, KeyError, OSError, RuntimeError, ValueError):
            continue
    return None


class Picker(Gtk.ApplicationWindow):
    def __init__(self, application, browsers, command_for, install):
        super().__init__(application=application, title="Webbrowser")
        self.browsers = browsers
        self.command_for = command_for
        self.install = install
        self.commands = {}
        self.desktop_ids = {}
        self.rows = {}
        self.default_buttons = {}
        self.installing = None
        self.loading = False
        self.changing_default = False
        self.set_default_size(560, 298)
        self.get_style_context().add_class("browser-picker")
        header = Gtk.HeaderBar(title="Webbrowser", show_close_button=True)
        header.get_style_context().add_class("browser-caption")
        self.set_titlebar(header)

        content = Gtk.Box(orientation=Gtk.Orientation.VERTICAL, spacing=8)
        content.set_border_width(18)
        self.add(content)
        browser_list = Gtk.Box(orientation=Gtk.Orientation.VERTICAL)
        browser_list.get_style_context().add_class("browser-list")
        for app_id, name in browsers.items():
            browser_list.pack_start(self.make_row(app_id, name), False, False, 0)
        content.pack_start(browser_list, False, False, 0)

        self.note = _label("", "browser-note")
        self.note.set_line_wrap(True)
        self.note.set_no_show_all(True)
        content.pack_start(self.note, False, False, 0)

        footer = Gtk.Box(spacing=12)
        footer.get_style_context().add_class("browser-footer")
        content.pack_end(footer, False, False, 0)
        self.default_status = _label("Standardbrowser wird geprüft …", "browser-note")
        self.default_status.set_line_wrap(True)
        footer.pack_start(self.default_status, True, True, 0)
        self.default_settings = Gtk.Button(label="Standardanwendungen …")
        settings_style = self.default_settings.get_style_context()
        settings_style.add_class("browser-action")
        settings_style.add_class("settings")
        self.default_settings.connect("clicked", self.open_settings)
        footer.pack_end(self.default_settings, False, False, 0)

        self.connect("notify::is-active", self.focus_changed)
        self.connect("key-press-event", self.key_pressed)
        self.connect("delete-event", self.close_requested)
        self.show_all()
        self.refresh()

    def make_row(self, app_id, name):
        row = Gtk.Box(spacing=12)
        row.get_style_context().add_class("browser-row")
        icon_theme = Gtk.IconTheme.get_default()
        icon_name = next((name for name in THEME_ICONS[app_id] if icon_theme.has_icon(name)), "web-browser-symbolic")
        icon = Gtk.Image.new_from_icon_name(icon_name, Gtk.IconSize.DIALOG)
        icon.set_pixel_size(26)
        icon.get_style_context().add_class("browser-icon")
        icon.set_size_request(32, -1)
        icon.set_valign(Gtk.Align.CENTER)
        row.pack_start(icon, False, False, 0)

        text = Gtk.Box(orientation=Gtk.Orientation.VERTICAL, spacing=2, valign=Gtk.Align.CENTER)
        text.pack_start(_label(name, "browser-name"), False, False, 0)
        state = _label("Wird geprüft …", "browser-state")
        text.pack_start(state, False, False, 0)
        row.pack_start(text, True, True, 0)
        action = Gtk.Button(label="Installieren", valign=Gtk.Align.CENTER, sensitive=False)
        action.get_style_context().add_class("browser-action")
        action.connect("clicked", self.activate_browser, app_id)
        row.pack_end(action, False, False, 0)
        preferred = Gtk.Button(label="Als Standard", valign=Gtk.Align.CENTER, sensitive=False)
        preferred.set_no_show_all(True)
        preferred.get_style_context().add_class("browser-action")
        preferred.get_style_context().add_class("secondary")
        preferred.get_accessible().set_name(f"{name} als Standardbrowser festlegen")
        preferred.connect("clicked", self.choose_default, app_id)
        row.pack_end(preferred, False, False, 0)
        self.default_buttons[app_id] = preferred
        self.rows[app_id] = (row, state, action)
        return row

    def refresh(self):
        if self.loading or self.installing or self.changing_default:
            return
        self.loading = True

        def find_browsers():
            commands = {}
            desktop_ids = {}
            desktop_id = None
            try:
                for app_id in self.browsers:
                    try:
                        commands[app_id] = self.command_for(app_id)
                    except (OSError, subprocess.SubprocessError):
                        continue
                    try:
                        desktop_ids[app_id] = _browser_desktop_id(app_id, commands[app_id])
                    except (AttributeError, OSError, RuntimeError, TypeError, ValueError):
                        continue
                try:
                    desktop_id = _default_app()
                except (OSError, subprocess.SubprocessError):
                    pass
            finally:
                GLib.idle_add(self.show_status, commands, desktop_ids, desktop_id)

        Thread(target=find_browsers, daemon=True).start()

    def show_status(self, commands, desktop_ids, desktop_id):
        self.loading = False
        if self.installing:
            return
        self.commands = commands
        self.desktop_ids = desktop_ids
        default = DESKTOP_IDS.get(desktop_id, (desktop_id or "").removesuffix(".desktop"))
        if desktop_id:
            default = next((app_id for app_id, registered in desktop_ids.items() if registered == desktop_id), default)
        if default in self.browsers and commands.get(default):
            default_text = ""
        elif default in self.browsers:
            default_text = "Standardbrowser ist nicht verfügbar"
        elif desktop_id is None:
            default_text = "Standardbrowser konnte nicht bestätigt werden"
        elif desktop_id:
            default_text = "Ein anderer Browser ist als Standard eingestellt"
        else:
            default_text = "Kein Standardbrowser eingestellt"
        self.default_status.set_text(default_text)
        for app_id, (row, state, action) in self.rows.items():
            installed = bool(commands.get(app_id))
            registered = desktop_ids.get(app_id)
            current = installed and (registered == desktop_id if registered else app_id == default)
            action.set_label("Öffnen" if installed else "Installieren")
            action.get_accessible().set_name(f"{action.get_label()} {self.browsers[app_id]}")
            action.set_sensitive(app_id in commands and not self.installing)
            preferred = self.default_buttons[app_id]
            preferred.set_visible(installed and not current)
            preferred.set_sensitive(registered is not None)
            preferred.set_tooltip_text(None if registered else "Für diesen Browser fehlt ein registrierter Starter.")
            if current:
                state.set_text("Standardbrowser")
            elif installed:
                state.set_text("Installiert")
            elif app_id not in commands:
                state.set_text("Status nicht verfügbar")
            elif app_id == "com.google.Chrome":
                state.set_text("Community-Paket auf Flathub")
            else:
                state.set_text("Auf Flathub verfügbar")
            for widget in (row, state):
                context = widget.get_style_context()
                (context.add_class if current else context.remove_class)("default")
            context = action.get_style_context()
            (context.add_class if installed else context.remove_class)("open")

    def choose_default(self, _button, app_id):
        desktop_id = self.desktop_ids.get(app_id)
        if not desktop_id or self.loading or self.installing or self.changing_default:
            return
        self.changing_default = True
        self.default_settings.set_sensitive(False)
        self.disable_browser_actions()
        self.set_note("Standardbrowser wird geändert …")

        def update():
            success = False
            try:
                available = _browser_desktop_id(app_id, self.command_for(app_id))
                success = available == desktop_id and _set_default_app(desktop_id)
            except (AttributeError, OSError, RuntimeError, subprocess.SubprocessError, TypeError, ValueError):
                pass
            finally:
                GLib.idle_add(self.default_finished, app_id, success)

        Thread(target=update, daemon=True).start()

    def default_finished(self, app_id, success):
        self.changing_default = False
        self.default_settings.set_sensitive(True)
        if success:
            self.set_note(f"{self.browsers[app_id]} ist jetzt der Standardbrowser.")
        else:
            self.set_note("Die Auswahl konnte nicht bestätigt werden. Prüfe sie unter „Standardanwendungen“.", error=True)
        self.refresh()

    def disable_browser_actions(self):
        for app_id, (_, _, action) in self.rows.items():
            action.set_sensitive(False)
            self.default_buttons[app_id].set_sensitive(False)

    def activate_browser(self, _button, app_id):
        if self.installing or self.changing_default or app_id not in self.commands:
            return
        command = self.commands[app_id]
        if command:
            self.open_process(command, f"{self.browsers[app_id]} konnte nicht geöffnet werden.")
            return

        name = self.browsers[app_id]
        confirm = Gtk.MessageDialog(transient_for=self, modal=True, message_type=Gtk.MessageType.QUESTION,
                                    buttons=Gtk.ButtonsType.NONE, text=f"{name} installieren?")
        confirm.format_secondary_text("Flathub lädt den Browser und die benötigten Laufzeitpakete in SteamOS herunter.")
        confirm.add_button("Abbrechen", Gtk.ResponseType.CANCEL)
        confirm.add_button("Installieren", Gtk.ResponseType.ACCEPT)
        confirm.set_default_response(Gtk.ResponseType.CANCEL)
        response = confirm.run()
        confirm.destroy()
        if response != Gtk.ResponseType.ACCEPT:
            return

        self.installing = app_id
        self.disable_browser_actions()
        self.rows[app_id][2].set_label("Installation …")
        self.set_note(f"{name} wird über Flathub installiert …")

        def download():
            try:
                result = self.install(app_id, confirmed=True)
                installed = bool(self.command_for(app_id)) if result == 0 else False
                message = "" if installed or result is None else f"{name} konnte nicht installiert werden. Prüfe Flathub und den freien Speicherplatz."
            except (OSError, subprocess.SubprocessError, RuntimeError) as error:
                message = str(error) if isinstance(error, RuntimeError) else f"{name} konnte nicht installiert werden."
            GLib.idle_add(self.install_finished, message)

        Thread(target=download, daemon=True).start()

    def install_finished(self, message):
        self.installing = None
        self.set_note(message, error=bool(message))
        self.refresh()

    def set_note(self, text, error=False):
        self.note.set_text(text)
        context = self.note.get_style_context()
        (context.add_class if error else context.remove_class)("error")
        self.note.set_visible(bool(text))

    def open_process(self, command, error):
        self.set_note("")

        def launch():
            try:
                result = subprocess.call(command)
            except OSError:
                result = 1
            if result:
                GLib.idle_add(self.set_note, error, True)

        Thread(target=launch, daemon=True).start()

    def open_settings(self, _button):
        self.open_process(DEFAULT_APPS, "Die KDE-Standardanwendungen konnten nicht geöffnet werden.")

    def focus_changed(self, *_):
        if self.is_active():
            self.refresh()

    def key_pressed(self, _window, event):
        if event.keyval == Gdk.KEY_Escape:
            self.close()
            return True
        return False

    def close_requested(self, *_):
        if self.installing:
            self.set_note(f"{self.browsers[self.installing]} wird über Flathub installiert …")
            return True
        if self.changing_default:
            self.set_note("Standardbrowser wird geändert …")
            return True
        return False


def open_picker(browsers, command_for, install):
    supported, _ = Gtk.init_check(None)
    if not supported:
        return False
    provider = Gtk.CssProvider()
    provider.load_from_data(CSS)
    Gtk.StyleContext.add_provider_for_screen(Gdk.Screen.get_default(), provider, Gtk.STYLE_PROVIDER_PRIORITY_APPLICATION)
    app = Gtk.Application(application_id="local.steamingapple.WebBrowsers")

    def activate(application):
        window = application.get_active_window() or Picker(application, browsers, command_for, install)
        window.present()

    app.connect("activate", activate)
    return app.run([]) == 0
