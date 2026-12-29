#!/usr/bin/env bash
# Family key ceremony v3 — one person per run, ONE command, no arguments.
#
#   ./key-ceremony.sh              the ceremony (run it from the stick)
#   ./key-ceremony.sh --rehearsal  dummy run in ~/ceremony-rehearsal
#   ./key-ceremony.sh --self-test  dummy key in RAM, nothing kept
#
# The script finds its own folders relative to itself:
#   <stick>/public-keys/          public keys + fingerprints.tsv + directory
#   <stick>/PRIVATE-DO-NOT-SHARE/ this household's private backups
# It refuses to run if those folders are missing. If Pilgrim's central
# folder ~/family-public-keys exists, public keys sync both ways with it
# automatically — no manual copying, ever.
#
# Creates an OpenPGP key pair in RAM (/dev/shm), exports the PUBLIC key to
# the stick (and central folder), the passphrase-protected PRIVATE backup +
# revocation certificate to PRIVATE-DO-NOT-SHARE, proves everything, copies
# ALL public keys collected so far onto the stick, prints a receipt, then
# wipes RAM. The passphrase is entered only via pinentry; this script never
# sees, logs, or stores it. (Sole exception: --rehearsal with an
# @example.invalid email may take CEREMONY_TEST_PASSPHRASE for automated
# dummy tests. It is refused for any real-looking email.)
set -euo pipefail
umask 077
export GPG_TTY="${GPG_TTY:-$(tty 2>/dev/null || echo /dev/tty)}"

SCRIPT_DIR=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
TMPHOMES=()
cleanup() {
  local h
  for h in "${TMPHOMES[@]:-}"; do
    [ -n "$h" ] || continue
    GNUPGHOME="$h" gpgconf --kill agent >/dev/null 2>&1 || true
    rm -rf "$h"
  done
}
trap cleanup EXIT INT TERM

die() { echo "STOP: $*" >&2; exit 1; }

new_ram_home() {
  RAM_HOME=$(mktemp -d /dev/shm/keyceremony.XXXXXX)
  chmod 700 "$RAM_HOME"
  TMPHOMES+=("$RAM_HOME")
}

configure_agent() {
  {
    printf 'pinentry-timeout 300\n'
    printf 'default-cache-ttl 900\n'
    printf 'max-cache-ttl 3600\n'
    if [ "${TEST_MODE:-0}" -eq 1 ]; then
      printf 'allow-loopback-pinentry\n'
    elif command -v pinentry-curses >/dev/null 2>&1; then
      printf 'pinentry-program %s\n' "$(command -v pinentry-curses)"
    fi
  } > "$1/gpg-agent.conf"
  chmod 600 "$1/gpg-agent.conf"
}

# gpg wrapper: loopback passphrase only in dummy test mode.
GPG() {
  if [ "${TEST_MODE:-0}" -eq 1 ]; then
    gpg --batch --pinentry-mode loopback --passphrase "$CEREMONY_TEST_PASSPHRASE" "$@"
  else
    gpg "$@"
  fi
}

grouped() { printf '%s' "$1" | sed 's/.\{4\}/& /g; s/ $//'; }

# Fingerprint of the first key in an armored public key file, via throwaway RAM home.
fpr_of_pubfile() {
  # Called in command substitution, so it must clean up after itself:
  # TMPHOMES registration would be lost in the subshell.
  local h fpr
  h=$(mktemp -d /dev/shm/keyceremony.XXXXXX); chmod 700 "$h"
  GNUPGHOME="$h" gpg --batch --import "$1" >/dev/null 2>&1 || { rm -rf "$h"; return 1; }
  fpr=$(GNUPGHOME="$h" gpg --batch --with-colons --list-keys 2>/dev/null \
    | awk -F: '$1=="fpr"{print $10; exit}')
  GNUPGHOME="$h" gpgconf --kill agent >/dev/null 2>&1 || true
  rm -rf "$h"
  printf '%s' "$fpr"
}

