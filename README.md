<div align="center">

# Steaming Apple

**SteamOS in a window on Apple Silicon.**

A focused macOS app for opening Steam, navigating your library,<br>
and running a SteamOS guest without leaving your Mac.

[Explore the source](#inside-the-project) · [Build status](#building-the-app) · [Contributing](#contributing)

<sub>macOS 14+ &nbsp; · &nbsp; Apple Silicon &nbsp; · &nbsp; Source version 0.3.41</sub>

</div>

---

## Open. Play. Return.

Steaming Apple runs a SteamOS guest in a dedicated macOS window and opens directly into Steam's gaming interface. The project brings the virtual machine, display, input and Steam experience together in one app.

| | |
| :--- | :--- |
| **Direct to Steam** | Start in Steam's gaming interface and navigate your library. |
| **Browser overlay** | Open or close the in-app browser with **Shift + Tab**. |
| **Controller input** | Forward supported controller input to the guest. |
| **Built for Mac** | An Apple Silicon host app with a Metal display path. |

## Building the app

The source in this repository is the current **0.3.41** project code. The local build also uses separately prepared guest boot assets and third-party runtimes that are not included here. A fresh clone is therefore **not yet sufficient to build or run the complete app**.

The repository does not contain SteamOS images, virtual disks, Steam account data or installed games. Steam and SteamOS are distributed separately by Valve and are subject to their own terms.

## Inside the project

- [App/Sources](App/Sources) — the Swift macOS app, display, audio and input handling.
- [App/GuestRuntime](App/GuestRuntime) — guest runtime and Linux session integration.
- [App/Build](App/Build) — build scripts, app resources and configuration.

## Contributing

Issues and pull requests are welcome. When reporting a problem, include your macOS version, Mac model, steps to reproduce it and the result you expected. Please remove personal information and account details from logs before sharing them.

## Project status

The app is under active development. Responsiveness, scrolling, frame pacing and game compatibility are ongoing areas of work. Performance and compatibility depend on the guest workload and configuration.

Third-party components retain their respective license notices. Steam and SteamOS are trademarks of Valve Corporation.

---

<div align="center"><sub>Made for playing on Mac.</sub></div>
