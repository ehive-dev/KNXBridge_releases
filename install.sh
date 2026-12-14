#!/usr/bin/env bash
set -euo pipefail
umask 022

# BEGIN eHive APT index recovery
# Standalone installer. Only repair confirmed, damaged local APT indexes.
ehive_refresh_indexes() {
  command -v python3 >/dev/null || { echo "APT-Reparatur benötigt Python 3." >&2; return 1; }
  python3 -I -S - <<'PY_APT_INDEX' >&2
import fcntl, lzma, os, subprocess, sys, tempfile
from pathlib import Path

lists = Path("/var/lib/apt/lists")
def stop(message):
    sys.exit("APT-Reparatur abgebrochen: " + message)

def lock_lists():
    # APT uses POSIX record locks. Never delete or replace its lock file.
    fd = os.open(lists / "lock", os.O_RDWR | os.O_NOFOLLOW)
    try:
        fcntl.lockf(fd, fcntl.LOCK_EX | fcntl.LOCK_NB)
    except BlockingIOError:
        stop("Paketlisten sind gesperrt.")
    return os.fdopen(fd, "r+")

def corrupt(path):
    try:
        with lzma.open(path) as stream:
            while stream.read(256 * 1024):
                pass
    except (EOFError, lzma.LZMAError):
        return True
    return False

def repair():
    config = subprocess.check_output(["apt-config", "shell", "L", "Dir::State::lists/d"], text=True)
    if config.strip() not in ("L='%s/'" % lists, "L='%s'" % lists) or lists.resolve() != lists:
        stop("abweichendes APT-Verzeichnis.")
    with lock_lists():
        fs = os.statvfs(lists)
        if fs.f_flag & os.ST_RDONLY or fs.f_favail == 0:
            stop("Dateisystem schreibgeschützt oder keine freien Inodes.")
        if fs.f_bavail * fs.f_frsize < 64 * 1024**2:
            stop("weniger als 64 MiB frei.")
        dev = lists.stat().st_dev
        disk = Path("/sys/dev/block/%s:%s" % (os.major(dev), os.minor(dev))).resolve()
        errors = Path("/sys/fs/ext4") / disk.name / "errors_count"
        if errors.exists() and errors.read_text().strip() != "0":
            stop("ext4 meldet Dateisystemfehler.")
        bad = [p for p in lists.iterdir() if p.suffix in (".xz", ".lzma")
               and not p.is_symlink() and p.is_file() and corrupt(p)]
        if not bad:
            stop("keine defekte XZ/LZMA-Paketliste gefunden.")
        backup = Path(tempfile.mkdtemp(prefix="ehive-lists-", dir=lists.parent))
        print("Sichere defekte APT-Listen in", backup, flush=True)
        try:
            for p in bad:
                p.rename(backup / p.name)
        except OSError:
            for old in backup.iterdir():
                old.rename(lists / old.name)
            backup.rmdir()
            raise
    # Release the POSIX lock before APT downloads and verifies new indexes.
    try:
        subprocess.run(["apt-get", "--error-on=any", "update"], check=True, stdin=subprocess.DEVNULL)
    finally:
        with lock_lists():
            complete = True
            for old in backup.iterdir():
                new = lists / old.name
                if not os.path.lexists(new):
                    old.rename(new)
                    complete = False
                elif new.is_file() and not new.is_symlink() and not corrupt(new):
                    old.unlink()
                else:
                    complete = False
            if not any(backup.iterdir()):
                backup.rmdir()
    if not complete:
        stop("Paketlisten konnten nicht vollständig ersetzt werden.")
    print("APT-Paketlisten erfolgreich erneuert und geprüft.")

try:
    repair()
except (OSError, subprocess.CalledProcessError) as error:
    stop(str(error))
PY_APT_INDEX
}

ehive_index_retry=0
ehive_apt_get() {
  local error_log rc
  if [[ " $* " == *" install "* && " $* " != *" --no-remove "* ]]; then set -- --no-remove "$@"; fi
  error_log=$(mktemp /tmp/ehive-apt.XXXXXXXX) || return 1
  # Keep stdout separate and show stderr live, including any dpkg prompts.
  if { apt-get "$@" 2>&1 >&3 | tee "$error_log" >&2; } 3>&1; then
    rc=0
  else
    rc=$?
  fi
  if (( rc == 100 && ehive_index_retry == 0 )) &&
     grep -Eq '^E: lzma_read:.*\((9|10)\)' "$error_log" &&
     ! grep -Eiq 'I/O error|Input/output error|Read-only file system|No space left|Eingabe-/Ausgabefehler|Kein Speicherplatz|schreibgeschützt' "$error_log"; then
    ehive_index_retry=1
    rm -f -- "$error_log"
    echo "APT-Lesefehler. Prüfe komprimierte Paketlisten ..." >&2
    ehive_refresh_indexes || return "$rc"
    # The strict refresh already completed an update. Retry other operations once.
    if [[ " $* " == *" update "* ]]; then return 0; fi
    apt-get "$@"
  else
    rm -f -- "$error_log"
    return "$rc"
  fi
}
# END eHive APT index recovery


