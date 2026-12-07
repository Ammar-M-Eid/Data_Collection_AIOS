#!/usr/bin/env bash
# Run from Git Bash on Windows. The PowerShell launcher manages VMware.
set -euo pipefail

usage() {
    cat <<'EOF'
Usage: bash run-aios.sh [--smoke] [--publish]
  Default    Run the full campaign and save the data locally.
  --smoke    Run three short local validation trials with VMware visible.
  --publish  Run the full campaign and try to publish using existing Git credentials.
EOF
}

fail() {
    printf 'AIOS: %s\n' "$*" >&2
    exit 1
}

smoke=false
publish=false
for option in "$@"; do
    case "$option" in
        --smoke) smoke=true ;;
        --publish) publish=true ;;
        -h|--help) usage; exit 0 ;;
        *) usage >&2; fail "Unknown option $option" ;;
    esac
done
if $smoke && $publish; then
    fail 'Choose either --smoke or --publish.'
fi

case ${MSYSTEM:-} in
    MINGW*|MSYS|UCRT*) ;;
    *) fail 'Open Git Bash from Git for Windows to run this launcher.' ;;
esac
for executable in git cygpath pwsh.exe wsl.exe; do
    command -v "$executable" >/dev/null || fail "Required command missing: $executable"
done
export MSYS2_ARG_CONV_EXCL='*'
export GIT_TERMINAL_PROMPT=0
export GCM_INTERACTIVE=Never

prompt_path() {
    local value
    read -r -p "$1" value || return 1
    # Windows Explorer's Copy as path adds a matching pair of double quotes.
    if [[ $value == \"*\" ]]; then
        value=${value:1:${#value}-2}
    fi
    printf '%s' "$value"
}

iso_input=$(prompt_path 'Ubuntu Desktop ISO path: ') || fail 'An ISO path is required.'
[[ -n $iso_input ]] || fail 'An ISO path is required.'
iso=$(cygpath -a -u -- "$iso_input")
[[ -f $iso && ${iso,,} == *.iso ]] || fail "ISO file not found: $iso_input"
iso_windows=$(cygpath -a -w -- "$iso")
[[ $iso_windows =~ ^[a-zA-Z]: ]] || fail 'Use an ISO on a local Windows drive.'

default_output="${iso_windows:0:2}\AIOS-VMware"
output=$(prompt_path "Output folder [$default_output]: ") || fail 'Could not read the output folder.'
output_windows=$(cygpath -a -w -- "${output:-$default_output}")

distros=$(wsl.exe --list --quiet | tr -d '\000\r') ||
    fail 'Could not list WSL distributions. Run wsl --list --verbose in PowerShell.'
distro=$(printf '%s\n' "$distros" | awk 'tolower($0) ~ /^ubuntu($|[- ])/ && !found {print; found=1}')
[[ -n $distro ]] || fail 'Ubuntu WSL is required. Run wsl --install -d Ubuntu in PowerShell, then open Ubuntu once and retry.'
printf 'Using WSL distribution %s.\n' "$distro"

wsl=(wsl.exe --distribution "$distro" --exec)
if ! "${wsl[@]}" bash -c 'command -v xorriso >/dev/null && command -v openssl >/dev/null'; then
    printf 'Installing xorriso and openssl in %s (WSL).\n' "$distro"
    wsl_admin=(wsl.exe --distribution "$distro" --user root --exec)
    "${wsl_admin[@]}" apt-get update
    "${wsl_admin[@]}" apt-get install -y xorriso openssl
fi
if ! "${wsl[@]}" bash -c 'iso=$(wslpath -a -u "$1") && test -r "$iso"' bash "$iso_windows"; then
    fail "Ubuntu WSL cannot read $iso_windows. Check that its Windows drive is mounted in $distro."
fi

repo=https://github.com/Ammar-M-Eid/Data_Collection_AIOS.git
cache=$(cygpath -a -u -- "${LOCALAPPDATA:?Windows LocalAppData is required}")
checkout="$cache/AIOS/collector"
checkout_windows=$(cygpath -a -w -- "$checkout")
if [[ -d $checkout/.git ]]; then
    remote=$(git -C "$checkout_windows" remote get-url origin)
    [[ $remote == "$repo" ]] || fail "Unexpected Git remote at $checkout"
    git -C "$checkout_windows" pull --ff-only origin main
else
    mkdir -p -- "$(dirname "$checkout")"
    git clone --single-branch --branch main -- "$repo" "$checkout_windows"
fi

launcher=$(cygpath -a -w -- "$checkout/vmware/Run-AIOS-VM.ps1")
args=(-NoProfile -ExecutionPolicy Bypass -File "$launcher" -IsoPath "$iso_windows"
      -RunRoot "$output_windows" -WslDistribution "$distro")
if $smoke; then
    args+=(-SmokeTest)
elif ! $publish; then
    args+=(-LocalOnly)
fi

printf 'Starting VMware campaign. Run files will be saved under %s\n' "$output_windows"
if $publish; then
    printf 'GitHub upload will use existing credentials. GitHub will not prompt you to log in.\n'
fi
pwsh.exe "${args[@]}"
