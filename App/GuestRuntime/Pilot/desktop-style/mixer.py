#!/usr/bin/python3
"""Volume controls for playback actually routed to Steaming Apple."""

from __future__ import annotations

from dataclasses import dataclass
import json
import os
import re
import subprocess
from threading import Thread


KDE_SETTINGS = "/usr/bin/kcmshell6"
SINK = "steaming_apple"
EVENT_ROLES = {"event", "notification"}
COMMAND_ERRORS = (OSError, subprocess.SubprocessError, ValueError)
READ_ERRORS = COMMAND_ERRORS + (KeyError, TypeError)
NOTIFICATION_ROUTE = "restore.stream.Output/Audio.media.role:Notification"
ROUTE_NAME = "route-settings"
ROUTE_FORMAT = "Spa:String:JSON"
ROUTE_COMMAND = ("/usr/bin/pw-metadata", "-n", ROUTE_NAME, "0", NOTIFICATION_ROUTE)


def command(*args, timeout=1.0):
    return subprocess.run(args, check=True, capture_output=True, encoding="utf-8",
                          errors="replace", timeout=timeout).stdout


def pactl(*args):
    return command("/usr/bin/pactl", *args)


def read_pulse(kind):
    return json.loads(pactl("--format=json", "list", kind))


def number(value):
    value = str(value)
    return int(value) if re.fullmatch(r"[0-9]{1,10}", value) else None


def window_id(value):
    if re.fullmatch(r"0[xX][0-9a-fA-F]{1,8}", str(value)):
        return int(value, 16)
    return number(value)


def playback_windows(inputs):
    candidates = {}
    display = os.environ.get("DISPLAY", "").removesuffix(".0")
    if not display:
        return {}
    for item in inputs:
        props = item.get("properties", {})
        xid = window_id(props.get("window.x11.xid"))
        pid = number(props.get("application.process.id"))
        claimed_display = (props.get("window.x11.display") or display).removesuffix(".0")
        if xid and pid and claimed_display == display:
            candidates.setdefault((xid, pid), []).append(item["index"])
    if not candidates:
        return {}

    try:
        clients = command("/usr/bin/xprop", "-root", "_NET_CLIENT_LIST", timeout=0.25)
    except COMMAND_ERRORS:
        return {}
    managed = {int(value, 16) for value in re.findall(r"0x[0-9a-fA-F]+", clients)}
    windows = {}
    for (xid, pid), indexes in list(candidates.items())[:8]:
        if xid not in managed:
            continue
        try:
            props = command("/usr/bin/xprop", "-notype", "-len", "240", "-id", hex(xid),
                            "_NET_WM_PID", "_NET_WM_NAME", timeout=0.25)
        except COMMAND_ERRORS:
            continue
        owner = re.search(r"^_NET_WM_PID\s*=\s*(\d+)$", props, re.MULTILINE)
        title = re.search(r'^_NET_WM_NAME\s*=\s*"([^\n]*)"$', props, re.MULTILINE)
        if owner and int(owner[1]) == pid:
            label = title[1].strip() if title else ""
            for index in indexes:
                windows[index] = (xid, label or f"X11 {hex(xid)}")
    return windows


@dataclass(frozen=True)
class Target:
    kind: str
    index: int
    identity: str


@dataclass(frozen=True)
class Playback:
    target: Target
    volume: int | None
    muted: bool
    app_id: str = ""
    app_name: str = ""
    media_name: str = ""
    is_notification: bool = False


def playback(item, kind):
    props = item.get("properties", {})
    channel_volumes = [channel["value"] for channel in item["volume"].values()
                       if isinstance(channel, dict) and isinstance(channel.get("value"), int)]
    volume = round(100 * max(channel_volumes) / 65536) if channel_volumes else None
    identity = props.get("object.serial")
    if identity is None:
        identity = (item.get("client"), props.get("application.process.id"), item.get("name"))
    app_id = props.get("application.id")
    app_name = props.get("application.name") or app_id or "Unbekannte Anwendung"
    app_id = app_id or props.get("application.name") or props.get("application.process.binary")
    app_id = app_id or f"input:{item['index']}"
    return Playback(
        Target(kind, item["index"], str(identity)), volume, item["mute"],
        app_id, app_name, props.get("media.name") or "Wiedergabe",
        props.get("media.role", "").casefold() in EVENT_ROLES
        or props.get("module-stream-restore.id") == "sink-input-by-media-role:event",
    )


