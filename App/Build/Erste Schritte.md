# Steaming Apple · Vorschau

Steaming Apple startet das offizielle ARM64-SteamOS von Valve mit einem Linux-Desktop in einem macOS-Fenster. Diese Vorschau ist für Apple Silicon und wurde auf einem MacBook Air mit M5 getestet. Die App ist lokal signiert. Für eine öffentliche macOS-Veröffentlichung steht die Developer-ID-Signatur mit Notarisierung noch aus.

## Einrichten

1. Entpacke den Ordner **Steaming Apple** an einen beschreibbaren Ort auf dem Mac. Lass **Steaming Apple.app** neben dem Ordner **Local**.
2. Öffne die App. Lade über **SteamOS-Abbild laden** das Steam-Frame-Wiederherstellungsabbild nach Valves Bedingungen herunter. Wähle die komprimierte Datei in der App aus. Falls Valve inzwischen eine neuere Datei anbietet, verwende nach Zustimmung zu Valves Bedingungen das geprüfte Steam-Frame-Abbild. [Valve-Downloadseite und Lizenz](https://store.steampowered.com/steamos/download/?ver=steamframe) · [Geprüftes Abbild direkt von Valve](https://steamdeck-images.steamos.cloud/recovery/steamframe-oobe-repair-20260922.5153644-0.3.0.img.bz2)
3. Lade über **Alpine-Startumgebung laden** `alpine-virt-3.22.8-aarch64.iso` und wähle die ISO in der App aus. [Offizieller Alpine-Download](https://dl-cdn.alpinelinux.org/alpine/v3.22/releases/aarch64/alpine-virt-3.22.8-aarch64.iso)
4. Klicke **SteamOS starten**. Der erste Start erstellt und prüft eine lokale ext4-Systemkopie und richtet den Benutzerbereich ein. Danach startet Steam im Linux-Desktop. Öffne **Steam** bei Bedarf über das Anwendungsmenü.
5. Öffne zum Scannen in der Steam-Mobile-App **Steam Guard → QR-Code scannen**. Mit **Vergrößern** in Steaming Apple kannst du den Anmeldebereich heranzoomen. Alternativ gib im Steam-Fenster deinen Kontonamen und dein Passwort ein und bestätige die Anfrage in Steam Guard. [Steam-Support](https://help.steampowered.com/de/faqs/view/7EFD-3CAE-64D3-1C31)

Plane für die Ersteinrichtung rund 25 GB freien Speicher auf dem Mac ein. Die fertige Systemkopie liegt unter `Local/Valve/SteamRoot.raw` und belegt auf dem getesteten Mac rund 9,2 GiB. `Local/State/Home.raw` enthält den Benutzerbereich mit Steam-Daten. Der Benutzerdatenträger kann bis 80 GiB wachsen und belegt auf dem Mac die tatsächlich geschriebenen Daten. Fahre SteamOS vor dem Verschieben oder Sichern des Ordners über **Herunterfahren** in der App herunter.

Beim Beenden mit **⌘Q** speichert Steaming Apple die laufende Sitzung, sofern macOS das Fortsetzen unterstützt. Beim nächsten Öffnen setzt die App diese Sitzung automatisch fort. **Herunterfahren** beendet SteamOS regulär und führt beim nächsten Start zu einem Kaltstart. Der gespeicherte Zustand ist lokal verschlüsselt und an diesen Mac gebunden.

## Getestet

Das Steam-Anmeldefenster wurde im ext4-Test erreicht. OpenTTD wurde unter SteamOS aus dem Debian-ARM64-Paket gestartet und speicherte eine Partie. Die Vorschau verwendet virtuelle 2D-Grafik und OpenGL mit CPU-Rendering. Einzelne Teststarts meldeten Fehler im Gastkernel. Längere Spielsitzungen und Starts aus der Steam-Bibliothek sind noch offen. [Mesa-Quellpaket und Lizenz](https://packages.debian.org/trixie/mesa-libgallium)
