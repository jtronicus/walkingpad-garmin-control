using Toybox.Application;
using Toybox.BluetoothLowEnergy as Ble;
using Toybox.Graphics;
using Toybox.Lang;
using Toybox.Math;
using Toybox.System;
using Toybox.Time;
using Toybox.Time.Gregorian;
using Toybox.Timer;
using Toybox.WatchUi;

// Application entry point required by Connect IQ.
// Owns the single WalkingPadBle delegate/controller instance and binds it to the initial view/input stack.
class WalkingPadApp extends Application.AppBase {
    var ble;

    function initialize() {
        AppBase.initialize();
        ble = new WalkingPadBle();
    }

    function getInitialView() {
        return [new PadView(ble), new PadInputDelegate(ble)];
    }
}

// BLE delegate and state machine for the KS-HD-A1PCRS treadmill.
// Registers both the vendor unlock profile and the standard FTMS (0x1826) profile,
// serializes CCCD/characteristic writes through a FIFO queue, enforces a 150ms settle
// delay after the vendor unlock handshake, parses 0x2ACD treadmill metrics, and blocks
// speed writes while the belt is stationary.
class WalkingPadBle extends Ble.BleDelegate {
    // Vendor-specific GATT UUIDs used to unlock FTMS write control on KS-HD-A1PCRS.
    const VENDOR_SERVICE_UUID = Ble.stringToUuid("24e2521c-f63b-48ed-85be-c5330a00fdf7");
    const VENDOR_NOTIFY_UUID  = Ble.stringToUuid("24e2521c-f63b-48ed-85be-c5330b00fdf7");
    const VENDOR_WRITE_UUID   = Ble.stringToUuid("24e2521c-f63b-48ed-85be-c5330d00fdf7");

    // Standard Bluetooth SIG Fitness Machine Service (FTMS) UUIDs.
    const FTMS_SERVICE_UUID   = Ble.stringToUuid("00001826-0000-1000-8000-00805f9b34fb");
    const FTMS_CP_UUID        = Ble.stringToUuid("00002ad9-0000-1000-8000-00805f9b34fb"); // Control Point (write/indicate)
    const FTMS_DATA_UUID      = Ble.stringToUuid("00002acd-0000-1000-8000-00805f9b34fb"); // Treadmill Data (notify)
    const CCCD_UUID           = Ble.stringToUuid("00002902-0000-1000-8000-00805f9b34fb"); // Client Characteristic Config

    // Vendor unlock payload required before FTMS control commands are accepted.
    const UNLOCK_BYTES        = [0x71, 0x00, 0x05, 0x01, 0x51, 0x43, 0x52, 0x53, 0xb0]b;

    // Unit conversion and US-market speed limits (MPH in 0.1 increments).
    const KM_PER_MILE         = 1.609344;
    const MIN_SPEED_TENTHS    = 10; // 1.0 mph
    const MAX_SPEED_TENTHS    = 60; // 6.0 mph

    // Active BLE device and cached write handles.
    var device = null;
    var vendorWriteChar = null;
    var ftmsCpChar = null;

    // UI status and scan telemetry counters.
    var statusText = "INIT";
    var detailText = "";
    var batchCount = 0;
    var scanCount = 0;
    var namedCount = 0;
    var uuid1826Count = 0;

    // User-selected target speed in tenths of MPH (20 = 2.0 mph).
    var currentSpeedMphTenths = 20;

    // Parsed live telemetry from FTMS Treadmill Data (0x2ACD).
    var liveSpeedKmhTenths = 0;
    var totalDistanceMeters = 0;
    var elapsedSeconds = 0;
    var isMoving = false;

    // Connection, profile registration, and handshake state.
    var isPairing = false;
    var isConnected = false;
    var profilesRegistered = 0;
    var queue as Lang.Array<Lang.Dictionary> = [];
    var busy = false;
    var unlocked = false;
    var hasControl = false;
    var unlockTimer as Timer.Timer or Null = null;