# ---------------------------------------------------------------- self-test
if [ "${1:-}" = "--self-test" ]; then
  echo "SELF-TEST: dummy key in RAM, nothing kept."
  new_ram_home; H=$RAM_HOME; export GNUPGHOME="$H"
  printf 'allow-loopback-pinentry\n' > "$H/gpg-agent.conf"
  PW='dummy self test passphrase'
  gpg --batch --pinentry-mode loopback --passphrase "$PW" \
      --quick-generate-key 'Dummy Test <dummy@example.invalid>' ed25519 sign 2y
  FPR=$(gpg --with-colons --list-keys dummy@example.invalid | awk -F: '$1=="fpr"{print $10; exit}')
  gpg --batch --pinentry-mode loopback --passphrase "$PW" \
      --quick-add-key "$FPR" cv25519 encr 2y
  gpg --armor --export dummy@example.invalid > "$H/pub.asc"
  gpg --batch --pinentry-mode loopback --passphrase "$PW" \
      --armor --export-secret-keys dummy@example.invalid > "$H/priv.asc"
  echo "test" | gpg --batch --trust-model always --pinentry-mode loopback \
      --passphrase "$PW" --encrypt --sign -r dummy@example.invalid > "$H/msg.gpg"
  gpg --batch --pinentry-mode loopback --passphrase "$PW" --decrypt "$H/msg.gpg"
  echo "SELF-TEST PASS — fingerprint was $FPR (dummy, now wiped)"
  exit 0
fi

