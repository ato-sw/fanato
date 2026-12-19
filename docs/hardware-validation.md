# Testing Fanato on a Mac

This checklist is for contributors and release testing. The main question is whether macOS gets control of **every** fan back when Fanato stops, even if the app stops responding. A change in RPM alone cannot tell us who controls the fans.

## Try a new model

Start with a five-minute check. Monitoring needs no administrator access.

1. Use an Apple silicon Mac running macOS 27 or later. Copy Fanato from the disk image to Applications, eject the image and open the app. On a new installation, confirm it starts in monitoring mode.
2. Open **Diagnostics**. Save a copy of the readings with **Copy all**. Note the Mac model identifier, chip, macOS version and Fanato build separately. Leave out account details and serial numbers.
3. Watch the CPU and GPU averages at idle, then while doing ordinary work. Note missing groups, sudden jumps, errors or fans that aren't listed. Save another report while the machine is busy. There is no need to run a stress test.
4. On a fanless Mac, check that no fan speeds appear and cooling stays unavailable. Stop here. On a Mac with fans, record each mode, current RPM, target and limits. A fan can be stationary at idle.

For a first report, send the two readings and a brief description of the workload. Review reports before sharing them. [Open a hardware report](https://github.com/ato-sw/fanato/issues/new).

## Check fan control

Only continue with an Ato-signed build on a supervised test Mac. Return any other controllers to Auto and close them. If a fan is in manual or unknown mode, leave control off. Never force a mode change to pass a test.

If the fans report Idle, check that RPM and target are both zero. When you enable cooling, Fanato should say it is waiting. Try switching it off again before the fans spin up and check that it stays off. If you leave it enabled, check whether the fans enter Auto during normal use. The first spin-up can happen above your target. Record a wait that never ends as a compatibility issue. Do not count waiting as successful fan control.

1. Install and approve the helper. Keep the default 70 °C target and 90 °C full-speed setting. Turn on **Adaptive cooling** and confirm each fan takes a target within its limits.
2. Observe a normal workload and cooldown. Allow time for the measured speed to follow the target. Repeat with GPU selected. Stop for unexpected noise, stalled fans, lost telemetry or thermal warnings.
3. Switch cooling off. Confirm **Auto** on every fan, then check again several seconds later. If a fan remains in manual mode, stop the workload and further testing. Confirm automatic control before resuming.

## Check interrupted sessions

Start each case at cool idle with every fan in Auto. Enable cooling and confirm each fan changes to manual before interrupting the session. A failed start cannot demonstrate recovery. Use an independent read-only observer so you can check fan modes while Fanato is closed. From a source checkout with Xcode installed, this command prints one snapshot of the fan modes and speeds without writing to the fans.

```sh
FANATO_READ_ONLY_PROBE=1 swift test --filter liveReadOnlyDiagnostics
```

Run the check before and after each interruption, then again several seconds later. Repeat the post-test checks after a failed start. Record mode 0 as Auto and mode 1 as manual. A reading of 3, even when labeled Idle, does not confirm a handoff. Missing or unexpected modes are also inconclusive. The test confirms it could read the sensor inventory. A passing test alone does not verify fan modes.

| Test | Expected behavior |
| --- | --- |
| Quit normally with cooling on | Fans return to Auto while the app is closed. Reopening starts a fresh session after the helper and sensors pass their checks. |
| Switch cooling off, quit and reopen | Fans stay in Auto and the app stays in monitoring mode. |
| Force-quit only the app | The helper notices the lost connection and releases the fans. Reopening stays in monitoring mode. |
| Pause the app between successful updates while leaving the helper running | After six seconds without an update the helper should release the fans. Allow for polling and hardware delays. Confirm Auto during the pause. On resuming, check for a new session only after fresh temperature readings and an Auto check. Verify that turning off the switch cancels a pending retry. |
| Sleep and wake | Check the handoff before sleep if observable, then confirm no override resumes on wake. |
| Interrupt the helper | On restart, the helper should release only the fans it controlled. Confirm the root-owned record at `/private/var/db/software.ato.Fanato.Helper/fans.json` contains `[]` after restoration. Reserve this test for a dedicated test Mac. |

## Results

| Hardware | Evidence so far |
| --- | --- |
| M2 Max MacBook Pro, Mac14,6, macOS 27.3 | Both fans returned to Auto on normal quit, force-quit and a paused client in development build 12. Sleep and helper restart still need live checks. See [test notes](hardware-notes.md). |
| M1 Max MacBook Pro, MacBookPro18,2, macOS 27.2.1 | Build 15 recognized idle fans but stopped on a zero from `Tg04`. The next diagnostics scan showed 28.7 °C on that channel. Build 16 has simulated coverage for this sequence. The transition to active cooling still needs a live test. |
| Other Apple silicon Macs with fans | Looking for reports from different chips and from a desktop with a single fan. |
| Fanless Apple silicon Macs | Zero fans covered in simulation. Looking for a monitoring report. |

Fanato ships as an arm64 app. Intel Macs cannot run this build.