    // Registers both GATT profiles upfront; scanning starts only after both complete in onProfileRegister.
    function initialize() {
        BleDelegate.initialize();
        Ble.setDelegate(self);
        Ble.registerProfile({
            :uuid => VENDOR_SERVICE_UUID,
            :characteristics => [
                {
                    :uuid => VENDOR_NOTIFY_UUID,
                    :descriptors => [CCCD_UUID]
                },
                {
                    :uuid => VENDOR_WRITE_UUID
                }
            ]
        });
        Ble.registerProfile({
            :uuid => FTMS_SERVICE_UUID,
            :characteristics => [
                {
                    :uuid => FTMS_CP_UUID,
                    :descriptors => [CCCD_UUID]
                },
                {
                    :uuid => FTMS_DATA_UUID,
                    :descriptors => [CCCD_UUID]
                }
            ]
        });
    }

    // Callback for each Ble.registerProfile() call.
    function onProfileRegister(uuid, status) {
        if (status != Ble.STATUS_SUCCESS) {
            statusText = "PROF ERR";
            detailText = "ST " + status.toString();
            WatchUi.requestUpdate();
            return;
        }
        profilesRegistered += 1;
        if (profilesRegistered >= 2) {
            detailText = "PROF OK";
            startScan();
        } else {
            detailText = "PROF 1/2";
        }
        WatchUi.requestUpdate();
    }

    // Resets session/telemetry state and begins BLE advertising scans.
    function startScan() {
        cancelUnlockTimer();
        queue = [];
        busy = false;
        unlocked = false;
        hasControl = false;
        isPairing = false;
        isConnected = false;
        isMoving = false;
        liveSpeedKmhTenths = 0;
        totalDistanceMeters = 0;
        elapsedSeconds = 0;
        vendorWriteChar = null;
        ftmsCpChar = null;
        batchCount = 0;
        scanCount = 0;
        namedCount = 0;
        uuid1826Count = 0;
        statusText = "SCAN";
        detailText = "";
        Ble.setScanState(Ble.SCAN_STATE_SCANNING);
        WatchUi.requestUpdate();
    }

    // Stops scanning, unpairs any active BLE connection, and clears cached handles.
    function stopScanOrDisconnect() {
        cancelUnlockTimer();
        queue = [];
        busy = false;
        unlocked = false;
        hasControl = false;
        isMoving = false;
        Ble.setScanState(Ble.SCAN_STATE_OFF);
        isPairing = false;
        if (device != null) {
            if (isConnected) {
                Ble.unpairDevice(device);
            }
            device = null;
        }
        isConnected = false;
        vendorWriteChar = null;
        ftmsCpChar = null;
        statusText = "DISC";
        detailText = "";
        WatchUi.requestUpdate();
    }

    // Updates scan status text when the radio transitions scan states or errors.
    function onScanStateChanged(scanState, status) {
        if (status != Ble.STATUS_SUCCESS) {
            statusText = "SCAN ERR";
            detailText = "ST " + status.toString();
            WatchUi.requestUpdate();
            return;
        }
        if (scanState == Ble.SCAN_STATE_SCANNING && !isPairing && !isConnected) {
            statusText = "SCAN";
            WatchUi.requestUpdate();
        }
    }

    // Matches advertisements by device name substring or FTMS/vendor service UUID and initiates pairing.
    function onScanResults(scanResults) {
        if (isPairing || isConnected) {
            return;
        }

        batchCount += 1;
        var matchedAny = false;

        for (var raw = scanResults.next(); raw != null; raw = scanResults.next()) {
            if (!(raw instanceof Ble.ScanResult)) {
                continue;
            }
            scanCount += 1;
            var result = raw as Ble.ScanResult;
            var name = result.getDeviceName();
            if (name != null && name.length() > 0) {
                namedCount += 1;
            }

            var matchedName = (name != null && (
                name.find("KS-") != null ||
                name.find("A1PCRS") != null ||
                name.find("WalkingPad") != null
            ));
            var matchedUuid = false;
            var uuids = result.getServiceUuids();
            if (uuids != null) {
                for (var uuid = uuids.next(); uuid != null; uuid = uuids.next()) {
                    if (uuid.equals(FTMS_SERVICE_UUID) || uuid.equals(VENDOR_SERVICE_UUID)) {
                        matchedUuid = true;
                        uuid1826Count += 1;
                        break;
                    }
                }
            }

            if (matchedName || matchedUuid) {
                matchedAny = true;
                isPairing = true;
                Ble.setScanState(Ble.SCAN_STATE_OFF);
                statusText = "PAIR";
                detailText = (name != null && name.length() > 0) ? name : "1826 MATCH";
                device = Ble.pairDevice(result);
                if (device == null) {
                    isPairing = false;
                    statusText = "PAIR ERR";
                }
                WatchUi.requestUpdate();
                break;
            }
        }

        if (!matchedAny && statusText.equals("SCAN")) {
            detailText = "B:" + batchCount.toString() + " N:" + namedCount.toString() + " U:" + uuid1826Count.toString();
            WatchUi.requestUpdate();
        }
    }

