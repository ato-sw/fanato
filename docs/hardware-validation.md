# Qualifying a Mac for Fanato

A passing simulation proves the logic behind the requests. A particular Mac can still reject a command, report a successful write without changing speed, or change its behavior after an OS update. Treat each model and macOS build as unqualified until a supervised run passes. Never use diagnostic mode, disable system protections or force a fan to stop for this procedure.

## Record the environment

Use a test Mac with working fans and an unobstructed air path. Close other fan utilities and confirm the machine cools normally under macOS control. Record the model identifier, chip, macOS build, Fanato commit, signing team, observed fan limits and available temperature groups. Omit serial numbers and account details.

## Monitor first

1. Start Fanato without enabling adaptive cooling. Check that monitoring requires no administrator approval, the menu icon remains legible on both appearances, and the motion preference takes effect.
2. Compare temperatures and fan speeds at idle and during an ordinary workload with a known read-only monitor. A stopped fan at idle is possible. Verify that CPU and GPU readings respond to their respective loads.
3. Confirm the UI handles a fanless Mac, denied approval, a missing group and an unsupported SMC implementation without indicating active cooling.

## Verify control under direct supervision

Only continue on a signed, development test machine. Stop immediately for unexpected noise, stalled fans, rising temperature without airflow, thermal warnings or lost telemetry. Return to automatic control, stop the workload and shut down if automatic control cannot be confirmed.

1. Approve the bundled helper. Start with a target above the observed idle temperature. Record the selected sensor, baseline, measured temperatures, target and actual RPM for every fan at each sample.
2. Start a normal, bounded workload. Check the quiet region below target, the response to a sustained load above target and gradual settling after the workload ends. Repeat for the other sensor. Check the hotter group is still protected. A low full-speed setting can exercise the peak response without intentionally overheating the Mac.
3. Compare actual RPM with requested RPM after allowing for spin-up. Check independent mode readback and verify every controlled fan returns to automatic or system mode on stop. A drop in RPM alone cannot confirm this.
4. Repeat from a cool idle state for quit, client force-quit, client hang beyond the watchdog, sleep/wake and helper restart. For each case verify the ownership record clears only after restoration and no override survives the interruption. After quitting with cooling active, confirm Auto while the app is closed, then verify a fresh session on reopening. Repeat after switching off, after an interrupted handoff and with helper approval missing. These cases should stay in monitoring mode.
5. Test revoking background approval and removing the helper only after automatic mode is confirmed. Verify no unexpected reactivation after login.

## Gate a release

Attach a dated result per model, including failures, to the release checklist. Check the stapled download on a clean Mac and verify its signature, team, approval flow, monitoring and restoration again. Keep untested hardware listed as unverified.

## Development record for 2026-12-17

| Environment | Monitoring | Control and restoration |
| --- | --- | --- |
| M2 Max Mac14,6, macOS 27.3 (26C62) | Initial probe saw 30 candidate CPU keys, four GPU keys and two fans. Reported limits were 1350–5349 and 1522–5777 RPM. | Live cooling tested. Full recovery testing pending. An early helper left one fan in manual mode. Automatic mode was restored externally. |
| Other Apple silicon with one or two fans | Capability probing implemented. Model coverage unverified. | Unqualified. Direct mode writes and target readback must work. |
| Fanless Mac | Handles zero fans in simulation. | Unavailable. |

During builds on Mac14,6, the hottest CPU reading in five sweeps ranged from 90.68 to 106.24 °C. Several cores were hot at the same time. The controller tests replay those readings against both sensor selections. All five call for maximum fan speed. This short test does not establish normal idle temperatures, safe thresholds or a sustained control envelope.

The development app and helper passed local code signature checks for team 99PB6Z8PHR. The demo panel rendered from the signed app. Anonymous XPC tests used the production service delegate and a fake fan driver. The controller, session, journal, hardware and client tests cover failure paths with simulated writes.

In a later live session on the same Mac, development build 12 recorded 3,323 consecutive adaptive decisions over 116 minutes with a CPU target of 68 °C and a full-speed setting of 90 °C. Both fans were asked for maximum speed on 21 samples. Thermal pressure remained nominal throughout that interval. This single workload does not establish recovery after sleep, a hung client or a helper crash. Those checks and installation on a clean Mac remain outstanding.

During a later read-only check with the helper authorized, both fans reported manual mode and maximum targets while another fan utility was open. Both subsequently reported automatic mode. The mode keys do not identify an owner. The diagnostic scan enumerated 2,539 keys, including 297 entries beginning with T. Only valid readings from the recognized CPU and GPU groups affect control.

### CPU averages and inactive sensors

