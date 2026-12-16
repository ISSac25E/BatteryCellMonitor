# Battery Cell Monitor — Release History

> **Release Policy:** Previously released `v1` files are frozen and untouched inside `v1/`. Each version lives in its own matching folder (`v1/`, `v2/`, ...), and each client `.zip` contains only the bare minimum runtime files needed to connect to the board (no `.ino`, no release notes).

---

## v1.0 (Released to Client — Frozen in `v1/`)
**Files (Untouched):**
- `v1/BatteryCellMonitor/BatteryCellMonitor.ino`
- `v1/BatteryCellMonitor.ps1`
- `v1/Launch_BatteryMonitor.bat`
- `v1/BatteryCellMonitor_v1.zip` *(contains only `BatteryCellMonitor.ps1`, `Launch_BatteryMonitor.bat`)*

**Summary:**
- 6-cell series voltage monitor on Arduino Nano (`A1`–`A6`) using external `3.3V` reference (`3V3 -> AREF`).
- Sequential 64× oversampling per channel (`A1`..`A6`), default 1 Hz logging.
- 16-slot × 64-byte circular EEPROM calibration with 2-point linear fit and CRC-16.
- Windows Forms GUI with CSV auto-save, USB disconnect/reconnect recovery, Windows sleep prevention, and Microsoft Excel COM line-chart export.

---

## v2.0 (Current Release — Located in `v2/`)
**Files:**
- `v2/BatteryCellMonitor_v2/BatteryCellMonitor_v2.ino` — Updated Arduino Nano firmware
- `v2/BatteryCellMonitor_v2.ps1` — Multi-threaded C# serial & local HTTP backend
- `v2/ui.html` — Zero-dependency interactive HTML5 Canvas live graphing dashboard (mouse & multi-touch)
- `v2/Launch_BatteryMonitor_v2.bat` — Double-click desktop launcher
- `v2/BatteryCellMonitor_v2.zip` *(contains only `BatteryCellMonitor_v2.ps1`, `Launch_BatteryMonitor_v2.bat`, `ui.html`)*

### What's New in v2.0

#### 1. Eliminated Phantom Cell Voltage Spikes During Sharp Load Transients (`BatteryCellMonitor_v2.ino`)
- **Root Cause in v1:** v1 read `A1` 64 times sequentially (~7.7 ms), then `A2` 64 times (~7.7 ms), ..., taking ~46 ms across `A1`–`A6`. When a sharp load turned on or released mid-sweep between adjacent channels `A(N-1)` and `A(N)`, subtracting `A(N) - A(N-1)` combined a loaded reading with an unloaded reading, creating a large fake upward or downward voltage spike on a single cell.
- **Fix in v2:**
  - **Bidirectional Interleaved Round-Robin Burst Sampling:** Sweeps `A1 → A6` immediately followed by `A6 → A1`, repeated 8 times (16 samples/channel, ~10.8 ms total burst). Because forward and reverse passes are mirror-symmetric, the average sample timestamp is mathematically identical across all 6 channels (zero linear ramp skew) and single-edge step artifacts are reduced by >100×.
  - **2× Faster ADC Clock:** ADC prescaler changed from `128` (125 kHz) to `64` (250 kHz, ~52 µs/read), preserving full 10-bit accuracy for voltage divider impedances $\le 10\text{ k}\Omega$ (e.g., $30\text{ k}\Omega \parallel 7.5\text{ k}\Omega = 6\text{ k}\Omega$).
  - **Higher Burst Sample Rate:** Default interval changed from `1000 ms` (1 Hz) to **`100 ms` (10 Hz)** for 1-minute burst tests, selectable from **50 ms (20 Hz)** up to **60 s** for overnight discharge/charge cycles.
  - **100% EEPROM Compatible with v1:** Uses the exact same 16-slot circular EEPROM structure and CRC-16, preserving any existing calibration when upgrading from v1.

