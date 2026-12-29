# PingScope 0.5.4

**One-time update for Mac DMG users.** If you installed 0.5.3 or earlier from a DMG, quit PingScope, [download the latest DMG](https://keithah.github.io/pingscope/#download), and drag PingScope into Applications. Choose Replace, then reopen the app. This installs the new update signing key. Future updates work in the app again.

App Store and TestFlight users can update as usual.

## Mac

- Resize the status window to see more samples. The graph and sample list share one scroll area, and the All Hosts legend sits below the graph.
- Drag the overlay from its content. Click a host address to copy it, or right-click to open it.
- Keep menus open as new results arrive. The popover now takes focus when opened and dismisses on outside clicks.
- When choosing a default, the menu bar prefers an internet host over the local router. You can still select the router yourself.

## Monitoring and history

- Fixed cases where a permission prompt or settings change could suppress the next outage alert.
- HTTPS checks measure the first response. Server errors in the 500–599 range now count as failures.
- Clearing PingScope data in iCloud or resetting encrypted data pauses sync. Local hosts and history remain on the device. Turn sync on again to resume.
- Improved recovery from stalled probes, network changes and unexpected Starlink readings.
- Preserve latency spikes and failures in history graphs. Exports handle spreadsheet formulas and private network details more carefully.
- Fixed CloudKit retries and deletions so interrupted sync is less likely to lose edits or bring back removed hosts. iCloud Sync remains opt-in.

## iPhone

- Keep stopped sessions stopped after relaunch and show inactive hosts as idle.
- In All Hosts, the starred row now shows its live graph and latency even after switching hosts or relaunching.
- History refreshes when you open the map, switch between Pins and Heat, or collect your first location-tagged readings.
- Monitoring can start even if iOS takes too long to return notification settings or you're still deciding whether to allow alerts.
- Improved widget refreshes, notification delivery and Live Activity updates when monitoring changes.

## Release

- Version: 0.5.4
- Build: 99