    // Handles GATT connect/disconnect transitions. On connect, resolves handles, enables CCCDs,
    // and queues the vendor unlock + FTMS Request Control (0x00) sequence.
    function onConnectedStateChanged(connectedDevice, state) {
        device = connectedDevice;
        if (state == Ble.CONNECTION_STATE_CONNECTED) {
            isPairing = false;
            isConnected = true;
            isMoving = false;
            queue = [];
            busy = false;
            unlocked = false;
            hasControl = false;

            var vendorService = connectedDevice.getService(VENDOR_SERVICE_UUID);
            var ftmsService = connectedDevice.getService(FTMS_SERVICE_UUID);
            vendorWriteChar = (vendorService != null) ? vendorService.getCharacteristic(VENDOR_WRITE_UUID) : null;
            ftmsCpChar = (ftmsService != null) ? ftmsService.getCharacteristic(FTMS_CP_UUID) : null;

            if (vendorWriteChar != null && ftmsCpChar != null) {
                statusText = "UNLOCK";
                detailText = "HANDSHAKE";
                // Enable notifications on FTMS Data (0x0100) and Vendor Notify (0x0100),
                // and indications on FTMS Control Point (0x0200).
                enqueueDesc(FTMS_SERVICE_UUID, FTMS_DATA_UUID, [0x01, 0x00]b);
                enqueueDesc(VENDOR_SERVICE_UUID, VENDOR_NOTIFY_UUID, [0x01, 0x00]b);
                enqueueDesc(FTMS_SERVICE_UUID, FTMS_CP_UUID, [0x02, 0x00]b);
                enqueueUnlockAndRequestControl();
            } else {
                statusText = "NO CHAR";
                detailText = (vendorService == null) ? "NO VEND" : ((ftmsService == null) ? "NO FTMS" : "NO CP");
            }
        } else {
            cancelUnlockTimer();
            queue = [];
            busy = false;
            unlocked = false;
            hasControl = false;
            isMoving = false;
            isPairing = false;
            isConnected = false;
            vendorWriteChar = null;
            ftmsCpChar = null;
            statusText = "DISC";
            detailText = "ST " + state.toString();
        }
        WatchUi.requestUpdate();
    }

    // Completes a queued CCCD descriptor write and drains the next queued BLE operation.
    function onDescriptorWrite(descriptor, status) {
        busy = false;
        if (status != Ble.STATUS_SUCCESS) {
            detailText = "CCCD " + status.toString();
            WatchUi.requestUpdate();
        }
        drainQueue();
    }

    // Completes a queued characteristic write. After the vendor unlock write succeeds,
    // arms the 150ms settle timer before draining subsequent FTMS writes.
    function onCharacteristicWrite(characteristic, status) {
        busy = false;
        if (status != Ble.STATUS_SUCCESS) {
            queue = [];
            statusText = "WR ERR";
            detailText = "ST " + status.toString();
            WatchUi.requestUpdate();
            return;
        }
        if (characteristic.getUuid().equals(VENDOR_WRITE_UUID)) {
            armUnlockTimer();
            return;
        }
        detailText = "WR OK " + formatTenths(currentSpeedMphTenths);
        WatchUi.requestUpdate();
        drainQueue();
    }

    // Processes incoming notifications/indications from vendor notify, FTMS Data, and FTMS Control Point.
    function onCharacteristicChanged(characteristic, value) {
        var uuid = characteristic.getUuid();
        if (uuid.equals(VENDOR_NOTIFY_UUID)) {
            unlocked = true;
            cancelUnlockTimer();
            drainQueue();
            return;
        }

        if (uuid.equals(FTMS_DATA_UUID)) {
            parseFtmsTreadmillData(value);
            WatchUi.requestUpdate();
            return;
        }

        if (uuid.equals(FTMS_CP_UUID) && value.size() >= 3) {
            // 0x80 <op> <result>: 0x00 0x01 = Request Control succeeded; 0x02 0x05 = Control not permitted.
            if (value[0] == 0x80 && value[1] == 0x00 && value[2] == 0x01) {
                hasControl = true;
                if (!isMoving) {
                    statusText = "RDY";
                }
                detailText = "CTRL OK";
                WatchUi.requestUpdate();
            } else if (value[0] == 0x80 && value[1] == 0x02 && value[2] == 0x05) {
                hasControl = false;
                statusText = "LOCKED";
                WatchUi.requestUpdate();
            }
        }
    }

