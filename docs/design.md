# Fanato for Ato

One native menu bar utility for Apple silicon Macs running macOS 27. Select a live CPU or GPU sensor group, set a Celsius target, and explicitly enable adaptive cooling. Show actual temperature, learned baseline, fan RPM and who controls cooling. Remember the preference across normal launches. Adapt Ato's coral six-blade aperture into a template status item, animate with fan activity and respect Reduce Motion.

## Evidence and boundaries

[Apple's Service Management documentation](https://developer.apple.com/documentation/servicemanagement/smappservice) describes bundled daemon registration and user approval. Use [XPC code signing requirements](https://developer.apple.com/documentation/foundation/nsxpcconnection/setcodesigningrequirement(_:)) on both ends. Only Ato team 99PB6Z8PHR builds can drive the daemon. The app runs unprivileged. Never accept arbitrary SMC keys or arbitrary RPM over IPC.

AppleSMC is undocumented. [Protocol observations](https://github.com/VargaGergo-Git/macbook-fan-control/blob/main/docs/SMC-KEYS.md), [hardware reports](https://github.com/raminsharifi/MacFanControl) and [temperature observations](https://github.com/sebhildebrandt/macos-smc/blob/main/docs/smc-keys.md) suggest probing by capability. Read typed keys, verify direct mode and target writes, tolerate either case of the mode key. Avoid diagnostic overrides such as Ftst, which may exclude some M3/M4 hardware. Never claim universal support. Monitor both groups for extreme temperatures even when controlling from the cooler group.

Keep the fans quiet near the target, respond to rising and sustained heat, bound RPM on every fan, and quickly hand back to macOS on unsafe conditions, missing measurements, disconnect, suspend or failure. The target is an aim, never a guarantee. Automated tests use fakes for writes. Real control, sleep, daemon recovery and thermal behavior require supervised hardware validation before release.

GitHub Actions tests the app and packaging. The [release workflow](release.md) signs and notarizes the app and disk image before attaching them to a draft for manual review. The source is licensed under MIT by Ato LLC.

## Quitting and reopening

The first launch monitors the Mac. On quit, the client stops polling, asks the helper to release its fans and waits for the handoff. The helper remains registered so it can accept a new session. After a successful handoff, a user who left cooling on can resume on the next launch. The saved preference carries no fan ownership, RPM requests or controller history.

The app consumes the request once. A fresh sample, valid settings, an authorized helper and the usual fan ownership checks are required. A failed check leaves control off. Switching off, sleeping, losing the helper or quitting after a fault does not schedule a restart. Opening another window on a running app never starts a second session. Demo mode is isolated from real preferences.

## Recovering from a delayed update

An active session has no maximum duration. Each successful update renews the helper’s six-second watchdog. If updates stop, the helper gives control back to macOS. The expired connection cannot command the fans again.

After a confirmed timing interruption in an established session, the app remembers the request to cool in memory. It waits for the old connection to close, then uses the normal startup checks with fresh temperatures, the current settings and a new connection. The old controller’s history and RPM requests are discarded. If the fans are idle, macOS still decides when to start them.

Switching off, quitting or sleeping cancels the retry. A sensor fault, high thermal pressure, conflicting fan controller or unconfirmed handoff also prevents automatic recovery. Older helpers can report the same interruption for sleep and timeout. Fanato leaves cooling off when it receives that ambiguous reply. The log records the interrupted session and labels the new start with `reconnect`.

## Waiting for stopped fans

Two MacBook Pro models (Mac14,6 and MacBookPro18,2) reported uppercase fan mode keys with value 3 while speed and target were both zero. Fanato treats that combination as idle during startup. It waits for Auto without writing to the controller. On Mac14,6 both fans later entered Auto on their own. We have no guarantee that every Mac will do so or that it will happen before the selected temperature. See the [mode observations](hardware-notes.md#returning-control-to-macos).

Mode 3 never counts as proof that a running Fanato session returned control to macOS. The helper still requires its usual mode and target checks for every fan.

## Matching sensors to the hardware

On Mac14,6 the firmware exposes several strongly correlated readings per area. Fanato selects the channel that matched the firmware's `ftP*`, `ftE*` or `ftG*` index on this machine. The performance probes form two banks of eight, alongside an efficiency probe. Average the eight primary values in each active performance bank, then average those bank means and the efficiency reading with equal weight. This estimates the contribution of the three four-core groups. The GPU uses the mean of eight primary probes. Companion readings, auxiliary CPU probes and the CPU peak channel `TCMz` can raise the peak without changing the average.

These labels describe observed channels. The firmware index does not establish a one-to-one mapping to individual cores. See [iSMC's sensor research](https://github.com/dkorunic/iSMC/blob/master/CLAUDE.md) and our [hardware observations](hardware-notes.md#m2-max-sensor-selection).

On MacBookPro18,2, the GPU exposes four pairs. Each pair contributes one reading to the average (`Tg05`, `Tg0D`, `Tg0L`, `Tg0T`). All eight channels contribute valid peaks. In one idle scan each primary read 9.2 °C above its companion. The [published M1 Max readings](https://github.com/exelban/stats/issues/700) show the same pattern. This model still uses generic CPU discovery. Other models use the arithmetic mean of live keys from the generic candidate list for each group.

If a companion reads zero, Fanato resamples the GPU and can continue with four valid primaries. If a primary reads zero or only the observed offset alongside a zero companion, the GPU average is unavailable. Fanato can keep a startup request pending while the fans report idle. If the fans reach Auto first, the same request can wait for the GPU. The app repeats both checks before connecting to the helper. Quitting with an unresolved GPU fault clears the request. Loss of a primary during control triggers a handoff. Protocol 6 introduced a version check so the app and helper agree on this policy.

## How a reading becomes an RPM

The selected average drives the normal curve. **Full speed** applies to the current average of either group. A separate override applies to any monitored CPU or GPU probe at 100 °C or higher. The following examples assume a 70 °C target, 90 °C full speed, the fan ranges measured on Mac14,6 and no initial speed above the requested value. Each row starts a separate scenario with a steady average and no higher peak unless shown.

| Average and duration | Fraction of usable range | Fan 1 RPM | Fan 2 RPM |
| --- | ---: | ---: | ---: |
| 35–65 °C | 0% | 1,350 | 1,522 |
| 70 °C | 10% | 1,750 | 1,948 |
| 75 °C initially | 32.5% | 2,650 | 2,905 |
| 75 °C after 20 seconds | 52.5% | 3,449 | 3,756 |
| 75 °C after 40 seconds | 72.5% | 4,249 | 4,607 |
| 70 °C with a single 91 °C peak | 10% | 1,750 | 1,948 |
| Either average at 90 °C | 100% | 5,349 | 5,777 |
| Any monitored probe at 100 °C | 100% | 5,349 | 5,777 |

1. **Filter the selected group.** Smooth the average with a three-second exponential time constant. The learned idle baseline remains visible for reference. It has no effect on fan speed.
2. **Approach the target.** Start at minimum speed and ramp linearly over the last 5 °C below target to 10% of the usable range. Above target, ramp from 10% to 100% at the full-speed setting. When warming above target, project up to three seconds ahead. Limit this lead to 3 °C, the current amount above target and the gap to the latest raw average.
3. **Respond to sustained load.** Take the lower of the filtered and raw averages and subtract the target plus 1 °C. For each degree of positive excess present on both the current and preceding poll, add 0.25 percentage points per second. Store at most 40 points or 10 points per degree of current excess, whichever is less. Apply at most 80% of the speed range left above the regular curve. Pause accumulation at that limit or during either immediate full-speed override. A brief reduction in available speed range leaves the stored correction intact. Selecting a different group, starting a new session or cooling to within 1 °C of target or below clears it.
4. **Check the other group.** As the unselected average approaches full speed, raise the minimum request linearly over the last 8 °C or the gap between the two settings, whichever is smaller. Use the lower of the last two averages for that group.
5. **Check persistent hot spots.** For each group take the lower of the current and previous peaks. Use the hotter of those two results. From 90 to 100 °C this raises the minimum request from 0% to 100%. Two 95 °C CPU peaks imply a 50% minimum before rate limits. A CPU spike followed by a GPU spike cannot establish sustained heat in either group. These checks can only increase the regular request.
6. **Apply speed limits.** Each fan gets the same fraction of its own usable range. Preserve at least the current measured speed on takeover, within hardware limits. Thereafter the request can rise by 20 percentage points per second or fall by 6. Allow a faster drop of 9 points per second when the selected raw average is below target, both averages are more than 8 °C below full speed and both peaks are below 90 °C.
7. **Handle immediate overrides.** Either unfiltered group average at the configured full-speed temperature or any monitored probe at 100 °C requests maximum speed without waiting for a second sample or the rise limit. Protocol 7 prevents an older helper from applying the previous peak rules. The system's [serious thermal state](https://developer.apple.com/documentation/foundation/processinfo/thermalstate-swift.enum/serious) or critical state triggers a separate handoff to macOS.

The menu shows measured RPM. The requested speed appears in Diagnostics. Spin-up takes time, so they can differ even when a command succeeds.

## Reading a cooling log

Turn on **Diagnostics → Log cooling data** to record sessions in `~/Library/Logs/Fanato/`. Fanato retains the current file and up to two previous files, rotating at 16 MiB. The files stay on this Mac. Turn logging off before deleting them. Review timestamps and workload details before sharing a log. macOS system logs can still contain session events, sensor errors and some readings when file logging is off.

Each line in `cooling.jsonl` is a JSON object. For a long run, read the rotated files in chronological order beginning with `cooling.2.jsonl`, then `cooling.1.jsonl`, then the current file. Group decisions by session and split the comparison at settings changes. Use timestamps to match an audible event and elapsed time to measure how long it lasted. Missing samples are gaps in the evidence.

The app and the helper sample separately. Use `sample` for the menu's view at request time. Use `decision.trace` for the data the helper actually used when it set the speeds. The helper returns its calculations with the successful response. Only the unprivileged app writes the log. A monitoring sample has no speed command. A response from a previous helper can have a decision without a trace.

| Question | Fields to inspect |
| --- | --- |
| What did the controller see? | Compare `cpuMean` and `gpuMean` with each group's peak and hottest key. Compare `cpuPrimaryPeak` with `cpuPeak` to see whether the hottest reading came from a probe outside the average. |
| Why was the regular request high? | Compare `filteredMean`, `trendLead`, `baseDemand`, `storedCorrection`, `appliedCorrection` and `regularDemand`. The lead is in °C. Demand and correction are fractions of the available speed range. |
| Why did cooling increase? | Compare `averageFloor` and `peakFloor` with `regularDemand`. Look for `averageRamp` or `peakRamp` for a gradual increase and `fullAverage` or `fullPeak` for immediate maximum cooling. |
| Did the fan follow the request? | Each fan's `measuredRPM` was sampled **before** the current `requestedRPM` was applied. Compare it with `previousRPM` and subsequent measurements, allowing for spin-up. |

For example, at 68/90 °C with a steady 70 °C CPU average, the regular request begins at about 18% and can grow to about 28% of the usable range. Even two consecutive 91 °C peaks only establish a 10% minimum, so the regular request wins. A trace can explain commands. Evaluating a quieter curve's effect on temperatures and performance requires another run under comparable load.
