#!/bin/sh
# Apply the Steaming Apple panel to the factory layout once per guest user.
set -eu

profile=steaming-apple-desktoprc
profile_group=DesktopProfile

if [ "$(id -u)" = 0 ] || ! command -v busctl >/dev/null || ! command -v kreadconfig6 >/dev/null; then
    exit 0
fi

profile_state() {
    kreadconfig6 --file "$profile" --group "$profile_group" --key State --default pending
}

case "$(profile_state)" in
    applied-v2|kept-v2) exit 0 ;;
esac

script=$(cat <<'PLASMA_JS'
(function () {
    const settings = ConfigFile("steaming-apple-desktoprc", "DesktopProfile");
    const state = settings.readEntry("State");
    if (state === "applied-v2" || state === "kept-v2") {
        return;
    }

    const layout = panels();
    if (layout.length === 0) {
        return;
    }
    function keepLayout() {
        settings.writeEntry("State", "kept-v2");
    }

    const factory = [
        "org.kde.plasma.kickoff",
        "org.kde.plasma.pager",
        "org.kde.plasma.icontasks",
        "org.kde.plasma.marginsseparator",
        "org.kde.plasma.systemtray",
        "org.kde.plasma.digitalclock",
        "org.kde.plasma.showdesktop"
    ];
    const panel = layout[0];
    if (panel.screen < 0) {
        return;
    }
    if (layout.length !== 1 || panel.locked || panel.location !== "bottom" || panel.lengthMode !== "fill") {
        keepLayout();
        return;
    }
    const widgets = panel.widgets();
    const core = widgets.filter(widget => widget.type !== "org.kde.plasma.kimpanel");
    if (core.length !== factory.length || !factory.every(type => core.some(widget => widget.type === type)) ||
        widgets.length > core.length + 1) {
        keepLayout();
        return;
    }

    const tasks = core.find(widget => widget.type === "org.kde.plasma.icontasks");
    tasks.currentConfigGroup = ["General"];
    const defaultLaunchers = "applications:systemsettings.desktop,applications:org.kde.discover.desktop,preferred://filemanager,preferred://browser";
    if (!tasks.configKeys.includes("launchers") || String(tasks.readConfig("launchers")) === defaultLaunchers) {
        tasks.writeConfig("launchers", "applications:steam.desktop,applications:org.kde.dolphin.desktop");
    }
    tasks.writeConfig("fill", false);
    const clock = core.find(widget => widget.type === "org.kde.plasma.digitalclock");
    clock.currentConfigGroup = ["Appearance"];
    if (clock.configKeys.indexOf("showDate") < 0) {
        clock.writeConfig("showDate", false);
    }
    core.find(widget => widget.type === "org.kde.plasma.showdesktop").remove();

    panel.alignment = "center";
    panel.lengthMode = "fit";
    panel.height = 42;
    panel.floating = true;
    if (["default", "Vapor", "com.valve.vapor"].indexOf(theme) >= 0) {
        theme = "breeze-dark";
    }
    settings.writeEntry("State", "applied-v2");
}());
PLASMA_JS
)

attempt=0
while [ "$attempt" -lt 20 ]; do
    case "$(profile_state)" in
        applied-v2)
            printf '%s\n' 'STEAMING_DESKTOP_PROFILE_APPLIED'
            exit 0
            ;;
        kept-v2)
            printf '%s\n' 'STEAMING_DESKTOP_PROFILE_CUSTOM_LAYOUT_KEPT'
            exit 0
            ;;
    esac
    busctl --user --timeout=2s call org.kde.plasmashell /PlasmaShell \
        org.kde.PlasmaShell evaluateScript s "$script" >/dev/null 2>&1 || true
    sleep 1
    attempt=$((attempt + 1))
done

printf '%s\n' 'STEAMING_DESKTOP_PROFILE_PENDING'
