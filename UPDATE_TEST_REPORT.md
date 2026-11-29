# Simple collection update verification

Latest duration interface update: the GUI now offers Custom duration (user-entered seconds, minutes or hours) and Full collection (all sessions). Direct GUI-to-CLI plan checks passed for 2.5 hours, 37 minutes, 720 seconds, and four full sessions of 7.5 minutes each. Enabled/disabled fields and rejection of zero, negative, nonfinite and nonnumeric durations were checked. All six simple-collection tests passed again. README.md, QUICK_START.md and START_HERE.txt now describe these choices.

Verified on Windows with Python 3.13.5:

- 21 original regression/integration tests passed, including hard-kill cleanup, resumption, labeling, packaging, validation gates and merging.
- Six added tests passed: exact total-duration allocation and combination coverage; full-session scheduling and modes; real-page memory command limits; proc fixture collection with CSV/gzip sidecar preservation; timestamp/counter-reset rejection; and a simulated three-session idle/normal/pressure mixed run with observed PSI reports and ZIP checks.
- A separate simulated idle/normal/pressure mixed collection completed and saved three validated sessions.
- The original Tkinter window was instantiated successfully and its original default settings produced a valid four-hour collection command; the duration controls have since been updated as described above.
- Python source compilation passed.

Real stress-ng/fio execution, real Linux proc/sensor access, physical-host pressure and Linux desktop appearance were not tested here. WSL was inaccessible in this environment. Simulation verifies software behavior and generates fake telemetry; it does not establish resource pressure. The included fixtures exercise parsing and data preservation but cannot certify performance on a particular host.

For Linux acceptance, preview a plan, run a small real collection, inspect both CSV and gzip snapshots, check actual measured PSI and workload-limit events, and exercise Stop and save before running a long collection. See QUICK_START.md for commands and prerequisites.
