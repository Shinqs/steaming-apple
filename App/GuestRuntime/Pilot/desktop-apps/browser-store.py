#!/usr/bin/python3
"""Open the native KDE store and offer a direct user Flatpak route."""

import configparser
import os
from pathlib import Path
import re
import subprocess
import sys


FLATPAK = "/usr/bin/flatpak"
KDIALOG = "/usr/bin/kdialog"
REMOTE = "flathub"
REMOTE_FILE = "https://dl.flathub.org/repo/flathub.flatpakrepo"
REPO_URLS = {"https://dl.flathub.org/repo", "https://flathub.org/repo"}
BROWSERS = {
    "org.mozilla.firefox": "Firefox",
    "com.google.Chrome": "Google Chrome",
    "org.chromium.Chromium": "Chromium",
}
APP_ID = re.compile(r"[A-Za-z_][A-Za-z0-9_]*(?:\.[A-Za-z_][A-Za-z0-9_-]*){2,}")


class StoreError(RuntimeError):
    pass


def ask(*options):
    result = subprocess.run([KDIALOG, *options], text=True, stdout=subprocess.PIPE)
    return result.stdout.strip() if result.returncode == 0 else None


def menu(message, items):
    options = [option for tag, label in items.items() for option in (tag, label)]
    return ask("--menu", message, *options)


def read_flathub(repo):
    config = configparser.ConfigParser(interpolation=None)
    try:
        with (repo / "config").open(encoding="utf-8") as source:
            config.read_file(source)
    except FileNotFoundError:
        return None
    section = f'remote "{REMOTE}"'
    return config[section] if config.has_section(section) else None


def ensure_flathub():
    data = Path(os.environ.get("XDG_DATA_HOME") or Path.home() / ".local/share")
    repo = data / "flatpak/repo"
    try:
        remote = read_flathub(repo)
        if remote is None:
            # --if-not-exists may clear the filter on a pre-existing remote.
            added = subprocess.run([FLATPAK, "--user", "remote-add", REMOTE, REMOTE_FILE], timeout=40)
            remote = read_flathub(repo)
            if remote is None:
                added.check_returncode()
                raise StoreError("Die neue Flathub-Quelle wurde nicht gefunden.")
        url = remote.get("url", "").rstrip("/")
        signed = remote.getboolean("gpg-verify", fallback=False)
        summary_signed = remote.getboolean("gpg-verify-summary", fallback=False)
        disabled = remote.getboolean("xa.disable", fallback=False)
        hidden = remote.getboolean("xa.noenumerate", fallback=False)
    except (OSError, configparser.Error, ValueError) as error:
        raise StoreError("Die Einstellungen der Flathub-Quelle konnten nicht gelesen werden.") from error
    if url not in REPO_URLS or not signed or not summary_signed:
        raise StoreError("Die Flathub-Quelle verwendet eine andere Adresse oder andere Signatureinstellungen.")
    changed = []
    if disabled:
        changed.append("--enable")
    if hidden:
        changed.append("--enumerate")
    if changed:
        if ask("--yesno", "Flathub ist deaktiviert oder ausgeblendet. Soll die App-Liste aktiviert werden?") is None:
            return False
        subprocess.run([FLATPAK, "--user", "remote-modify", *changed, REMOTE], check=True, timeout=40)
    return True


def install(app_id, confirmed=False):
    if APP_ID.fullmatch(app_id) is None:
        raise StoreError("Wähle eine gültige Flathub-Anwendung.")
    if not ensure_flathub():
        return None if confirmed else 0
    options = ["--assumeyes"] if confirmed else []
    return subprocess.call([FLATPAK, "--user", "install", *options, REMOTE, f"app/{app_id}/aarch64/stable"])


def show_install(app_id):
    return subprocess.call(["/usr/bin/konsole", "--hold", "-e", "/usr/bin/python3", "-B",
                            str(Path(__file__).resolve()), "install", app_id])