# KNX Bridge Installer/Updater (eHive One / Debian arm64)
#
# Stable:
#   curl -fsSL https://raw.githubusercontent.com/ehive-dev/KNXBridge_releases/main/install.sh | sudo bash
# Bestimmte Version:
#   curl -fsSL https://raw.githubusercontent.com/ehive-dev/KNXBridge_releases/main/install.sh | sudo bash -s -- --tag v0.1.1

APP_NAME="knx-bridge"
UNIT="knx-bridge.service"
REPO="${REPO:-ehive-dev/KNXBridge_releases}"
TAG="${TAG:-}"
ARCH_REQ="arm64"
APP_PORT="${KNX_BRIDGE_PORT:-3032}"

while [[ $# -gt 0 ]]; do
  case "$1" in
    --tag)
      [[ $# -ge 2 && -n "$2" ]] || { echo "--tag benötigt eine Version." >&2; exit 2; }
      TAG="$2"
      shift 2
      ;;
    --repo)
      [[ $# -ge 2 && -n "$2" ]] || { echo "--repo benötigt owner/repo." >&2; exit 2; }
      REPO="$2"
      shift 2
      ;;
    -h|--help)
      echo "Usage: sudo $0 [--tag vX.Y.Z] [--repo owner/repo]"
      exit 0
      ;;
    *)
      echo "Unbekannter Parameter: $1" >&2
      exit 2
      ;;
  esac
done

info(){ printf '\033[1;34m[i]\033[0m %s\n' "$*"; }
ok(){ printf '\033[1;32m[✓]\033[0m %s\n' "$*"; }
warn(){ printf '\033[1;33m[!]\033[0m %s\n' "$*"; }
fail(){ printf '\033[1;31m[✗]\033[0m %s\n' "$*" >&2; exit 1; }

[[ ${EUID:-$(id -u)} -eq 0 ]] || fail "Bitte als root ausführen (sudo)."
command -v apt-get >/dev/null || fail "apt-get wurde nicht gefunden."
command -v dpkg >/dev/null || fail "dpkg wurde nicht gefunden."
command -v dpkg-deb >/dev/null || fail "dpkg-deb wurde nicht gefunden."
command -v systemctl >/dev/null || fail "systemd wird benötigt."

missing=()
command -v curl >/dev/null || missing+=(curl)
command -v jq >/dev/null || missing+=(jq)
command -v node >/dev/null || missing+=(nodejs)
if (( ${#missing[@]} )); then
  info "Installiere benötigte Werkzeuge: ${missing[*]}"
  ehive_apt_get update
  ehive_apt_get install -y "${missing[@]}"
fi

node_major="$(node -p "Number(process.versions.node.split('.')[0])")"
(( node_major >= 18 )) || fail "KNX Bridge benötigt Node.js 18 oder neuer."

arch="$(dpkg --print-architecture)"
[[ "$arch" == "$ARCH_REQ" ]] || fail "KNX Bridge benötigt ${ARCH_REQ}; erkannt wurde ${arch}."

if [[ -n "$TAG" ]]; then
  api="https://api.github.com/repos/${REPO}/releases/tags/${TAG}"
else
  api="https://api.github.com/repos/${REPO}/releases/latest"
fi

info "Ermittle KNX-Bridge-Release aus ${REPO} ..."
release="$(curl -fsSL --retry 3 -H 'Accept: application/vnd.github+json' "$api")" \
  || fail "Das KNX-Bridge-Release konnte nicht geladen werden."
release_tag="$(printf '%s' "$release" | jq -r '.tag_name // empty')"
url="$(printf '%s' "$release" | jq -r --arg arch "$arch" '
  [.assets[]? | select(.name | test("^knx-bridge_[0-9].*_" + $arch + "\\.deb$"))]
  | .[0].browser_download_url // empty
')"
[[ -n "$release_tag" ]] || fail "Die Release-Antwort enthält keine Version."
[[ -n "$url" ]] || fail "Kein KNX-Bridge-Paket für ${arch} in ${release_tag} gefunden."

tmp_dir="$(mktemp -d -t knx-bridge-install.XXXXX)"
trap 'rm -rf "$tmp_dir"' EXIT
deb_file="${tmp_dir}/knx-bridge.deb"

info "Lade KNX Bridge ${release_tag} ..."
curl -fL --retry 3 --retry-delay 1 -o "$deb_file" "$url"
[[ "$(dpkg-deb -f "$deb_file" Package)" == "$APP_NAME" ]] || fail "Ungültiger Paketname im Release."
[[ "$(dpkg-deb -f "$deb_file" Architecture)" == "$arch" ]] || fail "Falsche Paketarchitektur im Release."

info "Installiere KNX Bridge ..."
if ! dpkg -i "$deb_file"; then
  warn "Paketabhängigkeiten werden repariert."
  ehive_apt_get -f install -y
  dpkg -i "$deb_file"
fi

systemctl enable --now "$UNIT"
for _ in {1..30}; do
  if curl -fsS "http://127.0.0.1:${APP_PORT}/healthz" >/dev/null; then
    installed="$(dpkg-query -W -f='${Version}' "$APP_NAME")"
    ok "KNX Bridge ${installed} läuft auf Port ${APP_PORT}."
    exit 0
  fi
  sleep 1
done

systemctl status "$UNIT" --no-pager >&2 || true
fail "KNX Bridge wurde installiert, der Health-Check ist jedoch fehlgeschlagen."
