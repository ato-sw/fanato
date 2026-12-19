# Fanato

Fanato is a free, open-source fan controller for Mac. Set a temperature you’d like to stay near during a long build or render. Fanato gradually speeds up the fans as your Mac heats up and quiets them as the work winds down.

<p align="center">
  <img src="docs/menu.png" width="318" alt="Fanato demo showing a 62 °C CPU average, two fan speeds and the cooling slider">
</p>

## Get started

Requires **Apple silicon and macOS 27 or later**. Fanless Macs are limited to temperature monitoring.

[Download the latest release](https://github.com/ato-sw/fanato/releases/latest) and open the signed DMG. Drag Fanato to Applications, eject the disk image and launch Fanato from Applications.

If you open Fanato from the disk image, choose **Quit Fanato** and install it first. **Continue Monitoring** lets you view readings from the disk image without changing your saved settings. If Fanato can’t verify its signature, [check your copy](docs/reporting-issues.md#if-fanato-cant-verify-the-app) before you install it.

Fanato starts in monitoring mode. Click the menu bar icon and choose **CPU** or **GPU**. Select **Show temperature in menu bar** to keep the average visible when you close the panel. Monitoring needs no helper.

## Adaptive cooling

Adaptive cooling needs one or two controllable fans and readings from both CPU and GPU. We’ve tested it on an M2 Max MacBook Pro. Support varies by model.

1. Return other fan controllers to Auto, then quit them.
2. Click **Install cooling helper** and approve it in System Settings if prompted.
3. Choose **CPU** or **GPU** to guide cooling. Fanato watches both for hot spots.
4. Set **Target** for the selected average. **Full speed** applies to either the CPU or GPU average. Start with 70 °C and 90 °C.
5. Turn on **Adaptive cooling**.

With a 90 °C full-speed setting, a 75 °C CPU average and one 91 °C sensor reading won’t send the fans to maximum. Repeated hot spots above 90 °C can gradually increase cooling. A valid reading of 100 °C or more on a monitored CPU or GPU sensor requests maximum speed immediately.

**Waiting for fans** means at least one fan is idle. Leave the switch on. Fanato can take over when all fans report Auto and both temperature readings are available. Until then, macOS decides when to start the fans, even above your target.

**Waiting for GPU** means the fans are ready and Fanato is waiting for a valid GPU temperature. macOS still controls cooling. If you quit during this wait, turn adaptive cooling on again the next time you open Fanato.

Adaptive cooling has no time limit. If a delayed update interrupts cooling, macOS takes over. Fanato checks the sensors and fan modes again before reconnecting. Switch off adaptive cooling at any time to cancel.

Switch off cooling or quit Fanato to return control to macOS. After a clean quit with cooling on, Fanato can resume when you reopen it. After sleep or a sensor error, turn cooling back on manually.

If you see **Fan control unconfirmed**, stop heavy work and check **Diagnostics**. Verify that every fan shows **Auto** before trying again.

## Updates

Open Fanato in the menu bar to see the installed version and build number. Choose **Check Now** to look for a newer release on GitHub. Fanato also checks weekly while it’s running. The gear next to the version lets you turn weekly checks off or opt into macOS notifications. Checks never include cooling data or logs.

New versions appear in the panel even if you leave macOS notifications off. Choose **Install & Restart** when you’re ready. Fanato verifies the update and hands cooling back to macOS before restarting. If you’re on 1.0.0, [download the latest DMG](https://github.com/ato-sw/fanato/releases/latest) to get the updater.

## Feedback and support

[Share feedback](https://github.com/ato-sw/fanato/issues/new?template=feedback.yml) or [report a bug](https://github.com/ato-sw/fanato/issues/new?template=bug.yml). If the fans behaved unexpectedly, our [reporting guide](docs/reporting-issues.md) shows which readings to include and what to keep private.

## Development

[Build from source](docs/release.md#local-builds) · [How cooling works](docs/design.md) · [Hardware testing](docs/hardware-validation.md) · [Releases](docs/release.md) · [Reuse the updater](docs/updates.md) · [MIT license](LICENSE) © 2026 Ato LLC
