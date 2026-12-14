======================================================================
                         SCRIPTS MANUAL
======================================================================

1. clock.sh
   ----------
   Description:
     A large, beautiful, centered terminal digital clock featuring
     real-time updates, color cycling, multiple font styles, and built-in
     sleep prevention.

   Usage:
     ./clock.sh

   Interactive Controls:
     • 'c' : Cycle through color palette (Neon Green, Cyan, Amber, etc.)
     • 'x' : Switch clock fonts (Massive Block, Sleek Slim, Retro Dot)
     • 'q' : Exit clock cleanly
     • Ctrl+C : Exit clock cleanly


2. sysmonitor.sh
   --------------
   Description:
     A comprehensive system monitor script tracking CPU, RAM, and multiple
     GPUs (NVIDIA, AMD dGPU/iGPU, Intel iGPU) usage, frequencies, and temperatures
     with rolling 5-minute and all-time maximum tracking.

   Usage:
     ./sysmonitor.sh

   Features & Modes (Selected via interactive arrow-key menu or SYSMON_MODE):
     • default : Full detailed view with progress bars & temperature history
     • compact : Clean multi-line ticker per component
     • table   : Perfectly aligned grid/table format
     • silent  : Critical alert monitoring only (no regular output)
     • minimal : Single-line summary ticker


3. monollama.sh
   -------------
   Description:
     I just wanted to write ./monollama.sh instead of watch -n 1 ollama ps hahahaha.

   Usage:
     ./monollama.sh
======================================================================
