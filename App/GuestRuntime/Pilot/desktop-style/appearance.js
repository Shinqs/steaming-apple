function customizeDesktop(request) {
    function currentPanelSettings(panel) {
        return {
            id: panel.id,
            location: panel.location,
            lengthMode: panel.lengthMode,
            opacity: typeof panel.opacity === "string" ? panel.opacity : null,
            height: panel.height,
            hiding: panel.hiding,
            floating: typeof panel.floating === "boolean" ? panel.floating : null,
            locked: panel.locked
        };
    }

    function currentDesktop() {
        return desktopForScreen(0);
    }

    function wallpaper(desktop) {
        if (!desktop || desktop.wallpaperPlugin !== "org.kde.image") return null;
        desktop.currentConfigGroup = ["Wallpaper", "org.kde.image", "General"];
        return String(desktop.readConfig("Image") || "");
    }

    if (request.panel) {
        const panel = panelById(request.panel.id);
        if (!panel || panel.locked || panel.screen < 0) throw new Error("Die Taskleiste ist nicht verfügbar.");
        const changes = request.panel.changes;
        for (const key of ["location", "lengthMode", "opacity", "height", "hiding", "floating"]) {
            if (Object.prototype.hasOwnProperty.call(changes, key)) panel[key] = changes[key];
        }
    }

    const desktop = currentDesktop();
    if (request.wallpaper) {
        if (!desktop || desktop.locked) throw new Error("Der Desktop ist nicht verfügbar.");
        desktop.wallpaperPlugin = "org.kde.image";
        desktop.currentConfigGroup = ["Wallpaper", "org.kde.image", "General"];
        desktop.writeConfig("Image", request.wallpaper);
        desktop.reloadConfig();
    }

    return {
        panels: panels().filter(function (panel) { return panel.screen >= 0; }).map(currentPanelSettings),
        wallpaper: wallpaper(desktop)
    };
}