During 16 consecutive read-only polls, the number of eligible CPU readings varied between 10, 23 and 30. The 20 keys starting with `Tp0` and seven starting with `Tp1` alternated between plausible readings and a pattern of zeros and offsets up to 8.425 °C. Three `Te` keys and four GPU keys continued to report temperatures. A previously active key moving to this pattern caused the old controller to stop. The updated controller checks the bank as a group. An isolated sensor failure still needs investigation.

In one sample the CPU average was 70.83 °C and the peak was 90.08 °C on `Tp0g`. The previous controller would hand back at 90 °C. The new controller requests full cooling and separately checks macOS thermal pressure. Replay of all 16 samples passed, including eight bank transitions. A separate read-only run on one connection completed all 18 polls. Supervised validation must verify actual RPMs, continued control during bank changes and recovery under pressure.

### Transient sensor loss

In a later user trial, the helper confirmed cooling for about 144 seconds before a sensor read failed in the menu app. The panel identified `Tp00`. The helper stopped on the client's request. Both fans subsequently reported automatic mode. The log did not record the rejected sensor value.

A separate read-only trace of 325 scans showed three scans in which the sensor values appeared to refresh partway through a bank. The trace did not capture the original fault. To test that explanation, we took three recorded CPU states (both banks active, only the first active, only the second active) and simulated each of six transitions at all 31 boundaries of a 30-key scan. The previous implementation rejected 101 of the 186 simulated cases, including a `Tp00` error. All 186 passed with a single fresh scan available on retry.

When a known key is absent or a previously active key reports an unexplained inactive value, Fanato waits 50 ms and rereads the affected group. The accepted scan supplies the average. The hottest valid value from any attempt protects that poll. A second failure stops control except for the specific transitions below. Invalid response formats and unrecognized high readings fail immediately. Fan writes are never retried by this path.

A separate endurance run used a single read-only connection, live temperatures and simulated fan feedback at a 60 °C CPU target. All 156 samples over 155 seconds passed without needing a retry. This run exercised the sampling and speed calculations. It did not exercise live control or establish how frequently a rescan will be needed.

### M2 Max sensor selection

On Mac14,6, 25 sweeps compared each firmware index with the corresponding raw readings. The selected primary channels matched exactly in 23–25 sweeps each. The two performance banks each have eight primary probes, plus correlated and auxiliary channels. The efficiency bank has a single primary probe. Eight GPU channels match the graphics index. In a separate set of 91 scans, `TCMz` equaled the highest CPU reading 87 times. Fanato uses it as additional peak protection. These observations support a group estimate, without establishing a physical core number for each probe.

During a user session with build 5 the client reported a failed read after about 370 seconds. Both fans subsequently reported Auto. An independent 181-scan trace around that time showed 15 of the first bank's 27 channels idle on one scan and the complete bank idle on the next. The old log omitted the key, so this correlation cannot establish the cause.

On this model, a complete idle bank has nine triplets with known offset patterns. The controller excludes a whole bank only when its signature matches and the other required telemetry is valid. The transport caches verified temperature layouts on the connection and reads all values afresh. Mode and target writes use uncached metadata.

A faster 541-scan trace showed that partial bank transitions can last about a second. It also captured five consecutive readings of 265.78436279296875 °C at `Tp1K` while the other 26 channels in its bank showed their idle offsets. The firmware peak repeated the same implausible value on four of those scans. A later control session ended when `Tp0Y` reported 260.8 °C. The second incident did not include a full bank capture.

Both keys belong to the third channel of a performance triplet on Mac14,6. The firmware peak channel `TCMz` can also report these outliers. In one session Fanato recovered from five outliers and then stopped on a `TCMz` reading of 260.9 °C. The complete bank readings from that particular poll are unknown.

Another session stopped after `Tp18` reported 260.6 °C. That key belongs to the auxiliary triplet in the first performance bank. Both banks contain eight performance triplets and one auxiliary triplet. Fanato derives the eligible third channels from that layout, including `Tp18` and `Tp2I`. The efficiency group stays separate.

On this model Fanato rejects readings from 256 °C up to but excluding 270 °C on those third channels and the firmware peak. It retries the CPU group after 50 ms. If the next scan still shows an outlier and the other channels are valid or match their own idle offsets, it allows one final scan after 1.1 seconds. A mix of live and idle triplets without an outlier can also qualify. Waiting longer does not make an invalid reading usable.

In a separate capture at five scans per second, `Tp1q` reported 263.675 °C for about one second. As it returned to its idle offset, `Tp1K` reported 262.081 °C for the next second. In each interval, `TCMz` mirrored the anomalous value exactly and all 26 other channels of the bank showed their expected idle offsets.

