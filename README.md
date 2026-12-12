# Watt Bar

Watt Bar is a lightweight power-telemetry utility with native menu-bar support
on macOS and native system-tray support on Windows.

The macOS version displays:

- Total system draw reported by `SystemLoad`
- Charger input reported by `SystemPowerIn`
- Battery charging or discharging power
- CPU usage across all cores (user + system + nice), available after the first sampling interval
- Memory pressure: percentage from `100 − kern.memorystatus_level`, with the system normal/warning/critical level from `kern.memorystatus_vm_pressure_level` (not plain memory used)
- Estimated GPU power
- Computer uptime, shown in days, hours, and minutes
- CPU temperature, with a chart of the last hour in the menu (kept in memory, so it restarts with the app)
- Optional live download and upload speeds in the menu bar, with session totals in the menu
- Fan speed in the menu, shown as off when the fan has stopped and hidden on fanless Macs
- Click to switch between the dial and more numbers in the bar. On a MacBook with a camera cutout, WattBar hides the graph first, then the label and extra columns as needed to fit. Right-click or Control-click opens the dashboard and settings.
- Option-click opens a small readings panel without resizing the bar. Option-click again, press Escape or click outside to dismiss.
- Click the dial for system draw or the temperature reading for CPU temperature. CPU toggles between usage and temperature. Memory, GPU, Network and battery flow select their matching graphs without closing the panel.
- The selected reading has an accent outline, and a small metric glyph identifies the menu bar graph
- Optional accumulated energy, tracking time, and electricity costs
- The most active applications by CPU and memory usage

## macOS menu bar and menu

Choose a layout under **Menu Bar Display**. Compact layouts keep a fixed width
as readings change. Clicking the expanded readout restores your last compact layout. Sizes refer to the artwork. macOS can add space around it.

- **Dial (24 pt)** is the default compact layout. The center shows system
  watts. The arc fills clockwise from 0 to 100 °C and turns orange at 85 °C.
  The lower mark points up while charging and down while draining. It shows
  the unit when idle. Hover for exact values or right-click for the dashboard.
- **Numbers Only (26 pt)** stacks watts above CPU temperature.
- **Slim (36 pt)** adds a battery arrow beside the two readings.
- **Flow Tile (52 pt)** includes the battery charge or drain rate in watts.

The readings panel fades in without moving the menu bar icons. It opens
immediately when macOS Reduce Motion is enabled. Right-click for the
exact battery rate under **Reading Details**. A hot CPU
or critical memory pressure adds a red dot. A memory warning adds an orange dot.
Hover over the dial to see which alerts are active.

The full menu bar readout starts with a small graph of the last five minutes,
followed by stacked columns: system draw over CPU temperature, then (optionally)
adapter input or battery drain over GPU draw, and download over upload speed.
Columns keep a fixed width, so the item does not shift as readings change. A
value turns orange only when it needs attention: CPU at 85 °C or more, or the
battery draining at 40 W or more; the original graphs turn orange with it.
The CPU Usage graph turns orange at 90% usage; Memory Pressure stays monochrome
at normal, yellow at warning and red at critical, following the system level.

Choose what the graph shows under **Menu Bar Display › Graph**: System Draw
(the default), CPU Usage, Memory Pressure, CPU Temperature, GPU Draw, Network
Download, Battery
Charge/Drain (Macs with a battery only), or Off, and under **Style** whether it
is a line (the default) or bars. Every graph takes the same width; Off removes
the graph and gives that width back. CPU Usage and Memory Pressure use a fixed 0–100% scale. The line has a
point for every 15 seconds (30
seconds at the slowest refresh) and breaks where readings are missing; each bar
averages 30 seconds. Power and network readings are scaled from zero to the
highest value WattBar has seen for that reading, which is remembered across
launches; battery charge/drain is drawn around a zero line, and CPU temperature
over its recent range. The history itself is kept in memory and starts empty
after launch.

The dashboard pairs a larger dial with CPU temperature and power source.
CPU load, memory pressure, GPU draw and fan speed share a row. The memory
dot indicates normal, warning or critical pressure. Fanless Macs omit the fan.
The temperature chart covers the last hour, followed by network activity,
energy and cost, and the busiest apps. **Reading Details** holds the telemetry
source, battery details, power state, CPU usage, memory pressure, computer
uptime and last update time.

### Refresh rate and power use

**Settings › Refresh Interval** controls how often WattBar updates. Opening
the dashboard refreshes the readings immediately. In macOS Low Power Mode,
the closed menu updates at most once every 10 seconds. Opening it restores
your chosen interval. A slower setting, such as 30 seconds, stays in effect.

When all displays are asleep or your session is inactive, WattBar stops
refreshing the interface and sampling CPU, GPU, memory, fans and network.
If energy tracking is on, it continues to sample system power at most once
every 10 seconds. With tracking off, the sensor timer stops. System sleep
pauses all sampling. WattBar checks for sleeping displays at launch, too.

## macOS requirements

- Apple silicon Mac
- macOS 13 or later
- Xcode command-line tools

## Build on macOS

```sh
./BuildWattBar.sh
open WattBar.app
```

