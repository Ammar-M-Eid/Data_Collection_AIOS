"""Launch with python3 collector_ui.py. Tkinter desktop setup for Linux collection."""

from datetime import datetime
import os
from pathlib import Path
import queue
import shlex
import signal
import subprocess
import sys
import threading
import tkinter as tk
from tkinter import filedialog, messagebox, ttk

from easy_collect import CATEGORIES, MODES, build_sessions
from system_collector import GROUPS


class CollectorApp:
    def __init__(self, window):
        self.window = window
        self.process = None
        self.messages = queue.Queue()
        window.title("AIOS — System Data Collector")
        window.geometry("880x780")
        window.minsize(750, 650)
        frame = ttk.Frame(window, padding=20)
        frame.pack(fill="both", expand=True)
        ttk.Label(frame, text="System Data Collector", font=("Arial", 20, "bold")).pack(anchor="w")
        ttk.Label(frame, text="Choose sessions, sampling time, workload conditions and telemetry.").pack(anchor="w", pady=(4, 14))
        settings = ttk.LabelFrame(frame, text="Sessions and duration", padding=10)
        settings.pack(fill="x")
        self.count = tk.StringVar(value="4")
        self.duration = tk.StringVar(value="Custom duration")
        self.custom = tk.StringVar(value="60")
        self.duration_unit = tk.StringVar(value="minutes")
        self.length = tk.StringVar(value="15")
        ttk.Label(settings, text="Number of sessions (sections)").grid(row=0, column=0, sticky="w")
        ttk.Spinbox(settings, from_=1, to=10000, textvariable=self.count, width=10).grid(row=0, column=1, sticky="w", padx=12)
        ttk.Label(settings, text="Collection duration").grid(row=1, column=0, sticky="w", pady=8)
        duration_box = ttk.Combobox(settings, textvariable=self.duration, state="readonly", width=30,
                    values=("Custom duration", "Full collection (all sessions)"))
        duration_box.grid(row=1, column=1, sticky="w", padx=12)
        duration_box.bind("<<ComboboxSelected>>", lambda _: self.update_duration())
        ttk.Label(settings, text="Total sampling duration (your choice)").grid(row=2, column=0, sticky="w")
        custom_fields = ttk.Frame(settings)
        custom_fields.grid(row=2, column=1, sticky="w", padx=12)
        self.custom_entry = ttk.Entry(custom_fields, textvariable=self.custom, width=12)
        self.custom_entry.pack(side="left")
        self.unit_box = ttk.Combobox(custom_fields, textvariable=self.duration_unit, state="readonly",
                                     values=("seconds", "minutes", "hours"), width=10)
        self.unit_box.pack(side="left", padx=(8, 0))
        ttk.Label(settings, text="Minutes per session (full collection)").grid(row=3, column=0, sticky="w", pady=(8, 0))
        self.length_entry = ttk.Entry(settings, textvariable=self.length, width=12)
        self.length_entry.grid(row=3, column=1, sticky="w", padx=12, pady=(8, 0))
        ttk.Label(settings, text="Custom: split your total time across sessions. Full: finish all sessions at your chosen length.",
                  wraplength=780).grid(row=4, column=0, columnspan=2, sticky="w", pady=(8, 0))
        self.update_duration()
        self.modes = self.checks(frame, "Workload condition — selected combinations cycle across sessions", MODES, ("varied",))
        self.resources = self.checks(frame, "Resources to exercise — mixed runs CPU + memory + I/O together", CATEGORIES, CATEGORIES)
        self.telemetry = self.checks(frame, "Telemetry to record — independent of the workload; PSI always included", GROUPS, GROUPS)
        output = ttk.Frame(frame)
        output.pack(fill="x", pady=10)
        self.root = tk.StringVar(value=str(Path("collections") / datetime.now().strftime("%Y%m%d_%H%M%S")))
        ttk.Label(output, text="Output folder").pack(side="left")
        ttk.Entry(output, textvariable=self.root).pack(side="left", fill="x", expand=True, padx=10)
        ttk.Button(output, text="Browse", command=self.browse).pack(side="left")
        self.simulate = tk.BooleanVar(value=False)
        ttk.Checkbutton(frame, text="Simulation test (fake telemetry, no real load)", variable=self.simulate).pack(anchor="w")
        ttk.Label(frame, text="Real runs require Linux. Pressure is measured in the current OS; a VM records its guest.\n"
                  "Total time means sampling time; preparation, startup and saving add elapsed time.\n"
                  "Pressure mode requests strong load; observed stalls depend on the machine.", wraplength=810).pack(anchor="w", pady=8)
        buttons = ttk.Frame(frame)
        buttons.pack(fill="x", pady=(0, 8))
        self.preview_button = ttk.Button(buttons, text="Preview plan", command=self.preview)
        self.preview_button.pack(side="left")
        self.start_button = ttk.Button(buttons, text="Start collection", command=self.start)
        self.start_button.pack(side="left", padx=10)
        self.stop_button = ttk.Button(buttons, text="Stop and save", command=self.stop, state="disabled")
        self.stop_button.pack(side="left")
        self.status = tk.StringVar(value="Ready — preview your settings or start collecting.")
        ttk.Label(frame, textvariable=self.status).pack(anchor="w")
        log_frame = ttk.Frame(frame)
        log_frame.pack(fill="both", expand=True, pady=(6, 0))
        self.log = tk.Text(log_frame, height=10, wrap="word", state="disabled")
        scrollbar = ttk.Scrollbar(log_frame, command=self.log.yview)
        self.log.configure(yscrollcommand=scrollbar.set)
        scrollbar.pack(side="right", fill="y")
        self.log.pack(fill="both", expand=True)
        window.protocol("WM_DELETE_WINDOW", self.close)
        window.after(100, self.poll)

    def update_duration(self):
        custom = self.duration.get() == "Custom duration"
        self.custom_entry.configure(state="normal" if custom else "disabled")
        self.unit_box.configure(state="readonly" if custom else "disabled")
        self.length_entry.configure(state="normal" if self.duration.get().startswith("Full") else "disabled")

    def checks(self, parent, title, choices, selected):
        box = ttk.LabelFrame(parent, text=title, padding=8)
        box.pack(fill="x", pady=(10, 0))
        variables = {}
        for name in choices:
            variables[name] = tk.BooleanVar(value=name in selected)
            ttk.Checkbutton(box, text=name.upper() if name in ("cpu", "io") else name.title(), variable=variables[name]).pack(side="left", padx=(0, 14))
        return variables

    def browse(self):
        folder = filedialog.askdirectory()
        if folder:
            self.root.set(str(Path(folder) / datetime.now().strftime("collection_%Y%m%d_%H%M%S")))

    def command(self):
        modes = [k for k, v in self.modes.items() if v.get()]
        resources = [k for k, v in self.resources.items() if v.get()]
        telemetry = [k for k, v in self.telemetry.items() if v.get()]
        if not telemetry:
            raise ValueError("Select at least one telemetry group")
        choice = self.duration.get()
        total = None
        if choice == "Custom duration":
            factor = {"seconds": 1 / 60, "minutes": 1, "hours": 60}.get(self.duration_unit.get())
            if factor is None:
                raise ValueError("Choose seconds, minutes or hours")
            total = float(self.custom.get()) * factor
        elif choice != "Full collection (all sessions)":
            raise ValueError("Choose Custom duration or Full collection")
        length = float(self.length.get()) if choice.startswith("Full") else 15
        count = int(self.count.get())
        build_sessions(count, modes, resources, None if total is None else total * 60, length * 60)
        if not self.root.get().strip():
            raise ValueError("Choose an output folder")
        cmd = [sys.executable, "-u", str(Path(__file__).with_name("easy_collect.py")),
               "--sessions", str(count), "--modes", *modes, "--resources", *resources,
               "--telemetry", *telemetry, "--root", str(Path(self.root.get()).expanduser().resolve())]
        cmd += ["--session-minutes", str(length)] if total is None else ["--minutes", str(total)]
        if self.simulate.get():
            cmd.append("--simulate")
        return cmd

    def append(self, text):
        self.log.configure(state="normal")
        self.log.insert("end", text + "\n")
        self.log.see("end")
        self.log.configure(state="disabled")

    def launch(self, preview):
        try:
            cmd = self.command()
            if preview:
                cmd.append("--plan")
            elif sys.platform != "linux" and not self.simulate.get():
                raise ValueError("Open this interface on Linux for real collection. Windows supports preview and simulation.")
            self.append("Command: " + shlex.join(cmd))
            self.process = subprocess.Popen(cmd, stdout=subprocess.PIPE, stderr=subprocess.STDOUT,
                                            text=True, encoding="utf-8", errors="replace")
        except (ValueError, OSError) as error:
            messagebox.showerror("Check collection settings", str(error))
            return
        self.start_button.configure(state="disabled")
        self.preview_button.configure(state="disabled")
        self.stop_button.configure(state="normal")
        self.status.set("Previewing plan…" if preview else "Collecting — settings above apply to the next run.")
        process = self.process

        def read_output():
            for line in process.stdout:
                self.messages.put(("line", line.rstrip()))
            self.messages.put(("done", process.wait()))
        threading.Thread(target=read_output, daemon=True).start()

    def preview(self):
        self.launch(True)

    def start(self):
        self.launch(False)

    def stop(self):
        if self.process and self.process.poll() is None:
            self.status.set("Stopping workloads and saving results…")
            self.stop_button.configure(state="disabled")
            if os.name == "nt":
                self.process.terminate()
            else:
                self.process.send_signal(signal.SIGINT)

    def poll(self):
        while not self.messages.empty():
            kind, value = self.messages.get_nowait()
            if kind == "line":
                self.append(value)
            else:
                self.process = None
                self.status.set("Finished successfully." if value == 0 else f"Stopped or failed (exit {value}); see log and saved results.")
                self.start_button.configure(state="normal")
                self.preview_button.configure(state="normal")
                self.stop_button.configure(state="disabled")
        self.window.after(100, self.poll)

    def close(self):
        if self.process and self.process.poll() is None:
            self.stop()
            self.append("Wait for cleanup to finish, then close this window.")
        else:
            self.window.destroy()


if __name__ == "__main__":
    window = tk.Tk()
    CollectorApp(window)
    window.mainloop()
