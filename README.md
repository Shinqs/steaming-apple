# Steaming Apple

Steaming Apple is a macOS application for running a SteamOS guest in a dedicated window on Apple Silicon. The current source version is 0.3.41. It starts into Steam and includes an in-app browser, input and controller forwarding, and a Metal display path.

The project is under active development. SteamOS and Steam are provided separately by Valve and are subject to their own terms and licenses. Third-party components retain their respective license notices.

## Source and build

The Swift host code is in App/Sources and guest integration code is in App/GuestRuntime. The local build scripts depend on separately prepared files under Local, including guest boot assets and third-party runtimes. Those files, virtual disks, and account data are excluded from this repository. A fresh clone therefore does not yet include everything needed to produce the local app build.