    // Parses Bluetooth SIG FTMS Treadmill Data (0x2ACD) little-endian fields based on the 16-bit flags mask.
    private function parseFtmsTreadmillData(value as Lang.ByteArray) {
        if (value == null || value.size() < 4) {
            return;
        }
        var flags = (value[0] & 0xFF) | ((value[1] & 0xFF) << 8);
        var idx = 2;

        // Bit 0 == 0 means Instantaneous Speed (uint16 LE, 0.01 km/h) is present.
        if ((flags & 0x0001) == 0) {
            if (idx + 1 < value.size()) {
                var speedRaw = (value[idx] & 0xFF) | ((value[idx + 1] & 0xFF) << 8);
                liveSpeedKmhTenths = Math.round(speedRaw / 10.0).toNumber();
                isMoving = (speedRaw > 0);
                if (isMoving && (statusText.equals("RDY") || statusText.equals("UNLOCK"))) {
                    statusText = "RUN";
                } else if (!isMoving && statusText.equals("RUN")) {
                    statusText = "RDY";
                }
                idx += 2;
            }
        }

        // Advance past optional fields according to their flag bits so offsets stay aligned.
        if ((flags & 0x0002) != 0) { idx += 2; } // Average Speed
        if ((flags & 0x0004) != 0) { // Total Distance (uint24 LE, meters)
            if (idx + 2 < value.size()) {
                totalDistanceMeters = (value[idx] & 0xFF)
                    | ((value[idx + 1] & 0xFF) << 8)
                    | ((value[idx + 2] & 0xFF) << 16);
                idx += 3;
            }
        }
        if ((flags & 0x0008) != 0) { idx += 3; } // Inclination + Ramp Angle
        if ((flags & 0x0010) != 0) { idx += 2; } // Elevation Gain
        if ((flags & 0x0020) != 0) { idx += 3; } // Instantaneous Pace + Average Pace
        if ((flags & 0x0040) != 0) { idx += 5; } // Energy
        if ((flags & 0x0080) != 0) { idx += 1; } // Heart Rate
        if ((flags & 0x0100) != 0) { idx += 1; } // Metabolic Equivalent
        if ((flags & 0x0200) != 0) { idx += 4; } // Elapsed Time + Remaining Time
        if ((flags & 0x0400) != 0) { idx += 2; } // Force + Power
        if ((flags & 0x0800) != 0) { // Elapsed Time (uint16 LE, seconds)
            if (idx + 1 < value.size()) {
                elapsedSeconds = (value[idx] & 0xFF) | ((value[idx + 1] & 0xFF) << 8);
                idx += 2;
            }
        }
    }

    // Timer callback marking the vendor unlock handshake as settled and resuming queued writes.
    function onUnlockTimerElapsed() as Void {
        unlockTimer = null;
        unlocked = true;
        drainQueue();
    }

    // Clamps target speed (1.0–6.0 mph), guards against sending speed while stopped,
    // converts MPH to FTMS 0.01 km/h, and enqueues Control Point opcode 0x02 (Set Target Speed).
    function setSpeedMphTenths(tenthsMph) {
        if (tenthsMph < MIN_SPEED_TENTHS) { tenthsMph = MIN_SPEED_TENTHS; }
        if (tenthsMph > MAX_SPEED_TENTHS) { tenthsMph = MAX_SPEED_TENTHS; }
        currentSpeedMphTenths = tenthsMph;

        if (!isConnected || ftmsCpChar == null || vendorWriteChar == null) {
            detailText = "NOT READY";
            return;
        }

        // Prevent sending speed commands in RDY/stopped state so the belt doesn't start out of sync with its display.
        if (!isMoving) {
            detailText = "BELT STOPPED";
            return;
        }

        if (!unlocked || !hasControl) {
            enqueueUnlockAndRequestControl();
        }

        var kmh = (tenthsMph / 10.0) * KM_PER_MILE;
        var rawKmhHundredths = Math.round(kmh * 100.0).toNumber();
        var payload = [0x02, rawKmhHundredths & 0xFF, (rawKmhHundredths >> 8) & 0xFF]b;
        enqueueChar(FTMS_SERVICE_UUID, FTMS_CP_UUID, payload, Ble.WRITE_TYPE_DEFAULT);
    }

