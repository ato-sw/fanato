# Fanato

A native macOS menu bar app from Ato. Choose **CPU** or **GPU** and set two temperatures on one slider. Fanato keeps airflow low near your target, adds airflow during sustained work and responds to hot spots in either group. The aperture spins with measured fan activity and respects Reduce Motion. You can show the selected average beside it.

<img src="docs/menu.png" width="318" alt="Fanato demo with a CPU temperature of 62 degrees Celsius and a 70 degree target">

**Apple silicon · macOS 27 or later.** Fanato starts in monitoring mode. Adaptive cooling is experimental and relies on undocumented AppleSMC behavior. We've tested live cooling on one M2 Max MacBook Pro (Mac14,6). Full recovery testing is still pending. Other models are unverified. Keep macOS in charge until your model passes [supervised validation](docs/hardware-validation.md).

## Installing and removing Fanato

When a signed DMG is available, download it and its SHA-256 file from [GitHub Releases](https://github.com/ato-sw/fanato/releases). [Verify the download](docs/release.md#verify-and-install), open the disk image, drag Fanato to Applications and eject the image. Launch Fanato from Applications before authorizing the optional helper.

Before updating or removing Fanato, switch off Adaptive cooling, confirm both fans (or the single fan) show **Auto** in Diagnostics and quit. The privileged helper stays registered after quit. To remove Fanato, disable its background item in System Settings → General → Login Items & Extensions before moving the app to the Trash.

## Using Fanato

1. Click the aperture in the menu bar. Monitoring needs no helper. The dial shows the selected group's latest average. Turn on the menu bar temperature option to see this reading with the panel closed.
2. Set **Target** (45–85 °C) and **Full speed** (50–100 °C). The handles stay at least 5 °C apart. New installations start in monitoring mode at 70 and 90 °C.
3. On a supported Ato-signed build, install the cooling helper from the panel and approve it in System Settings if prompted. Enabling the helper and switching on adaptive cooling are separate actions.
4. Quit with the power button or Command-Q. Fanato stops adaptive cooling and returns the fans to macOS. If the app cannot confirm the handoff, stop heavy workloads and check automatic control before continuing.

**To resume cooling when you reopen Fanato**, leave Adaptive cooling on when quitting. After a successful session and a confirmed handoff, the next launch checks the saved settings, helper approval and fresh sensor readings before starting a new session. Turn the switch off before quitting to stay in monitoring mode next time. A failed start, a cooling fault or an unconfirmed handoff requires you to turn it on again.

Only one controller should manage the fans at a time. Fanato needs one or two fans with readable limits and working CPU and GPU sensor groups. Fanless Macs have no active cooling to manage. Some Macs reject direct fan mode changes. Fanato avoids firmware diagnostic overrides and stops if it cannot confirm a command.

If the aperture is hidden in a crowded menu bar, open Fanato again from Finder or Spotlight. An already running copy opens its controls in a centered window.

## Reading the diagnostics

Open **Diagnostics** beside the power button. Each group shows its average alongside its hottest reading and sensor key. Filter by name, sensor key, group or status. **Copy all** copies a report to the local clipboard. It includes fan modes, RPM targets and limits, temperature readings and any active error.

The inventory scans temperature-related AppleSMC keys while the panel is open. Some keys are limits, inactive slots or duplicates. Only recognized, valid CPU and GPU readings participate in control. A bank of CPU sensors can become inactive together. Those readings are excluded from the average. The inventory refreshes separately from the controller, so temperatures can differ slightly. A partial scan means some data was unavailable.

<img src="docs/diagnostics.png" width="368" alt="Diagnostics demo with peak CPU and GPU readings, fan modes and a searchable list of SMC keys">

If a fan shows **Manual** while Fanato is off, check its mode in Diagnostics. Return any manual fans to **Auto** with a trusted fan utility and quit that utility. Verify every fan remains on **Auto**. A mode key alone cannot identify which app changed it. A delayed response to Fanato's own request is also possible. Authorizing the helper does not transfer ownership of the fans.

After an update, macOS can keep an older helper running. Fanato uses a versioned control request that the old helper rejects before changing a fan. If Fanato reports that the helper needs updating, leave adaptive cooling off and restart your Mac to load the bundled helper.

### Recording a cooling session

In **Diagnostics**, turn on **Log cooling data**. Leave the panel closed while working normally. The log records the temperatures shown in the menu, the helper's readings and speed requests during adaptive cooling, and session events. Turn logging off when finished. This switch controls the optional JSONL files. macOS system logs can still contain session events, temperatures and sensor errors.

The app keeps the files in `~/Library/Logs/Fanato/` on this Mac. The current file is `cooling.jsonl`. When it reaches 16 MiB the app keeps up to two previous files, `cooling.1.jsonl` and `cooling.2.jsonl`. The files include timestamps and thermal activity that may reveal when the Mac was in use. Fanato does not upload them. Turn logging off before deleting the files in Finder.

For a useful comparison, record a few minutes of light work, a typical sustained workload and its cooldown. Note the approximate time of any unexpected noise. See [reading a cooling log](docs/design.md#reading-a-cooling-log) for how to interpret the samples.

## How it responds

About every two seconds the helper takes its own readings. The selected group's average drives the regular curve. On the M2 Max Mac14,6 the CPU estimate gives equal weight to each active performance bank and the efficiency bank. The GPU estimate uses eight probes. Diagnostics distinguishes readings that contribute to the average from those used only to detect peaks. Other Macs use a generic list of eligible readings.

With the default settings and no hot spots, the regular curve stays at each fan's minimum through 65 °C and reaches 10% of the available speed range at 70 °C. Above target it responds to how hot the group is, how quickly it is warming and how long it stays hot. The learned idle baseline is for reference. Fanato eases back down as the workload ends. It can slow the fans more quickly once the average is below target and both CPU and GPU peaks are more than 8 °C below the full-speed setting.

With the defaults, sustained peaks above 82 °C raise the minimum requested speed. A primary CPU or GPU sensor reaching **Full speed** (90 °C by default) requests maximum airflow immediately. On Mac14,6 a brief spike on a secondary probe gets a proportional response first. At the default threshold, a second consecutive reading at or above 90 °C or a single reading at 95 °C requests maximum airflow. Fanato also requests maximum airflow immediately if a peak reaches the threshold when control begins. See [how a reading becomes an RPM](docs/design.md#how-a-reading-becomes-an-rpm) for examples.

Fanato returns control to macOS when the system reports [serious](https://developer.apple.com/documentation/foundation/processinfo/thermalstate-swift.enum/serious) or critical thermal pressure. Lost telemetry, stale updates, unconfirmed handoff, manual mode conflicts and sustained fan underspeed also stop adaptive cooling. These conditions require a fresh opt-in. The temperature curve uses engineering defaults for testing. The target is a cooling goal and may be unreachable under heavy load or in warm surroundings.

The app never sends raw keys or RPM commands. A bundled launch daemon checks the client's signature, validates the request and journals fan ownership before writes. The client checks the helper's signature too. Handoff is attempted on stop, disconnect, sleep and timeout. Recovery after helper failure depends on launchd and a responsive SMC. After a crash during handoff, an outdated ownership record can cause the helper to release a fan another utility has since claimed.

## Build and test

Use Xcode 27 with its command line tools on an Apple silicon Mac running macOS 27.

```sh
swift test --enable-code-coverage
swift run Fanato --demo
```

Demo mode uses sample data without opening AppleSMC or installing the helper. An ordinary local build can monitor hardware. The test suite uses fake transports for writes. To include the optional read-only hardware tests on a physical Mac, use `FANATO_PROBE=1 FANATO_READ_ONLY_PROBE=1 FANATO_MEAN_PROBE=1 swift test`. The mean and peak check samples the same sensor connection 18 times over about 35 seconds.

See [packaging and releases](docs/release.md) for app bundle instructions and [design notes](docs/design.md) for the hardware research. The Swift package has no third-party dependencies. The aperture is adapted from Ato's studio mark.

## License

[MIT](LICENSE) © 2026 Ato LLC.
