#!/usr/bin/python3
"""Opt a warmed Steam account into the Unturned Vulkan launcher once."""

import fcntl
import json
import os
from pathlib import Path
import re
import stat
import tempfile


GUEST_HOME = Path("/home/steamos")
GUEST_UID = 1000
ROOT = Path("/run/steaming-lab/alpine/diagnostics/unturned-venus")
COMMAND = b"sh /run/steaming-lab/alpine/diagnostics/unturned-venus/launch.sh %command%"
MARKER = ROOT / "allow-empty-option"
RECEIPT = Path(".local/state/steaming-apple/unturned-venus-configured")
MAX_CONFIG = 16 * 1024**2
STORES = (
    (b"userlocalconfigstore", b"software", b"valve"),
    (b"software", b"valve"),
    (b"valve",),
    (b"userlocalconfigstore",),
    (),
)
APPLICATIONS = {store + (b"steam", b"apps", b"304930") for store in STORES}
TOKEN = re.compile(rb'([\s]+|//[^\r\n]*)|([{}])|"((?:[^"\\]|\\.)*)"|([^\s{}"\x00]+)')
ESCAPE = re.compile(rb'\\(["\\])')


def tokens(data):
    offset = 3 if data.startswith(b"\xef\xbb\xbf") else 0
    while offset < len(data):
        match = TOKEN.match(data, offset)
        if match is None:
            raise ValueError("Invalid Steam configuration.")
        offset = match.end()
        space, brace, quoted, bare = match.groups()
        if not space:
            yield brace, bare if quoted is None else ESCAPE.sub(rb'\1', quoted), match.span()


def application_options(data):
    """Find the opening brace and optional direct LaunchOptions value for Steam/apps/304930."""
    stream = iter(tokens(data))
    sections = []
    application = None
    launch_option = None
    for brace, key, key_span in stream:
        if brace == b"}" and sections:
            sections.pop()
            continue
        if brace or key in (b"#include", b"#base") or key.startswith(b"["):
            raise ValueError("Invalid Steam configuration.")
        path = (*sections, key.lower())
        value_brace, value, value_span = next(stream, (b"}", None, None))
        if value_brace == b"}" or (value_brace == b"{" and len(sections) >= 64):
            raise ValueError("Invalid Steam configuration.")
        if path in APPLICATIONS:
            if application is not None or value_brace != b"{":
                raise ValueError("Ambiguous Unturned entry in Steam configuration.")
            application = (key_span[0], value_span[1])
        elif tuple(sections) in APPLICATIONS and path[-1] == b"launchoptions":
            if launch_option is not None or value_brace is not None:
                raise ValueError("Ambiguous Unturned launch option.")
            launch_option = (value, value_span)
        if value_brace == b"{":
            sections.append(path[-1])
    if sections:
        raise ValueError("Invalid Steam configuration.")
    return application, launch_option


def updated_options(data):
    application, option = application_options(data)
    if application is None:
        return None
    if option is not None:
        value, (start, end) = option
        if value:
            return None
        updated = data[:start] + b'"' + COMMAND + b'"' + data[end:]
    else:
        key, start = application
        line = data.rfind(b"\n", 0, key) + 1
        indentation = data[line:key]
        newline = re.match(rb'[ \t]*(\r?\n)', data[start:])
        if newline and not indentation.strip(b" \t"):
            insertion = newline[1] + indentation + b'\t"LaunchOptions"\t\t"' + COMMAND + b'"'
        else:
            insertion = b' "LaunchOptions" "' + COMMAND + b'" '
        updated = data[:start] + insertion + data[start:]
    _, checked = application_options(updated)
    if checked is None or checked[0] != COMMAND:
        raise ValueError("Could not verify the Unturned launch option.")
    return updated


def config_paths(home):
    roots = set()
    for alias in (".local/share/Steam", ".steam/steam", ".steam/root"):
        root = (home / alias).resolve()
        userdata = root / "userdata"
        if (root in roots or not root.is_relative_to(home) or not userdata.is_dir()
                or not warmed_unturned(root)):
            continue
        roots.add(root)
        for path in userdata.glob("*/config/localconfig.vdf"):
            account = path.parent.parent.name
            if account.isascii() and account.isdecimal() and path.resolve() == path:
                yield path


