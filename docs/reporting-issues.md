# Reporting an issue with Fanato

[Report a bug](https://github.com/ato-sw/fanato/issues/new?template=bug.yml) · [Share feedback or ask a question](https://github.com/ato-sw/fanato/issues/new?template=feedback.yml)

A single observation is useful. You can report a problem even if you can’t reproduce it. If someone has already [reported the same issue](https://github.com/ato-sw/fanato/issues), add your details in a comment.

**GitHub issues are public.** Review anything you paste and crop screenshots. Leave out serial numbers, account details, usernames, file paths, full system reports and complete logs.

## What helps us diagnose a bug

- **What happened?** Copy the exact message under **Adaptive cooling**. Describe what you expected, what you were doing and how long the problem lasted. Mention whether it followed an update, a restart or waking your Mac.
- **Which Mac?** In the Apple menu, open **About This Mac** and type the model, chip and macOS version. Include Fanato’s version and build number from the menu bar panel next to **Check Now**. On older versions, select Fanato in Finder and press **⌘I**.
- **Which settings?** For cooling issues, include CPU or GPU, Target, Full speed and whether adaptive cooling was on. Mention any helper approval prompt or other fan utility in use.

## If the fans or temperatures looked wrong

1. Click Fanato in the menu bar and open **Diagnostics**. Choose **Copy all** and paste into a private text document first.
2. Share the top section through the CPU and GPU averages and peaks, plus any fan lines that follow. Those lines show each fan’s mode, RPM, target and range. If the scan failed, share the error. If an error names a sensor such as `Tg04`, include that sensor’s row if available.
3. Say when you copied the readings. Diagnostics refreshes separately, so a sensor may have recovered since the warning appeared. For a sudden speed change, readings from before and after are useful if you already have them.

If **Log cooling data** was on, note the approximate time of the issue. Keep the files local. If we need more detail, we’ll ask for a short excerpt you can review first.

If Fanato shows **Fan control unconfirmed**, stop heavy work and check that every fan shows **Auto** before trying again. You can report the warning straight away. There’s no need to heat up your Mac for a report.

## Example

> **Fans speed up briefly after waking from sleep**
>
> MacBook Pro, M2 Max, macOS 27.3, Fanato 1.0.0 (build 16). Adaptive cooling was on with CPU selected, Target 70 °C and Full speed 90 °C. After waking the Mac and opening a browser, I heard the fans speed up for about 15 seconds. I expected them to stay quiet. This happened twice today. I copied the readings just after the fans quieted down.
