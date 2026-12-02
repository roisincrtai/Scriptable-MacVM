# MacVM icons

Twenty original vector icon designs for MacVM (1024×1024 SVG, macOS
squircle grid: 824×824 shape at 100,100, corner radius 185).

The app icon is **`macvm-icon-02-window-in-window.svg`** by default.
`src/scripts/build.sh` renders it into `MacVM.app/Contents/Resources/AppIcon.icns` with
`make-icns.sh` (macOS's own `sips` + `iconutil`). Use another design with:

```bash
MACVM_ICON=src/share/icon/macvm-icon-14-window-grid.svg src/scripts/build.sh
```

| # | File |
|---|---|
| 1 | macvm-icon-01-nested-screens.svg |
| 2 | macvm-icon-02-window-in-window.svg (default) |
| 3 | macvm-icon-03-stacked-layers.svg |
| 4 | macvm-icon-04-screen-cube.svg |
| 5 | macvm-icon-05-chip-window.svg |
| 6 | macvm-icon-06-terminal.svg |
| 7 | macvm-icon-07-vm-laptop.svg |
| 8 | macvm-icon-08-concentric-monitors.svg |
| 9 | macvm-icon-09-orbit.svg |
| 10 | macvm-icon-10-host-and-guest.svg |
| 11 | macvm-icon-11-ghost-monitor.svg |
| 12 | macvm-icon-12-unboxed-screen.svg |
| 13 | macvm-icon-13-snapshot-shutter.svg |
| 14 | macvm-icon-14-window-grid.svg |
| 15 | macvm-icon-15-gear-screen.svg |
| 16 | macvm-icon-16-m-windows.svg |
| 17 | macvm-icon-17-portal.svg |
| 18 | macvm-icon-18-disk-and-window.svg |
| 19 | macvm-icon-19-minimal.svg |
| 20 | macvm-icon-20-power-screen.svg |