def browser_command(app_id):
    native_paths = {
        "org.mozilla.firefox": (Path.home() / ".local/opt/steaming-apple/firefox/firefox", "/usr/bin/firefox"),
        "com.google.Chrome": ("/usr/bin/google-chrome-stable", "/usr/bin/google-chrome"),
        "org.chromium.Chromium": ("/usr/bin/chromium",),
    }
    for candidate in native_paths[app_id]:
        if Path(candidate).is_file() and os.access(candidate, os.X_OK):
            return [str(candidate)]
    for scope in ("--user", "--system"):
        installed = subprocess.run([FLATPAK, scope, "info", "--arch=aarch64", app_id],
                                   stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, timeout=4)
        if installed.returncode == 0:
            return [FLATPAK, "run", scope, "--arch=aarch64", app_id]
    return None


def browsers():
    try:
        import browser_picker
        if browser_picker.open_picker(BROWSERS, browser_command, install):
            return 0
    except (ImportError, ValueError):
        pass

    choice = menu("Webbrowser auswählen", {**BROWSERS, "default": "Standardbrowser auswählen"})
    if choice == "default":
        return subprocess.call(["/usr/bin/systemsettings", "kcm_componentchooser"])
    if choice not in BROWSERS:
        return 0
    command = browser_command(choice)
    if command is None:
        return show_install(choice)
    result = subprocess.call(command)
    if result:
        ask("--error", f"{BROWSERS[choice]} konnte nicht geöffnet werden.")
    return result


def store():
    query = ask("--inputbox", "Welche App möchtest du auf Flathub finden?")
    if not query or not ensure_flathub():
        return 0
    result = subprocess.run([FLATPAK, "--user", "search", "--arch=aarch64",
                             "--columns=application,name,branch,remotes", "--", query],
                            text=True, stdout=subprocess.PIPE, check=True, timeout=90)
    apps = {}
    for row in result.stdout.splitlines():
        columns = row.split("\t")
        if len(columns) != 4:
            continue
        app_id, name, branch, remotes = columns
        if branch == "stable" and REMOTE in remotes.replace(",", " ").split() and APP_ID.fullmatch(app_id):
            apps.setdefault(app_id, f"{name} ({app_id})")
    if not apps:
        ask("--sorry", "Keine passenden Apps auf Flathub gefunden.")
        return 0
    choice = menu("Welche App möchtest du installieren?", dict(list(apps.items())[:20]))
    return show_install(choice) if choice in apps else 0


def discover(files, mode=None):
    native = ["/usr/bin/plasma-discover", "--backends", "flatpak-backend"]
    can_search_flathub = not files
    if not files:
        try:
            if not ensure_flathub():
                # Declining a repository change still permits access to installed apps.
                mode = mode or "installed"
                can_search_flathub = False
        except (OSError, StoreError, subprocess.SubprocessError) as error:
            message = str(error) if isinstance(error, StoreError) else "Flathub konnte nicht vorbereitet werden."
            if ask("--yesno", f"{message}\n\nDiscover mit den Softwarequellen öffnen?") is None:
                return 0
            mode = "sources"
    options = ["--mode", mode] if mode else []
    try:
        result = subprocess.call([*native, *options, "--", *files])
    except OSError:
        result = 1
    if result:
        if files:
            ask("--error", "Discover konnte die Flatpak-Datei nicht öffnen.")
        elif can_search_flathub:
            if ask("--yesno", "Discover konnte nicht geöffnet werden. Direkt auf Flathub suchen?") is not None:
                return store()
        else:
            ask("--error", "Discover konnte nicht geöffnet werden.")
    return result


def main(args):
    try:
        if args and args[0] == "discover":
            return discover(args[1:])
        if args == ["discover-updates"]:
            return discover([], mode="update")
        if args == ["browsers"]:
            return browsers()
        if args == ["store"]:
            return store()
        if len(args) == 2 and args[0] == "install":
            return install(args[1])
        return 2
    except (OSError, StoreError, subprocess.SubprocessError) as error:
        message = str(error) if isinstance(error, StoreError) else "Die Aktion ist fehlgeschlagen. Prüfe die Internetverbindung und die Flathub-Softwarequelle."
        if args and args[0] == "install":
            print(message, file=sys.stderr)
        else:
            ask("--error", message)
        return 1


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