def read_playback():
    sink = next((item for item in read_pulse("sinks") if item["name"] == SINK), None)
    if sink is None:
        return None, [], {}
    inputs = [item for item in read_pulse("sink-inputs") if item["sink"] == sink["index"]]
    return playback(sink, "sink"), [playback(item, "sink-input") for item in inputs], playback_windows(inputs)


def notification_route():
    try:
        output = command(*ROUTE_COMMAND)
        if not re.search(r'^Found "route-settings"(?: metadata)? \d+$', output, re.MULTILINE):
            return None
        prefix = f"update: id:0 key:'{NOTIFICATION_ROUTE}' value:'"
        suffix = f"' type:'{ROUTE_FORMAT}'"
        for line in output.splitlines():
            if line.startswith(prefix):
                if not line.endswith(suffix):
                    return None
                settings = json.loads(line[len(prefix):-len(suffix)])
                return settings if isinstance(settings, dict) else None
        return {}
    except COMMAND_ERRORS:
        return None


def notification_playback(settings):
    if settings is None:
        return None
    linear_volumes = settings.get("volumes") or [settings.get("volume", 1.0)]
    try:
        # PipeWire stores linear gain. Pulse percentages use the cube root.
        volume = round(100 * max(0, *linear_volumes) ** (1 / 3))
    except (TypeError, ValueError, OverflowError):
        return None
    return Playback(NOTIFICATION_TARGET, volume, settings.get("mute") is True)


NOTIFICATION_TARGET = Target("notification", 0, NOTIFICATION_ROUTE)


def notification_channels(settings):
    channels = settings.get("channels")
    volumes = settings.get("volumes")
    if not channels:
        if not volumes or len(volumes) == 1:
            channels = ["MONO"]
        elif len(volumes) == 2:
            channels = ["FL", "FR"]
        else:
            raise ValueError("Notification volume lacks a channel map")
    if volumes and len(volumes) != len(channels):
        raise ValueError("Notification volume and channel map do not match")
    settings["channels"] = channels
    settings["volumes"] = volumes or [settings.get("volume", 1.0)] * len(channels)


def change_playback(changes):
    master, streams, windows = read_playback()
    route = notification_route()
    current = {item.target: item for item in ([master] if master else []) + streams}
    expected = {}
    failed = False
    route_changed = False

    def adjust(target, setting, value):
        argument = str(int(value)) if setting == "mute" else f"{value}%"
        pactl(f"set-{target.kind}-{setting}", str(target.index), argument)

    for (targets, setting), value in changes.items():
        for target in targets:
            if target == NOTIFICATION_TARGET:
                if route is None:
                    failed = True
                    continue
                try:
                    notification_channels(route)
                except (TypeError, ValueError):
                    failed = True
                    continue
                if setting == "mute":
                    route["mute"] = value
                else:
                    gain = (value / 100) ** 3
                    route["volumes"] = [gain] * len(route["channels"])
                route_changed = True
                expected[target, setting] = value
                for stream in streams:
                    if stream.is_notification:
                        try:
                            adjust(stream.target, setting, value)
                        except COMMAND_ERRORS:
                            # A notification can finish before the command arrives.
                            pass
                continue
            if target not in current:
                failed = True
                continue
            try:
                adjust(target, setting, value)
                expected[target, setting] = value
            except COMMAND_ERRORS:
                failed = True
    if route_changed:
        try:
            settings = json.dumps(route, separators=(",", ":"), allow_nan=False)
            command(*ROUTE_COMMAND, settings, ROUTE_FORMAT)
        except COMMAND_ERRORS:
            failed = True
        route = notification_route()
    if changes:
        master, streams, windows = read_playback()
        current = {item.target: item for item in ([master] if master else []) + streams}
    notification = notification_playback(route)
    if notification:
        current[NOTIFICATION_TARGET] = notification
    for (target, setting), value in expected.items():
        actual = current.get(target)
        if actual is None or (setting == "mute" and actual.muted != value):
            failed = True
        elif setting == "volume" and (actual.volume is None or abs(actual.volume - value) > 1):
            failed = True
    return master, streams, windows, notification, failed


def grouped_applications(streams):
    groups = {}
    for stream in streams:
        if not stream.is_notification:
            groups.setdefault(stream.app_id, []).append(stream)
    return sorted(groups.values(), key=lambda group: group[0].app_name.casefold())


def main():
    try:
        import gi
        gi.require_version("Gtk", "3.0")
        from gi.repository import GLib, Gtk, Pango
    except (ImportError, ValueError):
        os.execv(KDE_SETTINGS, [KDE_SETTINGS, "kcm_pulseaudio"])
    if not Gtk.init_check(None)[0]:
        os.execv(KDE_SETTINGS, [KDE_SETTINGS, "kcm_pulseaudio"])

    def activate(application):
        window = application.get_active_window()
        if window:
            window.present()
        else:
            open_mixer(application, Gtk, GLib, Pango)

    application = Gtk.Application(application_id="local.steamingapple.VolumeMixer")
    application.connect("activate", activate)
    application.run([])


