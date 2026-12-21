# PadCtrl — Garmin Connect IQ WalkingPad Controller

A Garmin Connect IQ Watch App for controlling and logging workouts on the **KS-HD-A1PCRS** WalkingPad treadmill directly from your watch over Bluetooth Low Energy (BLE).

> **Note:** This project was created with the assistance of AI.

---

## Features

- **Direct BLE Control (FTMS + Vendor Unlock):**
  - Registers both the KS-HD-A1PCRS vendor unlock GATT profile and the standard Bluetooth SIG Fitness Machine Service (`FTMS 0x1826`).
  - Automatically scans, pairs, enables CCCDs, executes the vendor unlock handshake, and requests FTMS control.
  - Serializes all BLE descriptor and characteristic writes through a FIFO queue with a 150 ms settle delay after unlock.
- **Live Treadmill Telemetry (`0x2ACD`):**
  - Displays elapsed time (with local timer fallback if the controller omits FTMS flag bit 10), current speed (MPH), and total distance (miles).
  - Keeps full `0.01 km/h` precision internally to prevent rounding issues when stepping speed by `0.1 mph`.
- **Watch Sensor Integration:**
  - Displays live wrist heart rate (via `Activity` with `ActivityMonitor.getHeartRateHistory` fallback) and daily step count.
- **Garmin Connect Activity Recording:**
  - Automatically starts/resumes a native **Treadmill** `ActivityRecording` session when the belt moves, pauses it when the belt stops, and saves it on exit.
  - Logs exact treadmill speed (`mph`), distance (`mi`), and total session distance (`mi`) as custom `FitContributor` developer fields in the `.fit` file.
- **Clean Watch UI:**
  - Dynamic vertical spacing across 6 data lines plus compact edge glyphs indicating the four hardware button mappings.

---

## Controls

| Watch Button | Action | Edge Glyph |
| :--- | :--- | :--- |
| **Upper-right** (`onSelect`) | Start / Stop treadmill belt | `▶` (stopped) / `■` (moving) |
| **Lower-right** (`onBack`) | Save session, disconnect, and exit | `✕` |
| **Middle-left** (`onPreviousPage`) | Increase speed by `0.1 mph` | `+` |
| **Lower-left** (`onNextPage`) | Decrease speed by `0.1 mph` | `-` |

*(Speed adjustments are blocked while the belt is stopped to prevent out-of-sync starts.)*

---

## Required Permissions (`manifest.xml`)

Make sure your `manifest.xml` includes:

```xml
<iq:permissions>
    <iq:uses-permission id="BluetoothLowEnergy"/>
    <iq:uses-permission id="SensorHistory"/>
    <iq:uses-permission id="Fit"/>
    <iq:uses-permission id="FitContributor"/>
</iq:permissions>
```

---

## Building

Compile with the Connect IQ SDK (`monkeyc`), adjusting the target device and key path as needed:

```bash
monkeyc -f monkey.jungle -d fenix8solar51mm -y developer_key.der -w -o PadCtrl.prg
```

---

## Project Structure

- `src/PadApp.mc` — Main entry point (`WalkingPadApp`), BLE delegate/state machine (`WalkingPadBle`), UI view (`PadView`), and button delegate (`PadInputDelegate`).
- `manifest.xml` — App metadata, target devices, launcher icon, and permissions.
- `resources/` — App name strings and launcher icon drawable (`launcher_icon.png`).

---

## Notes & Limitations

- Connect IQ watch apps cannot overwrite Garmin's built-in wrist-accelerometer distance field directly; exact treadmill distance is therefore recorded in custom `FitContributor` developer fields (`treadmill_distance` and `treadmill_total_dist`).
- Hardware speed limits are configured for **1.0 – 6.0 mph** (`MIN_SPEED_TENTHS` / `MAX_SPEED_TENTHS`).
