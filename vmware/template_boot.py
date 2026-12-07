"""Start a campaign in a disposable copy of the AIOS VMware template."""
import base64
import json
from pathlib import Path
import re
import subprocess
import tempfile

from guest import campaign


def main():
    encoded = subprocess.check_output(
        ["/usr/bin/vmtoolsd", "--cmd", "info-get guestinfo.aios_run"],
        text=True, timeout=15,
    ).strip()
    packet = json.loads(base64.b64decode(encoded, validate=True))
    password = packet["guest_password"]
    config = packet["config"]
    if not re.fullmatch(r"[A-F0-9]{48}", password):
        raise ValueError("Invalid per-run guest credential")
    if not re.fullmatch(r"\d{8}t\d{6}z-[a-f0-9]{12}", config["run_id"]):
        raise ValueError("Invalid campaign ID")
    subprocess.run(
        ["/usr/sbin/chpasswd"], input=f"aios:{password}\n", text=True, check=True,
    )
    with tempfile.TemporaryDirectory(prefix="aios-", dir="/run") as directory:
        path = Path(directory) / "config.json"
        path.write_text(json.dumps(config), encoding="utf-8")
        campaign(path, Path("/var/lib/aios-campaign"))


if __name__ == "__main__":
    main()
