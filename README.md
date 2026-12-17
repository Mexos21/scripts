# Scripts Collection

A collection of useful, high-performance Bash scripts for system monitoring, time display, and photo management.

---

## 1. sysmonitor.sh

Live system monitor tracking CPU, RAM, multiple GPUs (NVIDIA, AMD dGPU/iGPU, Intel iGPU), hard drives (storage space, I/O rates, and temperature), frequencies, temperatures, and Ollama status.

### Features
- **5 View Modes:**
  - `default`: Detailed view with progress bars, frequencies, temperatures, and 5-minute / all-time max temperature tracking.
  - `compact`: Clean multi-line ticker per component.
  - `table`: Perfectly aligned grid/table format.
  - `silent`: Critical alert monitoring only (logs to `stderr` and system `logger`).
  - `minimal`: Single-line summary ticker.
- **Interactive Mode Selector:** Interactive arrow-key menu on startup (with a 10-second timeout, fallback to `default`, or direct key press `1-5`).
- **Multi-GPU Support:** Automatic detection of NVIDIA (`nvidia-smi`), AMD (`sysfs` / `rocm-smi`), and Intel iGPUs (`i915` / `xe` drivers).
- **Hard Drives Monitoring:** Real-time tracking of mounted block storage space usage, read/write I/O speeds (`/proc/diskstats`), and drive temperatures.
- **Ollama Integration:** Live `ollama ps` output toggleable in real-time by pressing `o` / `O`.
- **Live Component Toggles:** Instantly toggle CPU, RAM, GPU, Disks, and Ollama visibility during execution using single keystrokes.
- **Robustness:** Locale-independent numeric handling (`LC_NUMERIC=C`), fallback calculation for memory (`MemAvailable` / `MemFree`), and `sysfs` CPU frequency scaling support.

### Usage
```bash
./sysmonitor.sh [-o] [-d] [-m mode] [-i seconds] [-w seconds] [-h]
```

### Options
- `-o`: Show `ollama ps` output on startup.
- `-d`: Show hard drive monitoring on startup.
- `-m MODO`: Initial view mode (`default` | `compact` | `table` | `silent` | `minimal`).
- `-i SEG`: Refresh interval in seconds (default: `1`).
- `-w SEG`: History window in seconds for rolling maximums (default: `300`).
- `-h`: Show help message.

### Environment Variables & Thresholds
Custom thresholds can be overridden via environment variables:
- `SYSMON_INTERVAL`: Refresh interval (seconds).
- `SYSMON_WINDOW`: History window (seconds).
- `SYSMON_OLLAMA`: Set to `1` to enable Ollama by default.
- `SYSMON_DISKS`: Set to `1` to enable Hard Drives by default.
- `SYSMON_MODE`: Default startup mode.
- `CPU_WARN` / `CPU_CRIT`: CPU temperature thresholds (default: 70°C / 85°C).
- `GPU_WARN` / `GPU_CRIT`: GPU temperature thresholds (default: 70°C / 90°C).
- `RAM_WARN` / `RAM_CRIT`: RAM usage percentage thresholds (default: 75% / 90%).
- `DISK_WARN` / `DISK_CRIT`: Disk usage percentage thresholds (default: 75% / 90%).

### Interactive Controls (During Execution)
- `c` / `C`: Toggle CPU display on/off.
- `r` / `R`: Toggle RAM display on/off.
- `g` / `G`: Toggle GPU display on/off.
- `d` / `D`: Toggle Hard Drives display on/off.
- `o` / `O`: Toggle `ollama ps` display on/off.
- `Ctrl+C`: Exit cleanly.

---

## 2. clock.sh

A large, uniform-width digital clock featuring real-time updates, color cycling, multiple font styles, and built-in screen sleep/idle prevention (`systemd-inhibit` and `xset`).

### Usage
```bash
./clock.sh
```

### Interactive Controls
- `'c'`: Cycle through color palettes (Neon Green, Bright Cyan, Amber Yellow, Hot Pink, Electric Blue, Bright White).
- `'x'`: Switch clock fonts (Massive Block, Sleek Slim, Retro Dot).
- `'q'` or `Ctrl+C`: Exit cleanly.

---

## 3. photopicker.sh

An interactive photo curation tool powered by `nsxiv` to review images in a parent directory, mark selections, and automatically copy the marked JPEGs along with their paired RAW files (NEF, CR2, CR3, ARW, DNG, RAF, ORF) to a destination folder.

### Requirements
- `nsxiv` (`sudo apt install nsxiv`)
- Optional: `zenity` for graphical folder selection dialogs.

### Usage
```bash
./photopicker.sh
```
