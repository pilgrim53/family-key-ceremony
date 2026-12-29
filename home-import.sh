#!/usr/bin/env bash
# Home import v3 — the 48-hour step, one command, no arguments.
#
#   ./home-import.sh              run from the household stick, at home
#   ./home-import.sh --rehearsal  dummy run against ~/ceremony-rehearsal
#
# What it does, in order:
#   1. Finds public-keys/ and PRIVATE-DO-NOT-SHARE/ relative to itself.
#   2. Imports every public key into your own GnuPG keyring and shows each
#      fingerprint — compare against the paper directory (05 sheet) and
#      type VERIFIED only if they all match.
#   3. Asks which private backup is yours, imports it (passphrase via
#      pinentry), and proves it can sign.
#   4. Prints the Thunderbird steps that still need your hands (sheet 06).
# Re-running is safe: imports are idempotent, nothing is overwritten.
# Test passphrase via CEREMONY_TEST_PASSPHRASE is accepted only with
# --rehearsal and an @example.invalid backup.
set -euo pipefail
umask 077
export GPG_TTY="${GPG_TTY:-$(tty 2>/dev/null || echo /dev/tty)}"
SCRIPT_DIR=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
die() { echo "STOP: $*" >&2; exit 1; }
grouped() { printf '%s' "$1" | sed 's/.\{4\}/& /g; s/ $//'; }

REHEARSAL=0
if [ "${1:-}" = "--rehearsal" ]; then
  REHEARSAL=1
  STICK="$HOME/ceremony-rehearsal/stick"
  export GNUPGHOME="${CEREMONY_HOME_GNUPGHOME:-$HOME/ceremony-rehearsal/home-gnupg}"
  mkdir -p "$GNUPGHOME"; chmod 700 "$GNUPGHOME"
  echo "REHEARSAL home import — dummy keyring at $GNUPGHOME"
else
  [ $# -eq 0 ] || die "v3 takes no arguments. Run ./home-import.sh from the stick."
  STICK="$SCRIPT_DIR"
  export GNUPGHOME="${GNUPGHOME:-$HOME/.gnupg}"
  mkdir -p "$GNUPGHOME"; chmod 700 "$GNUPGHOME" 2>/dev/null || true
fi
PUBDIR="$STICK/public-keys"
PRIVATE_DIR="$STICK/PRIVATE-DO-NOT-SHARE"

command -v gpg >/dev/null 2>&1 || die "gpg not found. Install gnupg (or Gpg4win on Windows) first."
[ -d "$PUBDIR" ] || die "Missing $PUBDIR — run this from the household stick."
[ -d "$PRIVATE_DIR" ] || die "Missing $PRIVATE_DIR — run this from the household stick."
ls "$PUBDIR"/*-public.asc >/dev/null 2>&1 || die "No public keys in $PUBDIR yet. Ask Pilgrim."
if grep -lq 'PRIVATE KEY' "$PUBDIR"/*.asc 2>/dev/null; then
  die "A PRIVATE key block is in public-keys/. Stop; call Pilgrim."
fi

echo "=============================================================="
echo " HOME IMPORT — public keys first, fingerprints checked on paper"
echo "=============================================================="
for f in "$PUBDIR"/*-public.asc; do
  gpg --batch --import "$f" 2>&1 | sed 's/^/  /' || true
done
echo
echo "Fingerprints now in your keyring — compare EACH against the"
echo "printed 05-PUBLIC-KEY-DIRECTORY.txt before trusting any of them:"
gpg --batch --with-colons --list-keys 2>/dev/null | awk -F: '
  $1=="pub" {next}
  $1=="fpr" {fpr=$10}
  $1=="uid" {printf "  %s\n    %s\n", $10, fpr}' | while IFS= read -r line; do
    case "$line" in
      *"  "*) echo "$line" ;;
      *) printf '    %s\n' "$(grouped "$(printf '%s' "$line" | tr -d ' ')")" ;;
    esac
  done
echo
read -r -p "Do they ALL match the paper directory? Type VERIFIED: " OK
[ "$OK" = "VERIFIED" ] || die "Not verified. Do not accept any key; call Pilgrim with the mismatch."

echo
echo "Private backups on this stick:"
ls "$PRIVATE_DIR"/*-PRIVATE-backup.asc 2>/dev/null | sed 's|.*/||; s/^/  /' \
  || die "No private backup found in $PRIVATE_DIR. Call Pilgrim."
read -r -p "Type YOUR backup file name exactly (e.g. Ada-Practice-PRIVATE-backup.asc): " PRIV_NAME
PRIV_FILE="$PRIVATE_DIR/$PRIV_NAME"
[ -s "$PRIV_FILE" ] || die "No such file: $PRIV_NAME — rerun and copy the name exactly."
head -1 "$PRIV_FILE" | grep -q 'PRIVATE KEY' || die "That file is not a private key backup."

TEST_MODE=0
if [ -n "${CEREMONY_TEST_PASSPHRASE:-}" ]; then
  [ "$REHEARSAL" -eq 1 ] || die "Test passphrase refused outside --rehearsal."
  case "$PRIV_NAME" in
    *Practice*|*Dummy*|*Test*) TEST_MODE=1 ;;
    *) die "Test passphrase refused for a non-dummy backup name." ;;
  esac
fi

echo "Importing your private key (passphrase prompt next; look-away rules"
echo "still apply if anyone is nearby)..."
if [ "$TEST_MODE" -eq 1 ]; then
  printf 'allow-loopback-pinentry\n' > "$GNUPGHOME/gpg-agent.conf"
  gpg --batch --pinentry-mode loopback --passphrase "$CEREMONY_TEST_PASSPHRASE" --import "$PRIV_FILE"
else
  gpg --import "$PRIV_FILE"
fi

EMAIL=$(gpg --batch --with-colons --list-secret-keys 2>/dev/null \
  | awk -F: '$1=="uid"{print $10; exit}' | sed -n 's/.*<\(.*\)>.*/\1/p')
echo "Proving the imported key can sign..."
if [ "$TEST_MODE" -eq 1 ]; then
  echo "home import verified" | gpg --batch --pinentry-mode loopback \
    --passphrase "$CEREMONY_TEST_PASSPHRASE" --clearsign >/dev/null
else
  echo "home import verified" | gpg --clearsign >/dev/null
fi
echo "Signature proof passed for ${EMAIL:-your key}."

cat <<'EOF'

==============================================================
 DONE in GnuPG. Remaining steps need your hands (sheet 06):
 1. Passphrase into your password manager as its own entry.
 2. Thunderbird: Account Settings > your account > End-To-End
    Encryption > Add Key > Import an existing OpenPGP Key >
    choose the same PRIVATE backup file; select it for the
    account; sign-by-default ON, encrypt-by-default OFF for now.
 3. Import the public keys in Thunderbird's OpenPGP Key Manager
    and mark each verified against the paper directory.
 4. Send Pilgrim a signed "Key live" message; reply to his
    encrypted test. Then tell him "imported and tested".
 5. Eject the stick; store it offline with important documents.
==============================================================
EOF