Fanato can identify that bank as inactive only when the second and third scans show the same pattern. Each must have one anomalous third channel, an exact firmware mirror, and all 26 other idle offsets. The anomalous channel and its value must both change within the same bank. On each scan all efficiency probes must be valid and the other bank must be fully live or fully idle. The controller excludes the inactive bank and its invalid firmware mirror. It retains the highest valid heat observed across attempts. A persistent fault on the same channel, a lone invalid firmware peak or an incomplete final scan still stops control.

The capture contained 900 scans over three minutes, including 40 exact echoes. In this capture `TCMz` always equaled the highest other CPU channel. This pattern is specific to the observed hardware. An invalid firmware peak cannot reveal heat missing from all individual channels.

An offline test replayed each of the 893 starts with enough data for retries, using synthetic GPU and fan inputs. The 200 ms sample spacing approximated the 50 ms retry with the next recorded scan and the longer delay with the nearest scan. The earlier reader rejected three starts during the change of anomalous probe. The revised reader handled all 893, keeping the highest valid observation in every case.

A subsequent 30-minute read-only capture recorded 8,983 scans including 230 anomalous readings mirrored by `TCMz`. Two incidents involved the auxiliary channel `Tp18`. Using the same replay method, the reader in build 11 failed on ten of 8,976 starting positions with enough data left for retries. The reader including auxiliary third channels succeeded on all 8,976 and retained every highest valid observation, up to 106.32 °C. This capture corroborates `Tp18` directly. Coverage for its second-bank counterpart `Tp2I` relies on the observed bank layout and simulated tests.

An offline replay of these 541 CPU scans with simulated GPU readings passed with ten short retries and seven longer retries. The simulation used the next recorded sample for the short delay and advanced five samples for the longer delay. Actual firmware timing may differ.

Before protocol 5, the revised reader completed 121 live polls over 120 seconds. The longest read took 1.19 seconds, within the two-second client timeout. Using simulated fan feedback at 70/90 °C, all 69 polls that reached the full-speed threshold requested both fans' maxima. This run tested the reader and the peak response. It did not measure the effect of the requests on hardware temperatures or performance.

### Protocol 5 comparison

A ten-minute capture on Mac14,6 with a 68 °C CPU target and a 90 °C full-speed setting contained 294 decisions. Replaying the old curve reproduced all 294 pairs of requested speeds. On the same inputs the new controller requested full speed on 19 polls, down from 28. Four isolated crossings received proportional cooling. All 19 follow-up polls at or above the threshold during five sustained bursts still requested full speed. On one isolated crossing, the mean was 69.0 °C, the hottest primary probe was 77.8 °C and a secondary probe reached 90.5 °C. The requests changed from 5,349 and 5,777 RPM to 3,176 and 3,465 RPM. Replay holds readings fixed and cannot determine the effect of those changes on heat, sound or performance.

### Decision logging

We replayed those 121 samples with simulated RPM feedback at 68/90 °C and 70/90 °C. The controller with decision logging returned the same baseline and RPM requests as build 7 for all 242 comparisons. At 68/90 °C, 35 of the samples had a CPU average from 68 °C up to, but excluding, 72 °C. Five crossed the full-speed threshold, six were governed by the peak ramp, and 24 were still easing down from an earlier request. This short build workload illustrates why the displayed average alone cannot explain fan noise. The replay used one-second samples and does not measure how often this happens in a normal cooling session.

### Delayed fan mode changes

In a separate user trial, both fans were automatic before activation. The original helper accepted the connection and disconnected about 48 ms later. The journal directory changed during the same second. Fan 1 subsequently reported manual mode with a fixed target of 2310 RPM while Fan 2 stayed automatic. After using the automatic preset in a separate utility and quitting it, two independent reads showed both modes at zero with changing targets.

One plausible cause is that both the first readback and the recovery read happened before a pending manual command took effect. The exact timing on this Mac is unknown. Other hardware reports describe [delayed mode transitions](https://github.com/beomwookang/macos-fan-control#what-the-smc-fan-keys-actually-do) and [stale target readbacks](https://github.com/adilkairolla/fan-control#smc-notes). Tests simulate delayed writes and interrupted acquisition. A finite observation window cannot rule out later transitions.

### Remaining model checks

- Confirm exact whole-RPM target readback, including when either fan was initially stopped. Some firmware may modify a target between updates.
- Measure the delay before mode and target reads settle. Recheck both modes several seconds after every handoff and rejected acquisition.
- Look for 40.0 °C readings during warm-up and cooldown. The driver treats this as a possible inactive sensor marker. Mac14,6 can corroborate some exact 40 °C readings against their companion channels. Ambiguous readings can still interrupt cooling.
- Measure how often thermal pressure interrupts control and how long cooling remains active during ordinary work. Confirm that high peaks command maximum airflow and watch for false stops during bank transitions.
- Verify the helper can restore after an interrupted write. A blocked SMC call can delay the watchdog. A corrupt journal blocks new writes because ownership cannot be established.