Builds are ad-hoc signed by default. To use a specific signing identity:

```sh
SIGN_IDENTITY="Apple Development: Your Name (TEAMID)" ./BuildWattBar.sh
```

## Run on Windows

On Windows 10 or Windows 11, clone or download this repository and double-click:

```text
WattBar.Windows.cmd
```

The launcher builds `WattBar.Windows.exe` on first use and opens the WattBar
power dashboard. Closing the dashboard keeps WattBar available in the Windows
notification area; left-click the tray icon or launch WattBar again to reopen
it. The app uses Windows
PowerShell 5.1 and .NET Framework 4.8, both included with current Windows 10/11
installations. The Windows build has no NuGet, package-manager, or network
dependency.

To build and run its automated tracking/formatting checks explicitly:

```powershell
Set-ExecutionPolicy -Scope Process Bypass
.\BuildWattBar.Windows.ps1 -Test
```

The Windows tray menu provides live battery-discharge watts when the hardware
reports them or whole-device watts from an external meter bridge. On supported
desktops it also reads CPU package power and utilization from Windows hardware
energy counters and NVIDIA GPU power and utilization from the installed driver.
The current Windows build also identifies the three installed monitor models,
uses DDC/CI to detect whether each one is on or asleep, and adds its appropriate
researched wattage to the PC estimate. It provides persisted tracking time and
Wh/kWh totals, South Africa and United Kingdom costs, editable tariffs,
selectable refresh intervals, six-month bounded power history with time-of-day
summaries, and reset controls. See
[the Windows-specific documentation](Sources/WattBar.Windows/README.md) for
telemetry limitations and packaging details.

## macOS power readings

Watt Bar keeps whole-device and battery/adapter values separate:

- **System draw** is the whole-device power reading used for tracking when
  macOS exposes `SystemLoad` or a fresh external-meter sample is present.
- **Adapter input** includes both system consumption and battery charging.
- **Battery flow** is positive while charging and negative while discharging.

GPU power is estimated from Apple's IOReport energy counters. The top-app list
uses CPU activity as a useful indicator; it does not assign exact watts to each
application.

CPU temperature is read from Apple's SMC CPU die/package sensors. Sensor names
vary between Mac generations, so Watt Bar shows the value as unavailable when
the current hardware or macOS version does not expose a supported reading.

Battery and charging information is supplementary. A desktop or Mac mini is a
normal Watt Bar target, but macOS does not provide a public, universal
whole-device wall-power value on that hardware. Without a valid native reading
or external-meter sample, Watt Bar reports the capability honestly and pauses
energy/cost accumulation rather than inventing watts.

## External whole-device meter bridge

On either platform, an external plug-in power meter or smart plug can provide
real whole-device watts to Watt Bar through a local numeric sample file. A fresh
external sample takes precedence over battery telemetry because it measures the
complete device at its power source.

On macOS, have the meter integration call:

```sh
./Tools/set-external-power-sample.sh 42.7
```

On Windows PowerShell, call:

```powershell
.\Tools\Set-ExternalPowerSample.ps1 -Watts 42.7
```

The helper writes only the numeric watts value, atomically, to the platform's
Watt Bar application-data directory. Update it at least once per refresh period.
Samples older than 15 seconds or 2.5 configured refresh intervals (whichever is
longer) are rejected, so a disconnected meter cannot silently keep accumulating
stale power.

## macOS energy and cost tracking

Choose **Track Energy Usage & Cost** in the menu to start or resume
tracking. WattBar integrates successive system-draw samples over time and stores
both the active tracking duration and accumulated total in watt-hours. Turning
tracking off pauses both values; the saved totals remain available when tracking
is turned on again. Use **Reset Tracking Totals…** to start new totals.

The displayed costs convert the total to kilowatt-hours
(`kWh = Wh / 1,000`) and multiply it by each configured per-kWh tariff. Choose
**Electricity Tariffs…** to enter the rates from your own bills. The initial
example rates are R3.50/kWh for South Africa and £0.2611/kWh for the UK. They
are not universal prices: tariffs vary by provider, municipality or region,
payment method, usage band, and time. The displayed totals exclude standing charges
and any other fixed fees.

Watt Bar does not invent energy usage for periods when the app is not running,
the Mac is asleep long enough to interrupt sampling, or system-load telemetry
is unavailable. On battery, macOS may only expose a whole-device discharge-rate
estimate. External meter accuracy is determined by the connected meter. As a
result, the source label should be considered part of every reading.

Tracking totals are saved in batches every 30 seconds and immediately when
tracking is paused, totals are reset, or the app quits normally. An unexpected
forced termination can lose up to the latest 30 seconds of tracking.

## Privacy

Watt Bar operates locally. It reads platform power telemetry (and process
telemetry for the macOS active-app list) and does not send that information to
an external service.

## Notes

The GPU estimate uses the system-provided `libIOReport` interface. This interface
is not part of Apple's documented public SDK and may change in future macOS releases.
The CPU temperature reader likewise uses Apple's undocumented SMC interface and
may be unavailable or change on future hardware or macOS releases.