#### 2. Live Interactive Graph Readout (No Excel or Python Required)
- **Zero-Dependency Desktop UI:** Opens in a clean native app window (Edge/Chrome `--app` mode) served locally over `127.0.0.1` with zero admin privileges, zero internet, zero Python, and zero Microsoft Excel required.
- **Elapsed Time X-Axis:** Displays elapsed time (`0.0s`, `12.5s`, `1m 05s`, `2h 14m`) with one-click **Reset 0s** (also logs both `Elapsed_s` and wall-clock `Timestamp` in CSV).
- **Full Manipulation & Precision Inspection:**
  - Mouse-wheel zoom on X-axis (and `Shift+Wheel` or Y-axis gutter wheel for Y-axis).
  - Click-and-drag pan + `Shift+Drag` (or **Box Zoom** button) to zoom straight into sharp load spikes.
  - Hover crosshair snaps to exact samples, bolds the closest line under your cursor, and displays exact elapsed time, all 6 cell voltages, pack total, and cell spread ($\Delta V$ in mV).
  - Hovering over any Cell 1–6 card spotlights that exact line (dimming the other 5); clicking toggles visibility.
  - Quick time windows (`All`, `10s`, `30s`, `60s`, `5m`, `1h`) + **Min-Max Pixel-Bucket Decimation** so overnight 50,000+ point tests stay at 60 FPS without hiding sharp spikes.
- **Standalone Offline Chart Export & CSV Viewer:**
  - **Open CSV...** loads any v1 or v2 CSV directly into the interactive graph.
  - **Save Interactive Chart (.html)** exports a single self-contained `.html` file that opens offline in any browser with full zoom, drag, and hover inspection.

---

## v3.0 (Current Release — Located in `v3/`)
**Files:**
- `v3/BatteryCellMonitor_v3/BatteryCellMonitor_v3.ino` — Reversed cell tap order (`A6 → A1`) with per-physical-pin EEPROM calibration
- `v3/BatteryCellMonitor_v3.ps1` — Extension-free isolated browser launcher & multi-threaded C# backend
- `v3/ui.html` — Decluttered UI, Full-View Expand Graph, live-preserving touch/mouse resize, dynamic offline HTML report stats
- `v3/Launch_BatteryMonitor_v3.bat` — Double-click desktop launcher
- `v3/BatteryCellMonitor_v3.zip` *(contains only `BatteryCellMonitor_v3.ps1`, `Launch_BatteryMonitor_v3.bat`, `ui.html`)*

### What's New in v3.0
1. **Reversed Cell Input Order (`A6 → A1`) — Zero Recalibration & Zero EEPROM Migration:**
   - Physical pin calibration in EEPROM remains strictly indexed per physical pin (`0=A1 .. 5=A6`), identical byte-for-byte to v1/v2.
   - Cell subtraction now runs from `A6` (Cell 1 near GND) up to `A1` (Cell 6 / Pack `+`) via `CELL_TAP_PIN_INDEX`, preserving existing calibration seamlessly.
   - `v3` app remains backward-compatible with `v1`, `v2`, and `v3` firmware (auto-detecting `ORDER=A6_TO_A1` from `#READY`).
2. **Isolated, Extension-Free Browser Launcher:**
   - Launches Edge/Chrome with `--disable-extensions` and an isolated `--user-data-dir` profile so personal browser extensions (e.g., AdBlock update popups) can never open inside the app.
3. **Uninterrupted Full-View Graph Expand (`⤢ Expand` / `F` / `Esc`):**
   - One click expands the graph to fill 100% of the window, covering all toolbars and cards with only a small floating `✕ Exit Full View` pill.
4. **Live-Preserving Resize & Seamless 2-Finger Touch Navigation (Zero Extra Buttons):**
   - Pinching horizontally/vertically (or using Mouse Wheel / Shift+Wheel) while LIVE resizes the live time window and/or voltage range **without breaking live tracking**.
   - Dragging rightward (1-finger or 2-finger) smoothly breaks live mode to inspect past spikes; dragging back to the right live edge automatically snaps right back into LIVE tracking.
5. **Decluttered UI & Dynamic Offline HTML Report Cards:**
   - Removed the cluttering CSV bar from the main screen and promoted **Save HTML Graph** to a primary action (optional overnight CSV auto-save, CSV snapshot, and Open CSV remain tucked neatly under **More ▾**).
   - Exported standalone `.html` reports no longer display frozen last-sample battery voltages: cards show session **Avg / Min / Max / Drop** when idle and dynamically update to the exact inspected voltages whenever you hover or tap on the chart.