def read_config(path):
    with os.fdopen(os.open(path, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK), "rb") as source:
        info = os.fstat(source.fileno())
        if not stat.S_ISREG(info.st_mode) or info.st_uid != os.getuid() or info.st_nlink != 1:
            raise ValueError("Unexpected Steam configuration file.")
        data = source.read(MAX_CONFIG + 1)
        if len(data) > MAX_CONFIG:
            raise ValueError("Steam configuration exceeds the size limit.")
        return data, info


def signature(info):
    return info.st_dev, info.st_ino, info.st_size, info.st_mtime_ns, info.st_ctime_ns


def replace_config(path, original, content, info):
    with os.fdopen(os.open(path, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK), "rb") as source:
        fcntl.flock(source, fcntl.LOCK_EX | fcntl.LOCK_NB)
        if source.read(MAX_CONFIG + 1) != original or signature(os.fstat(source.fileno())) != signature(info):
            raise ValueError("Steam configuration changed while applying Unturned launch options.")
        with tempfile.NamedTemporaryFile(dir=path.parent, delete=False) as file:
            temporary = Path(file.name)
            try:
                os.fchmod(file.fileno(), stat.S_IMODE(info.st_mode))
                file.write(content)
                file.flush()
                os.fsync(file.fileno())
                if signature(path.lstat()) != signature(info):
                    raise ValueError("Steam configuration changed while applying Unturned launch options.")
                temporary.replace(path)
            finally:
                temporary.unlink(missing_ok=True)



def warmed_unturned(steam):
    library = steam / "steamapps"
    executable = library / "common/Unturned/Unturned.exe"
    if not (library / "appmanifest_304930.acf").is_file() or not executable.is_file():
        return False
    if not executable.resolve().is_relative_to(steam):
        return False
    with executable.open("rb") as stream:
        return stream.read(2) == b"MZ"


def validate_graphics(home):
    assets = home / ".cache/steaming-apple/terraria-venus"
    manifest = assets / "share/vulkan/icd.d/virtio_icd.aarch64.json"
    driver = assets / "lib/libvulkan_virtio.so"
    shim = assets / "probe-align-glibc.so"
    for path in (manifest, driver, shim):
        if path.resolve(strict=True) != path or not path.is_file():
            raise ValueError("Unturned graphics assets are unavailable.")
    for path in (driver, shim):
        with path.open("rb") as stream:
            header = stream.read(20)
        if header[:6] != b"\x7fELF\x02\x01" or header[18:20] != b"\xb7\x00":
            raise ValueError("Unturned graphics assets are incompatible.")
    if Path(json.loads(manifest.read_text())["ICD"]["library_path"]) != driver:
        raise ValueError("The Vulkan driver manifest does not reference the expected driver.")


def configure():
    if os.getuid() != GUEST_UID or Path.home().resolve() != GUEST_HOME:
        return "disabled"
    if MARKER.is_symlink() or not MARKER.is_file() or MARKER.read_bytes() != b"304930\n":
        return "disabled"

    receipt = GUEST_HOME / RECEIPT
    if os.path.lexists(receipt):
        return "already_configured"
    candidates = []
    for path in config_paths(GUEST_HOME):
        data, info = read_config(path)
        application, option = application_options(data)
        if application is not None:
            candidates.append((path, data, info, option))
    if len(candidates) != 1:
        return "profile_unavailable"
    path, original, info, option = candidates[0]
    if option is not None and option[0]:
        return "preserved"

    if ROOT.joinpath("launch.sh").is_symlink() or not ROOT.joinpath("launch.sh").is_file():
        raise ValueError("The Unturned launcher is unavailable.")
    validate_graphics(GUEST_HOME)
    if receipt.parent.resolve() != receipt.parent:
        raise ValueError("Unexpected Unturned receipt directory.")
    receipt.parent.mkdir(parents=True, mode=0o700, exist_ok=True)
    updated = updated_options(original)
    replace_config(path, original, updated, info)
    saved, _ = read_config(path)
    if saved != updated:
        raise ValueError("Could not verify the saved Unturned launch option.")
    with receipt.open("xb") as file:
        os.fchmod(file.fileno(), 0o600)
        file.write(b"304930\n")
        file.flush()
        os.fsync(file.fileno())
    return "configured"