    // Converts parsed live km/h telemetry into tenths of MPH for display.
    function getLiveSpeedMphTenths() {
        var mph = (liveSpeedKmhTenths / 10.0) / KM_PER_MILE;
        return Math.round(mph * 10.0).toNumber();
    }

    // Converts total distance in meters into hundredths of a mile for display.
    function getDistanceMilesHundredths() {
        var miles = (totalDistanceMeters / 1609.344);
        return Math.round(miles * 100.0).toNumber();
    }

    // Formats tenths (e.g. 25 -> "2.5").
    function formatTenths(tenths) {
        var whole = tenths / 10;
        var frac = tenths % 10;
        if (frac < 0) { frac = -frac; }
        return whole.toString() + "." + frac.toString();
    }

    // Formats hundredths with leading zero on fractional part (e.g. 5 -> "0.05").
    function formatHundredths(hundredths) {
        var whole = hundredths / 100;
        var frac = hundredths % 100;
        var pad = (frac < 10) ? "0" : "";
        return whole.toString() + "." + pad + frac.toString();
    }

    // Formats elapsed seconds as M:SS.
    function formatElapsed() {
        var mins = elapsedSeconds / 60;
        var secs = elapsedSeconds % 60;
        var pad = (secs < 10) ? "0" : "";
        return mins.toString() + ":" + pad + secs.toString();
    }

    // Combines status and detail strings for the debug line.
    function getDebugSummary() {
        if (detailText.length() > 0) {
            return statusText + " " + detailText;
        }
        return statusText;
    }

    // Enqueues the vendor unlock write followed by FTMS Request Control (0x00).
    private function enqueueUnlockAndRequestControl() {
        enqueueChar(VENDOR_SERVICE_UUID, VENDOR_WRITE_UUID, UNLOCK_BYTES, Ble.WRITE_TYPE_DEFAULT);
        enqueueChar(FTMS_SERVICE_UUID, FTMS_CP_UUID, [0x00]b, Ble.WRITE_TYPE_DEFAULT);
    }

    // Appends a characteristic write to the FIFO queue and starts draining if idle.
    private function enqueueChar(serviceUuid, charUuid, data, writeType) {
        queue.add({
            "kind" => "char",
            "svc" => serviceUuid,
            "chr" => charUuid,
            "data" => data,
            "type" => writeType
        });
        drainQueue();
    }

    // Appends a CCCD descriptor write to the FIFO queue and starts draining if idle.
    private function enqueueDesc(serviceUuid, charUuid, data) {
        queue.add({
            "kind" => "desc",
            "svc" => serviceUuid,
            "chr" => charUuid,
            "data" => data
        });
        drainQueue();
    }

    // Starts the 150ms one-shot unlock settle timer.
    private function armUnlockTimer() {
        cancelUnlockTimer();
        var t = new Timer.Timer();
        unlockTimer = t;
        var cb = method(:onUnlockTimerElapsed);
        t.start(cb, 150, false);
    }

    // Stops and clears any pending unlock timer.
    private function cancelUnlockTimer() {
        if (unlockTimer != null) {
            unlockTimer.stop();
            unlockTimer = null;
        }
    }

    // Sends one BLE write/descriptor request at a time, respecting busy state and the unlock timer.
    private function drainQueue() {
        if (busy || device == null || unlockTimer != null || queue.size() == 0) {
            return;
        }
        var item = queue[0];
        queue = queue.slice(1, queue.size());
        busy = true;

        var svcUuid = item["svc"] as Ble.Uuid;
        var chrUuid = item["chr"] as Ble.Uuid;
        var svc = device.getService(svcUuid);
        var chr = (svc != null) ? svc.getCharacteristic(chrUuid) : null;
        if (chr == null) {
            busy = false;
            drainQueue();
            return;
        }

        if ("char".equals(item["kind"])) {
            var data = item["data"] as Lang.ByteArray;
            var writeType = item["type"] as Ble.WriteType;
            chr.requestWrite(data, { :writeType => writeType });
        } else {
            var data = item["data"] as Lang.ByteArray;
            var desc = chr.getDescriptor(CCCD_UUID);
            if (desc == null) {
                busy = false;
                drainQueue();
                return;
            }
            desc.requestWrite(data);
        }
    }
}

