# Steaming Apple für macOS

Diese SwiftUI-App bindet einen ARM64-Linux-Gast über Apples Virtualization Framework ein. Das SteamOS-Abbild, der Gastkernel, das Initramfs und die VM-Daten liegen unter `Local` neben der App. Siehe [Projektübersicht](../README.md) für Start, Aufbau und geprüften Stand.

`Build/build.sh` kompiliert und signiert das Bundle lokal mit Xcode.