# ------------------------------------------------------------------- layout
REHEARSAL=0
if [ "${1:-}" = "--rehearsal" ]; then
  REHEARSAL=1
  STICK="$HOME/ceremony-rehearsal/stick"
  CENTRAL="$HOME/ceremony-rehearsal/central"
  mkdir -p "$STICK/public-keys" "$STICK/PRIVATE-DO-NOT-SHARE" "$CENTRAL"
  # Seed rehearsal stick with the package sheets so distribution is realistic.
  for f in "$SCRIPT_DIR"/*.txt "$SCRIPT_DIR"/home-import.sh; do
    [ -e "$f" ] && cp -n "$f" "$STICK/" 2>/dev/null || true
  done
  echo "REHEARSAL MODE — throwaway dummy. Suggested answers:"
  echo "  Household: Household 9   Name: Ada Practice"
  echo "  Email: ada@example.invalid (typed twice)"
  echo "  Then: READY, CREATE, fingerprint last 8, YES, Enter."
  echo "Files land in ~/ceremony-rehearsal/; deletion offered at the end."
  echo
else
  [ $# -eq 0 ] || die "v3 takes no arguments. Run ./key-ceremony.sh from the stick (or --rehearsal / --self-test)."
  STICK="$SCRIPT_DIR"
  CENTRAL="${CEREMONY_CENTRAL_DIR:-$HOME/family-public-keys}"
fi
PUBDIR="$STICK/public-keys"
PRIVATE_DIR="$STICK/PRIVATE-DO-NOT-SHARE"
DIR_TSV="$PUBDIR/fingerprints.tsv"

# --------------------------------------------------------------- pre-flight
# Everything checkable is checked BEFORE the first prompt.
echo "Pre-flight checks..."
command -v gpg >/dev/null 2>&1 || die "gpg not found. Install gnupg first; nothing created."
[ -d "$PUBDIR" ] || die "Missing $PUBDIR — run the script from the ceremony stick/package folder."
[ -d "$PRIVATE_DIR" ] || die "Missing $PRIVATE_DIR — run the script from the ceremony stick/package folder."
[ -w "$PUBDIR" ] || die "public-keys/ is not writable (stick mounted read-only?)."
[ -w "$PRIVATE_DIR" ] || die "PRIVATE-DO-NOT-SHARE/ is not writable (stick mounted read-only?)."
case "$(stat -f -c %T /dev/shm 2>/dev/null || echo unknown)" in
  tmpfs) : ;;
  *) die "/dev/shm is not tmpfs here. Stop and ask Pilgrim." ;;
esac
FREE_KB=$(df -k "$STICK" | awk 'NR==2{print $4}')
[ "${FREE_KB:-0}" -gt 10240 ] || die "Less than 10 MB free on the stick. Free space first."
YEAR=$(date +%Y)
[ "$YEAR" -ge 2026 ] && [ "$YEAR" -le 2035 ] || die "System clock looks wrong (year $YEAR). Fix the clock; key dates depend on it."
CENTRAL_OK=0
if [ -d "$CENTRAL" ] && [ -w "$CENTRAL" ]; then CENTRAL_OK=1; fi
echo "  gpg present, stick folders present and writable, RAM is tmpfs,"
echo "  ${FREE_KB} KB free, clock year $YEAR."
if [ "$CENTRAL_OK" -eq 1 ]; then
  echo "  Central folder found: $CENTRAL (public keys will sync both ways)"
else
  echo "  No central folder at $CENTRAL — stick-only mode (fine; sync later)."
fi

# Sync predecessors central -> stick before we start, so this household
# leaves with every public key collected so far. Never overwrite differing
# files silently: identical or absent only.
sync_public() { # $1=from dir $2=to dir
  local f base
  [ -d "$1" ] || return 0
  for f in "$1"/*-public.asc "$1"/fingerprints.tsv "$1"/05-PUBLIC-KEY-DIRECTORY.txt; do
    [ -e "$f" ] || continue
    base=$(basename "$f")
    if [ ! -e "$2/$base" ]; then
      cp "$f" "$2/$base"
    elif ! cmp -s "$f" "$2/$base"; then
      if [ "$base" = "fingerprints.tsv" ]; then
        # Registry grows by appends; keep the longer (more rows) copy.
        if [ "$(wc -l < "$f")" -gt "$(wc -l < "$2/$base")" ]; then cp "$f" "$2/$base"; fi
      else
        echo "  WARNING: $base differs between folders; left both untouched. Ask Pilgrim."
      fi
    fi
  done
}
if [ "$CENTRAL_OK" -eq 1 ]; then sync_public "$CENTRAL" "$PUBDIR"; fi

echo "=============================================================="
echo " FAMILY KEY CEREMONY v3 — one person, own hands, own passphrase"
echo " Public keys  -> $PUBDIR"
echo " Private backup -> $PRIVATE_DIR"
echo "=============================================================="
read -r -p "Household (e.g. Household 2): " HOUSEHOLD
read -r -p "Your full name: " NAME
read -r -p "Your email address (exact, family mail): " EMAIL
read -r -p "Type that email again to catch typos: " EMAIL2
[ -n "$NAME" ] && [ -n "$EMAIL" ] || die "Name and email are required. Nothing created."
[ "$EMAIL" = "$EMAIL2" ] || die "Emails do not match. Nothing created; rerun."
case "$EMAIL" in *@*.*) : ;; *) die "That email does not look complete. Nothing created; rerun." ;; esac

# Dummy test mode gate: rehearsal + example.invalid + env passphrase only.
TEST_MODE=0
if [ -n "${CEREMONY_TEST_PASSPHRASE:-}" ]; then
  if [ "$REHEARSAL" -eq 1 ]; then
    case "$EMAIL" in
      *@example.invalid) TEST_MODE=1 ;;
      *) die "Test passphrase refused: rehearsal is for @example.invalid dummies only." ;;
    esac
  else
    die "Test passphrase refused outside --rehearsal. Real passphrases go through pinentry only."
  fi
fi

SLUG=$(printf '%s' "$NAME" | tr ' ' '-' | tr -cd 'A-Za-z0-9-')
[ -n "$SLUG" ] || die "Name produced an empty file slug. Nothing created."
PUB_FILE="$PUBDIR/$SLUG-public.asc"
PRIV_FILE="$PRIVATE_DIR/$SLUG-PRIVATE-backup.asc"
REV_FILE="$PRIVATE_DIR/$SLUG-revocation.asc"

# ------------------------------------------- duplicate guard + idempotency
EXISTING=""
if [ -f "$DIR_TSV" ]; then
  EXISTING=$(awk -F'\t' -v e="$EMAIL" 'NR>1 && $4==e {print $5; exit}' "$DIR_TSV")
fi
if [ -n "$EXISTING" ]; then
  # Already registered. If all files are present and verify, this is a
  # re-run: re-sync distribution, re-print receipt, create nothing.
  if [ -s "$PUB_FILE" ] && [ -s "$PRIV_FILE" ] && [ -s "$REV_FILE" ]; then
    STICK_FPR=$(fpr_of_pubfile "$PUB_FILE")
    [ "$STICK_FPR" = "$EXISTING" ] || die "Registered fingerprint does not match $PUB_FILE. Stop; ask Pilgrim."
    if [ "$CENTRAL_OK" -eq 1 ]; then sync_public "$PUBDIR" "$CENTRAL"; sync_public "$CENTRAL" "$PUBDIR"; fi
    sync
    echo
    echo "=============================================================="
    echo " ALREADY DONE — no new key created (idempotent re-run)."
    echo " $NAME <$EMAIL> is already registered:"
    echo "   $(grouped "$EXISTING")"
    echo " Public keys on this stick: $(ls "$PUBDIR"/*-public.asc 2>/dev/null | wc -l)"
    echo " Private backup verified present: $PRIV_FILE"
    echo "=============================================================="
    exit 0
  fi
  die "$EMAIL is already in fingerprints.tsv but key files are missing. Stop; ask Pilgrim before redoing (possible lost stick = revoke + redo)."
fi
for f in "$PUB_FILE" "$PRIV_FILE" "$REV_FILE"; do
  [ ! -e "$f" ] || die "File already exists but email is not registered: $f — refusing to overwrite. Ask Pilgrim."
done

read -r -p "Passphrase invented (5-7 random words, not written in a phone)? Type READY: " READY
[ "$READY" = "READY" ] || { echo "Paused. Invent the passphrase first, then rerun."; exit 0; }

echo
echo "  Name:      $NAME"
echo "  Email:     $EMAIL"
echo "  Household: $HOUSEHOLD"
echo "Read the email character by character. A typo here haunts us."
read -r -p "Type CREATE to generate your key, anything else to abort: " CONFIRM
[ "$CONFIRM" = "CREATE" ] || { echo "Aborted. Nothing created."; exit 0; }

echo
echo "Everyone else: look away now. Owner: enter your passphrase twice"
echo "when prompted (5-7 random words, yours alone, never shared)."
echo "You have five minutes at the prompt. If it does not appear, maximise"
echo "this terminal window first — pinentry-curses needs the room."
new_ram_home; H=$RAM_HOME; export GNUPGHOME="$H"; configure_agent "$H"
GPG --quick-generate-key "$NAME <$EMAIL>" ed25519 sign 2y
FPR=$(gpg --with-colons --list-keys "$EMAIL" | awk -F: '$1=="fpr"{print $10; exit}')
[ -n "$FPR" ] || die "Key generation failed."
GPG --quick-add-key "$FPR" cv25519 encr 2y

# ------------------------------------------------------------------ exports
gpg --armor --export "$EMAIL" > "$PUB_FILE"
GPG --armor --export-secret-keys "$EMAIL" > "$PRIV_FILE"
cp "$H/openpgp-revocs.d/$FPR.rev" "$REV_FILE"
chmod 600 "$PRIV_FILE" "$REV_FILE" 2>/dev/null || true
head -1 "$PUB_FILE"  | grep -q 'PUBLIC KEY'  || die "Public export looks wrong."
head -1 "$PRIV_FILE" | grep -q 'PRIVATE KEY' || die "Private export looks wrong."
[ -s "$PRIV_FILE" ] && [ -s "$REV_FILE" ] || die "Private backup or revocation is empty."

# -------------------------------------------------------------------- proof
echo
echo "Proving the key works: encrypt + sign a test, then decrypt it..."
echo "Family key ceremony test for $NAME" \
  | GPG --trust-model always --encrypt --sign -r "$EMAIL" > "$H/msg.gpg"
GPG --decrypt "$H/msg.gpg"

echo "Proving the USB backup works: import it into a fresh RAM folder and sign..."
new_ram_home; H2=$RAM_HOME; configure_agent "$H2"
GNUPGHOME="$H2" gpg --batch --import "$PRIV_FILE"
echo "backup verified" | GNUPGHOME="$H2" GPG --clearsign > "$H2/signed.txt"
echo "Backup verified."

# ------------------------------------------------- registry + distribution
[ -f "$DIR_TSV" ] || printf 'date\thousehold\tname\temail\tfingerprint\tpublic_file\n' > "$DIR_TSV"
printf '%s\t%s\t%s\t%s\t%s\t%s\n' "$(date +%F)" "$HOUSEHOLD" "$NAME" "$EMAIL" "$FPR" "$(basename "$PUB_FILE")" >> "$DIR_TSV"
# Directory sheet travels with the keys.
if [ -f "$STICK/05-PUBLIC-KEY-DIRECTORY.txt" ]; then
  cp "$STICK/05-PUBLIC-KEY-DIRECTORY.txt" "$PUBDIR/05-PUBLIC-KEY-DIRECTORY.txt"
fi
if [ "$CENTRAL_OK" -eq 1 ]; then
  sync_public "$PUBDIR" "$CENTRAL"
  sync_public "$CENTRAL" "$PUBDIR"
fi
sync

# ------------------------------------------------------------- verification
echo "Verifying what landed on the stick..."
STICK_FPR=$(fpr_of_pubfile "$PUB_FILE")
[ "$STICK_FPR" = "$FPR" ] || die "Stick public key fingerprint mismatch. Do not initial anything; ask Pilgrim."
case "$PRIV_FILE" in
  "$PRIVATE_DIR"/*) : ;;
  *) die "Private backup is not inside PRIVATE-DO-NOT-SHARE. Stop." ;;
esac
if grep -lq 'PRIVATE KEY' "$PUBDIR"/*.asc 2>/dev/null; then
  die "A PRIVATE key block was found in public-keys/. Stop; ask Pilgrim."
fi
PUB_COUNT=$(ls "$PUBDIR"/*-public.asc 2>/dev/null | wc -l)
echo "  Stick public key re-imports and fingerprint matches."
echo "  Private backup present, non-empty, and only in PRIVATE-DO-NOT-SHARE."
echo "  Public keys now on this stick: $PUB_COUNT"

# ------------------------------------------------------------------ receipt
echo
echo "=============================================================="
echo " RECEIPT — $NAME <$EMAIL> ($HOUSEHOLD)"
echo " Fingerprint (read aloud, compare with the paper directory):"
echo "   $(grouped "$FPR")"
echo " Public key:      $PUB_FILE"
echo " Private backup:  $PRIV_FILE"
echo " Revocation:      $REV_FILE"
echo " Registry:        $DIR_TSV"
[ "$CENTRAL_OK" -eq 1 ] && echo " Central sync:    $CENTRAL"
echo " Home import:     run ./home-import.sh from this stick within 48h"
echo " Pilgrim holds NO private key and NO passphrase."
echo "=============================================================="
read -r -p "Type the LAST 8 characters of the fingerprint above: " LAST8
LAST8_UP=$(printf '%s' "$LAST8" | tr '[:lower:]' '[:upper:]' | tr -d ' ')
[ "$LAST8_UP" = "${FPR: -8}" ] || echo "WARNING: last 8 do not match — compare again before initialling."
read -r -p "Will you import at home within 48 hours and store the passphrase in your password manager? Type YES: " HOME48
[ "$HOME48" = "YES" ] || echo "Noted — Pilgrim will chase kindly, once."
read -r -p "Owner: stick in your hand and fingerprint initialled? Press Enter to wipe RAM: " _
echo "Wiping RAM folders and closing. Next person: fresh terminal."
if [ "$REHEARSAL" -eq 1 ] && [ "$TEST_MODE" -eq 0 ]; then
  echo "Rehearsal files: $STICK and $CENTRAL"
  read -r -p "Delete the whole ~/ceremony-rehearsal dummy folder now? Type DELETE: " DEL
  if [ "$DEL" = "DELETE" ]; then rm -rf "$HOME/ceremony-rehearsal"; echo "Rehearsal deleted."; fi
fi
# cleanup trap does the wipe