def open_mixer(application, Gtk, GLib, Pango):
    def label(text, style=None):
        widget = Gtk.Label(label=text, xalign=0)
        widget.set_ellipsize(Pango.EllipsizeMode.END)
        if style:
            widget.get_style_context().add_class(style)
        return widget

    def section(parent, title):
        parent.pack_start(label(title, "section"), False, False, 0)
        card = Gtk.Box(orientation=Gtk.Orientation.VERTICAL, spacing=8, border_width=12)
        card.get_style_context().add_class("group")
        parent.pack_start(card, False, False, 0)
        return card

    def open_settings(module):
        try:
            subprocess.Popen([KDE_SETTINGS, module])
        except OSError:
            status.set_text("Die Systemeinstellungen konnten nicht geöffnet werden.")

    window = Gtk.ApplicationWindow(application=application, title="Lautstärkemixer")
    window.set_default_size(710, 620)
    Gtk.Settings.get_default().set_property("gtk-application-prefer-dark-theme", True)
    window.get_style_context().add_class("steam-mixer")
    css = Gtk.CssProvider()
    css.load_from_data(b"""
        .steam-mixer, .steam-mixer viewport { background: #101721; color: #e7eefb; }
        .steam-mixer .title { font-size: 24px; font-weight: 700; }
        .steam-mixer .section { margin-top: 12px; font-weight: 700; }
        .steam-mixer .detail { color: #a6b7cd; }
        .steam-mixer .group { background: #192433; border: 1px solid #293a4f;
                              border-radius: 12px; }
        .steam-mixer scale highlight { background: #79b4ef; }
    """)
    Gtk.StyleContext.add_provider_for_screen(window.get_screen(), css, Gtk.STYLE_PROVIDER_PRIORITY_APPLICATION)

    scroller = Gtk.ScrolledWindow(hscrollbar_policy=Gtk.PolicyType.NEVER)
    layout = Gtk.Box(orientation=Gtk.Orientation.VERTICAL, spacing=9, border_width=23)
    window.add(scroller)
    scroller.add(layout)
    layout.pack_start(label("Lautstärkemixer", "title"), False, False, 0)
    status = label("Audioverbindung wird geprüft …", "detail")
    layout.pack_start(status, False, False, 0)
    system = section(layout, "Systemton")
    notifications = section(layout, "Benachrichtigungen")
    notification_rows = Gtk.Box(orientation=Gtk.Orientation.VERTICAL, spacing=8)
    notifications.pack_start(notification_rows, False, False, 0)
    notification_unavailable = label("Benachrichtigungston derzeit nicht regelbar.", "detail")
    notifications.pack_start(notification_unavailable, False, False, 0)
    notification_actions = Gtk.Box(spacing=8)
    for title, module in (("Audioeinstellungen …", "kcm_pulseaudio"),
                          ("Benachrichtigungen einstellen …", "kcm_notifications")):
        button = Gtk.Button(label=title)
        button.connect("clicked", lambda _, name=module: open_settings(name))
        notification_actions.pack_start(button, False, False, 0)
    notifications.pack_start(notification_actions, False, False, 0)
    applications = section(layout, "Anwendungen und Fenster")
    layout.pack_start(label("Fensterregler erscheinen bei eindeutig zugeordnetem Ton.", "detail"),
                      False, False, 0)

    rows = {}
    pending = {}
    busy = rendering = False
    debounce = 0

    def queue_change(targets, setting, value):
        nonlocal debounce
        if rendering:
            return
        key = (targets, setting)
        pending.pop(key, None)
        pending[key] = value
        if debounce:
            GLib.source_remove(debounce)
        debounce = GLib.timeout_add(125, flush)

    def flush():
        nonlocal debounce
        debounce = 0
        refresh()
        return GLib.SOURCE_REMOVE

    def add_row(container, key, title, detail, entries):
        targets = tuple(entry.target for entry in entries)
        if key not in rows:
            box = Gtk.Box(spacing=10)
            captions = Gtk.Box(orientation=Gtk.Orientation.VERTICAL)
            name, description = label(title), label(detail, "detail")
            captions.pack_start(name, False, False, 0)
            captions.pack_start(description, False, False, 0)
            captions.set_size_request(200, -1)
            box.pack_start(captions, False, False, 0)
            scale = Gtk.Scale.new_with_range(Gtk.Orientation.HORIZONTAL, 0, 100, 1)
            scale.set_draw_value(False)
            scale.get_accessible().set_name(f"Lautstärke {title}")
            scale.connect("value-changed", lambda source: queue_change(
                targets, "volume", round(source.get_value())))
            box.pack_start(scale, True, True, 0)
            level = label("", "detail")
            level.set_width_chars(9)
            box.pack_start(level, False, False, 0)
            mute = Gtk.ToggleButton(label="Stumm")
            mute.get_accessible().set_name(f"Stumm {title}")
            mute.connect("toggled", lambda source: queue_change(targets, "mute", source.get_active()))
            box.pack_start(mute, False, False, 0)
            container.pack_start(box, False, False, 0)
            rows[key] = (box, name, description, scale, level, mute)
        box, name, description, scale, level, mute = rows[key]
        name.set_text(title)
        description.set_text(detail)
        if (targets, "volume") not in pending:
            volumes = [entry.volume for entry in entries if entry.volume is not None]
            scale.set_sensitive(len(volumes) == len(entries))
            if volumes:
                scale.set_value(min(100, max(volumes)))
                level.set_text(f"{volumes[0]} %" if min(volumes) == max(volumes) else "Gemischt")
            else:
                level.set_text("—")
        if (targets, "mute") not in pending:
            mute.set_active(all(entry.muted for entry in entries))
        box.show_all()

    def render(result):
        nonlocal busy, rendering
        busy = False
        rendering = True
        master, streams, windows, notification, failed = result
        if master is None:
            status.set_text("Die Audioausgabe von Steaming Apple ist derzeit nicht verfügbar.")
        elif failed:
            status.set_text("Eine Änderung konnte nicht bestätigt werden. Angezeigt wird der aktuelle Stand.")
        else:
            status.set_text("Ausgabe über Steaming Apple")
        desired = set()
        positions = {}

        def display(parent, kind, title, detail, entries):
            key = (kind, tuple(entry.target for entry in entries))
            desired.add(key)
            add_row(parent, key, title, detail, entries)
            position = positions.get(parent, 0)
            parent.reorder_child(rows[key][0], position)
            positions[parent] = position + 1

        if master:
            display(system, "master", "Gesamtlautstärke", "Alle Töne dieser Sitzung", [master])
        active_notifications = [stream for stream in streams if stream.is_notification]
        notification_unavailable.set_visible(not notification and not active_notifications)
        if notification:
            display(notification_rows, "notification", "Benachrichtigungstöne",
                    "Lautstärke für Systemmeldungen", [notification])
        else:
            for stream in active_notifications:
                display(notification_rows, "notification", stream.app_name, "Aktiver Benachrichtigungston", [stream])
        for group in grouped_applications(streams):
            app_name = group[0].app_name
            identified = {}
            unidentified = []
            for stream in group:
                match = windows.get(stream.target.index)
                if match:
                    identified.setdefault(match, []).append(stream)
                else:
                    unidentified.append(stream)
            if len(identified) + len(unidentified) > 1:
                display(applications, "app", app_name, f"Alle {len(group)} Audiostreams", group)
            for (_, title), entries in identified.items():
                display(applications, "window", title, f"Fenster · {app_name}", entries)
            for stream in unidentified:
                title = stream.media_name if len(group) > 1 else app_name
                detail = f"Audiostream · {app_name if len(group) > 1 else stream.media_name}"
                display(applications, "stream", title, detail, [stream])
        for key in list(rows):
            if key not in desired:
                rows.pop(key)[0].destroy()
        empty.set_visible(not any(not stream.is_notification for stream in streams))
        rendering = False
        if pending and not debounce:
            refresh()
        return GLib.SOURCE_REMOVE

    def refresh():
        nonlocal busy
        if busy or debounce:
            return GLib.SOURCE_CONTINUE
        busy = True
        changes = pending.copy()
        pending.clear()

        def update():
            try:
                result = change_playback(changes)
            except READ_ERRORS:
                result = (None, [], {}, None, True)
            GLib.idle_add(render, result)

        Thread(target=update, daemon=True).start()
        return GLib.SOURCE_CONTINUE

    empty = label("Sobald eine Anwendung Ton ausgibt, erscheint sie hier.", "detail")
    applications.pack_start(empty, False, False, 0)
    window.show_all()
    refresh()
    timer = GLib.timeout_add(1800, refresh)
    window.connect("destroy", lambda _: GLib.source_remove(timer))


if __name__ == "__main__":
    main()
