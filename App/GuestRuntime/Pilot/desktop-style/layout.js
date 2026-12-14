(function () {
    const settings = ConfigFile("steaming-apple-desktoprc", "DesktopProfile");
    const previous = settings.readEntry("State");

    const desktopsOnScreen = desktops().filter(function (desktop) { return desktop.screen >= 0; });
    const layout = panels();
    if (desktopsOnScreen.length === 0 || layout.length === 0 || layout[0].screen < 0) return;

    const kickoff = "org.kde.plasma.kickoff";
    const pager = "org.kde.plasma.pager";
    const tasks = "org.kde.plasma.icontasks";
    const separator = "org.kde.plasma.marginsseparator";
    const tray = "org.kde.plasma.systemtray";
    const clock = "org.kde.plasma.digitalclock";
    const showDesktop = "org.kde.plasma.showdesktop";
    const inputMethod = "org.kde.plasma.kimpanel";
    const clipboard = "org.kde.plasma.clipboard";
    const stockWidgets = [kickoff, pager, tasks, separator, tray, clock, showDesktop];
    const stockPins = [
        "applications:systemsettings.desktop", "applications:org.kde.discover.desktop",
        "preferred://filemanager", "preferred://browser"
    ];
    const oldPins = ["applications:steam.desktop", "applications:org.kde.dolphin.desktop"];
    const previousPins = oldPins.concat([
        "applications:local.steamingapple.WebBrowsers.desktop", "applications:systemsettings.desktop"
    ]);
    const defaultPins = previousPins.slice(0, -1).concat([
        "applications:steamingapple-appearance.desktop", "applications:steamingapple-mixer.desktop"
    ]);

    function list(value) {
        return String(value || "").split(",").filter(function (entry) { return entry !== ""; });
    }

    function sameWidgets(widgets, expected) {
        const kinds = widgets.map(function (item) { return item.type; });
        const core = kinds.filter(function (kind) { return kind !== inputMethod; });
        return kinds.length - core.length <= 1 && core.length === expected.length &&
            expected.every(function (kind) { return core.indexOf(kind) !== -1; });
    }

    const panel = layout[0];
    const widgets = panel.widgets();
    const find = function (kind) { return widgets.find(function (item) { return item.type === kind; }); };
    function hideClipboard(visiblePanel) {
        const trayWidget = visiblePanel.widgets().find(function (item) { return item.type === tray; });
        if (!trayWidget) return true;
        const trayId = Number(trayWidget.readConfig("SystrayContainmentId"));
        const systemTray = trayId > 0 ? desktopById(trayId) : trayWidget;
        if (!systemTray) return false;
        systemTray.currentConfigGroup = ["General"];
        const knownItems = list(systemTray.readConfig("knownItems"));
        if (knownItems.length === 0) return false;
        if (knownItems.indexOf(clipboard) === -1) {
            systemTray.writeConfig("knownItems", knownItems.concat([clipboard]));
        }
        ["extraItems", "shownItems", "hiddenItems"].forEach(function (key) {
            const items = list(systemTray.readConfig(key));
            if (items.indexOf(clipboard) !== -1) {
                systemTray.writeConfig(key, items.filter(function (item) { return item !== clipboard; }));
            }
        });
        systemTray.reloadConfig();
        return true;
    }

    if (settings.readEntry("Clipboard") !== "hidden-v1") {
        const visiblePanels = layout.filter(function (item) { return item.screen >= 0; });
        if (visiblePanels.every(hideClipboard))
            settings.writeEntry("Clipboard", "hidden-v1");
    }
    if (["applied-v4", "applied-v5", "kept-v5"].indexOf(previous) !== -1) return;
    const migratingKeptPanel = previous === "kept-v4";

    const taskManager = find(tasks);
    if (taskManager) taskManager.currentConfigGroup = ["General"];
    const pinned = taskManager ? list(taskManager.readConfig("launchers")) : [];
    if (previous === "applied-v3" || previous === "kept-v3") {
        const usesPreviousPins = layout.length === 1 && !panel.locked && pinned.join(",") === previousPins.join(",");
        if (usesPreviousPins) {
            taskManager.writeConfig("launchers", defaultPins);
            taskManager.reloadConfig();
        }
        settings.writeEntry("State", usesPreviousPins ? "applied-v5" : "kept-v5");
        return;
    }
    const stockHeight = 2 * Math.floor(gridUnit * 2.5 / 2);
    const hasPanelOpacity = typeof panel.opacity === "string";
    const panelSettings = ConfigFile(ConfigFile("plasmashellrc", "PlasmaViews"));
    panelSettings.group = "Panel " + panel.id;
    const hasSavedOpacity = panelSettings.keyList.indexOf("panelOpacity") !== -1;
    const implicitTranslucency = panel.floating && panel.opacity === "translucent" && !hasSavedOpacity;
    const defaultOpacity = !hasPanelOpacity || panel.opacity === "adaptive";
    const original = taskManager && panel.lengthMode === "fill" && panel.height === stockHeight &&
        panel.alignment === "center" && panel.offset === 0 && (defaultOpacity || implicitTranslucency) && (!migratingKeptPanel || !hasSavedOpacity) && panel.hiding === "none" &&
        sameWidgets(widgets, stockWidgets) && (taskManager.configKeys.indexOf("launchers") < 0 ||
            pinned.join(",") === stockPins.join(","));
    const oldDefault = previous === "applied-v2" && panel.lengthMode === "fit" && panel.alignment === "center" &&
        panel.height === 42 && panel.floating && panel.offset === 0 && defaultOpacity &&
        panel.hiding === "none" && sameWidgets(widgets, stockWidgets.slice(0, -1)) &&
        pinned.join(",") === oldPins.join(",");
    const eligible = previous !== "kept-v2" && layout.length === 1 && panel.location === "bottom" &&
        !panel.locked && (original || oldDefault);

    function isDefaultWallpaper(path) {
        return path === "" || path === "Next" || path === "/usr/share/wallpapers/Next" ||
            /^\/usr\/share\/wallpapers\/Next\/contents\/images(?:_dark)?\/[a-zA-Z0-9._-]+$/.test(path) ||
            path === "/usr/share/wallpapers/Steam Deck Logo Default.jpg";
    }

    function setWallpaper(desktop) {
        if (desktop.wallpaperPlugin && desktop.wallpaperPlugin !== "org.kde.image") return;
        desktop.currentConfigGroup = ["Wallpaper", "org.kde.image", "General"];
        const value = String(desktop.readConfig("Image") || "");
        let path = value.replace(/^file:\/\//, "");
        try { path = decodeURI(path); } catch (error) { return; }
        if (!isDefaultWallpaper(path)) return;
        desktop.wallpaperPlugin = "org.kde.image";
        desktop.writeConfig("Image",
            "file:///usr/local/share/wallpapers/steaming-blue-hour/contents/images/3840x2160.jpg");
        desktop.reloadConfig();
    }

    if (!eligible) {
        if (!migratingKeptPanel) desktopsOnScreen.forEach(setWallpaper);
        settings.writeEntry("State", "kept-v5");
        return;
    }

    taskManager.writeConfig("launchers", defaultPins);
    taskManager.writeConfig("fill", false);
    taskManager.reloadConfig();

    const launcher = find(kickoff);
    launcher.currentConfigGroup = ["General"];
    if (!launcher.readConfig("icon") || launcher.readConfig("icon") === "start-here-kde-symbolic") {
        launcher.writeConfig("icon", "view-grid-symbolic");
    }
    if (launcher.configKeys.indexOf("appNameFormat") < 0) launcher.writeConfig("appNameFormat", 0);
    if (launcher.configKeys.indexOf("highlightNewlyInstalledApps") < 0) {
        launcher.writeConfig("highlightNewlyInstalledApps", false);
    }
    launcher.reloadConfig();

    const digitalClock = find(clock);
    digitalClock.currentConfigGroup = ["Appearance"];
    if (digitalClock.configKeys.indexOf("showDate") < 0) {
        digitalClock.writeConfig("showDate", false);
        digitalClock.reloadConfig();
    }
    find(pager).remove();
    const desktopButton = find(showDesktop);
    if (desktopButton) desktopButton.remove();

    panel.alignment = "center";
    panel.lengthMode = "fit";
    panel.height = 46;
    panel.floating = true;
    if (hasPanelOpacity && !implicitTranslucency) panel.opacity = "opaque";
    if (!migratingKeptPanel) {
        if (["default", "Vapor", "com.valve.vapor"].indexOf(theme) !== -1) theme = "breeze-dark";
        desktopsOnScreen.forEach(setWallpaper);
    }
    settings.writeEntry("State", "applied-v5");
}());