// 6-line watch UI:
// 1. Elapsed time (treadmill)
// 2. Current speed (MPH, treadmill)
// 3. Watch clock (largest)
// 4. Target speed (MPH, second largest)
// 5. Total distance (miles, treadmill)
// 6. Debug text (smallest)
class PadView extends WatchUi.View {
    var ble;

    function initialize(bleInstance) {
        View.initialize();
        ble = bleInstance;
    }

    // Formats the local watch clock honoring the device's 12/24-hour setting.
    function formatClockTime() {
        var now = Gregorian.info(Time.now(), Time.FORMAT_SHORT);
        var hour = now.hour;
        if (!System.getDeviceSettings().is24Hour) {
            hour = hour % 12;
            if (hour == 0) {
                hour = 12;
            }
        }
        var minute = now.min;
        var minStr = (minute < 10) ? ("0" + minute.toString()) : minute.toString();
        return hour.toString() + ":" + minStr;
    }

    // Measures font heights dynamically and distributes vertical gaps evenly across all 6 lines.
    function onUpdate(dc) {
        dc.setColor(Graphics.COLOR_WHITE, Graphics.COLOR_BLACK);
        dc.clear();

        var w = dc.getWidth();
        var h = dc.getHeight();
        var cx = w / 2;

        var line1 = "TIME " + ble.formatElapsed();
        var line2 = "SPD " + ble.formatTenths(ble.getLiveSpeedMphTenths()) + " mph";
        var line3 = formatClockTime();
        var line4 = "TGT " + ble.formatTenths(ble.currentSpeedMphTenths) + " mph";
        var line5 = "DIST " + ble.formatHundredths(ble.getDistanceMilesHundredths()) + " mi";
        var line6 = ble.getDebugSummary();

        var f1 = Graphics.FONT_SMALL;
        var f2 = Graphics.FONT_SMALL;
        var f3 = Graphics.FONT_LARGE;
        var f4 = Graphics.FONT_MEDIUM;
        var f5 = Graphics.FONT_SMALL;
        var f6 = Graphics.FONT_XTINY;

        var h1 = dc.getFontHeight(f1);
        var h2 = dc.getFontHeight(f2);
        var h3 = dc.getFontHeight(f3);
        var h4 = dc.getFontHeight(f4);
        var h5 = dc.getFontHeight(f5);
        var h6 = dc.getFontHeight(f6);

        var totalH = h1 + h2 + h3 + h4 + h5 + h6;
        var gap = (h - totalH) / 7;
        if (gap < 1) {
            gap = 1;
        }

        var y = gap;
        dc.drawText(cx, y, f1, line1, Graphics.TEXT_JUSTIFY_CENTER);
        y += h1 + gap;

        dc.drawText(cx, y, f2, line2, Graphics.TEXT_JUSTIFY_CENTER);
        y += h2 + gap;

        dc.drawText(cx, y, f3, line3, Graphics.TEXT_JUSTIFY_CENTER);
        y += h3 + gap;

        dc.drawText(cx, y, f4, line4, Graphics.TEXT_JUSTIFY_CENTER);
        y += h4 + gap;

        dc.drawText(cx, y, f5, line5, Graphics.TEXT_JUSTIFY_CENTER);
        y += h5 + gap;

        dc.drawText(cx, y, f6, line6, Graphics.TEXT_JUSTIFY_CENTER);
    }
}

// Hardware button / behavior mapping for scanning, disconnecting, and 0.1 MPH speed steps.
class PadInputDelegate extends WatchUi.BehaviorDelegate {
    var ble;

    function initialize(bleInstance) {
        BehaviorDelegate.initialize();
        ble = bleInstance;
    }

    function onSelect() {
        ble.startScan();
        return true;
    }

    function onMenu() {
        ble.stopScanOrDisconnect();
        return true;
    }

    function onPreviousPage() {
        ble.setSpeedMphTenths(ble.currentSpeedMphTenths + 1);
        WatchUi.requestUpdate();
        return true;
    }

    function onNextPage() {
        ble.setSpeedMphTenths(ble.currentSpeedMphTenths - 1);
        WatchUi.requestUpdate();
        return true;
    }
}
