#!/usr/bin/env bash
# =============================================================================
# build-appliance-iso.sh — bake a ready-to-use unattended kickstart into a
#                          golden Veeam appliance ISO
# =============================================================================
# Produces ONE golden ISO for large-scale deployment (shared creds across all
# appliances provisioned from it). Supports five roles:
#   --role proxy           -> generic backup proxy          (VIA ISO)
#   --role storage-proxy   -> proxy, direct storage prep    (VIA ISO; iSCSI/NVMe-TCP)
#   --role hardened-repo   -> Veeam Hardened Repository      (VIA ISO)
#   --role vsa             -> Veeam Backup & Replication     (VSA ISO, vbr-ks.cfg)
#   --role vbem            -> Enterprise Manager             (VSA ISO, vbem-ks.cfg)
# ('vmware-proxy' is accepted as a deprecated alias for 'storage-proxy'.)
#
# Pass the matching SOURCE ISO: the Veeam Infrastructure Appliance / JEOS ISO for
# proxy/storage-proxy/hardened-repo, or the Veeam Software Appliance ISO for vsa/vbem.
#
# TWO VIA BUILD MODELS, auto-detected from the ISO's structure (not its version):
#   * legacy  (pre-13.1): each VIA role ships its own kickstart (proxy/vmware-proxy/
#     hardened-repo-ks.cfg), selected by a role-named grub submenu.
#   * consolidated (13.1+): ONE JEOS install (proxy-ks.cfg); the role is chosen at
#     FIRST BOOT via applianceRole.* in vbr_init.cfg, and grub is disk-topology
#     (Standard multi-disk / Single-disk) — so --disk-layout is REQUIRED there.
# ANSWER-FILE FORMAT, auto-detected from the stock kickstart:
#   * ini  (13.0/13.1): the unattended block's /etc/veeam/vbr_init.cfg + the kit's
#     own veeam-init.service, inserted as-is.
#   * json (13.2+): the stock kickstart installs veeam-apply-init-config; the block's
#     vbr_init.cfg values are translated to /opt/veeam/hostmanager/veeamhostmanager-init.cfg
#     (JSON) and the stock veeam-init-config.service applies it.
# VSA (vsa/vbem) is unchanged across both and never branches on model.
#
# VERSION-AGNOSTIC BY DESIGN. Nothing build-specific is shipped. At build time
# this script, for the chosen role:
#   1. EXTRACTS the role's stock kickstart FROM the source ISO (so it always
#      matches that ISO's build — package list, disk layout, BUILD_ID, etc.),
#   2. INSERTS the unattended block (unattended-block.tmpl) at the end of the
#      stock chroot %post, just before its "# post end" marker,
#   3. optionally rewrites the stock %pre hostname prefix (--hostname-prefix),
#   4. DERIVES + patches grub.cfg from the same ISO (default entry + timeout=10 +
#      inst.assumeyes) into BOTH /EFI/BOOT/grub.cfg and the copy inside
#      images/efiboot.img (the one UEFI firmware actually reads),
#   5. repacks the ISO with the derived kickstart + patched grub.
#
# If the stock layout it depends on isn't found (the "# post end" anchor or the
# hostname line), it FAILS LOUD rather than emitting a broken ISO — that signals
# the stock kickstart changed (e.g. a new major build) and the injector needs a
# look. The kit ships NO pinned kickstart (a stale one on a different build would
# re-introduce a version mismatch); baseline-stock/ keeps pristine extracts only
# for diffing.
#
# REQUIREMENTS: run on Linux. macOS can't repack this hybrid ISO.
#   - xorriso, python3
#   - To patch efiboot.img: run as root/sudo (loop-mount, no extra package) OR
#     install mtools. Recommended: run the build with sudo and skip mtools.
# =============================================================================
set -euo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
KIT_VERSION="$(tr -d '[:space:]' < "$HERE/VERSION" 2>/dev/null || true)"; KIT_VERSION="${KIT_VERSION:-unknown}"

# Veeam-style logging helpers (this is a "worker", so it uses the agent format).
# If the lib is missing, fall back to no-op shims so the build still runs.
if [ -f "$HERE/kslog.sh" ]; then
  # shellcheck source=kslog.sh
  . "$HERE/kslog.sh"
else
  alog(){ :; }; kslog_runid(){ printf 'no-runid'; }; kslog_scrub(){ cat; }
  kslog_agent_banner(){ :; }; KSLOG_MASK='****************'
fi

# Logging + cleanup state (kept trap-safe; real values set further down).
NO_LOG=""; LOG_OVERRIDE=""; LOG_FILE=""; TEE_PID=""; RUN_ID=""
WORK=""; EBMNT=""; SUDO=""

die() { alog error "$*" >&2; exit 1; }

# ---- arguments --------------------------------------------------------------
ROLE="proxy"
DISK_LAYOUT=""                             # standard|single — REQUIRED for consolidated (13.1+) VIA; N/A otherwise
BLOCK_FILE="$HERE/unattended-block.tmpl"   # the (filled) unattended block to insert
HOST_PREFIX=""                             # empty => keep the stock per-role hostname prefix
EMIT_KS=""                                 # optional path to also write the derived ks (SENSITIVE)
CUSTOM_POST=""                             # optional customer %post snippet to append (additive)
ARGS=()
NEXT=""
for a in "$@"; do
  if [ -n "$NEXT" ]; then
    case "$NEXT" in
      role)   ROLE="$a" ;;
      disk)   DISK_LAYOUT="$a" ;;
      block)  BLOCK_FILE="$a" ;;
      prefix) HOST_PREFIX="$a" ;;
      emit)   EMIT_KS="$a" ;;
      cpost)  CUSTOM_POST="$a" ;;
      logf)   LOG_OVERRIDE="$a" ;;
    esac
    NEXT=""; continue
  fi
  case "$a" in
    --role)              NEXT=role ;;
    --role=*)            ROLE="${a#*=}" ;;
    --disk-layout)       NEXT=disk ;;
    --disk-layout=*)     DISK_LAYOUT="${a#*=}" ;;
    --block)             NEXT=block ;;
    --block=*)           BLOCK_FILE="${a#*=}" ;;
    --hostname-prefix)   NEXT=prefix ;;
    --hostname-prefix=*) HOST_PREFIX="${a#*=}" ;;
    --emit-ks)           NEXT=emit ;;
    --emit-ks=*)         EMIT_KS="${a#*=}" ;;
    --custom-post)       NEXT=cpost ;;
    --custom-post=*)     CUSTOM_POST="${a#*=}" ;;
    --no-log)            NO_LOG=1 ;;
    --log)               NEXT=logf ;;
    --log=*)             LOG_OVERRIDE="${a#*=}" ;;
    *) ARGS+=("$a") ;;
  esac
done
SRC_ISO="${ARGS[0]:-}"
OUT_ISO="${ARGS[1]:-}"

# ---- role: normalize + determine family -------------------------------------
# 'vmware-proxy' was the pre-13.1 name for the storage-prepped proxy; accept it as
# a deprecated alias for 'storage-proxy' (same appliance role — iSCSI/NVMe-TCP prep).
DEPRECATED_ROLE=""
if [ "$ROLE" = "vmware-proxy" ]; then DEPRECATED_ROLE="vmware-proxy"; ROLE="storage-proxy"; fi
case "$ROLE" in
  proxy|storage-proxy|hardened-repo) ROLE_FAMILY="via" ;;
  vsa|vbem)                          ROLE_FAMILY="vsa" ;;
  *) die "unknown --role '$ROLE' (use: proxy | storage-proxy | hardened-repo | vsa | vbem)" ;;
esac

USAGE="usage: $0 [--role proxy|storage-proxy|hardened-repo|vsa|vbem] [--disk-layout standard|single] [--hostname-prefix P] [--block FILE] [--custom-post FILE] [--emit-ks FILE] [--log FILE|--no-log] <source-iso> [output-iso]"
[[ -n "$SRC_ISO" ]] || die "$USAGE"
[[ -f "$SRC_ISO" ]] || die "source ISO not found: $SRC_ISO"
[[ -f "$BLOCK_FILE" ]] || die "unattended block template not found: $BLOCK_FILE"
[[ -z "$CUSTOM_POST" || -f "$CUSTOM_POST" ]] || die "custom %post file not found: $CUSTOM_POST"
if [ -n "$DISK_LAYOUT" ] && [ "$DISK_LAYOUT" != "standard" ] && [ "$DISK_LAYOUT" != "single" ]; then
  die "--disk-layout must be 'standard' or 'single' (got '$DISK_LAYOUT')"
fi

command -v xorriso >/dev/null || die "xorriso not installed (dnf/apt install xorriso)"
command -v python3 >/dev/null || die "python3 not installed"
if ! { [ "$(id -u)" -eq 0 ] || command -v sudo >/dev/null || command -v mcopy >/dev/null; }; then
  die "to patch efiboot.img, run this as root (loop-mount), or install mtools (dnf/apt install mtools)"
fi

# ---- cleanup/logging state, workdir (created early so detection can probe) --
# This worker prints NO secrets — passwords/keys/token live only in the block file
# and (in make-golden) the secrets summary, neither of which this script echoes —
# so capturing all of its output here is safe. When invoked by make-golden, it
# reuses the orchestrator's run id + log dir (KSLOG_RUN_ID / KSLOG_DIR) so the job
# and agent logs land together; standalone, it makes its own.
on_exit() {
  local rc=$?
  if [ "$rc" -eq 0 ]; then alog result "BUILD RESULT: SUCCESS"
  else                     alog error  "BUILD RESULT: FAILURE (exit $rc)"; fi
  if [ -n "${EBMNT:-}" ] && mountpoint -q "$EBMNT" 2>/dev/null; then ${SUDO:-} umount "$EBMNT" || true; fi
  [ -n "${WORK:-}" ] && rm -rf "$WORK"
  if [ -n "${TEE_PID:-}" ]; then exec >&- 2>&- || true; wait "$TEE_PID" 2>/dev/null || true; fi
}
trap on_exit EXIT
if [ "$(id -u)" -eq 0 ]; then SUDO=""; else SUDO="sudo"; fi
WORK="$(mktemp -d)"

if [ -z "$NO_LOG" ]; then
  RUN_ID="$(kslog_runid "$ROLE")"
  LOG_DIR="${KSLOG_DIR:-$HERE/logs/$RUN_ID}"
  mkdir -p "$LOG_DIR" || die "could not create log dir: $LOG_DIR"
  LOG_FILE="${LOG_OVERRIDE:-$LOG_DIR/Agent.build-appliance.$ROLE.log}"
  kslog_agent_banner "build-appliance-iso.sh" "$HERE/build-appliance-iso.sh" "$KIT_VERSION" "$RUN_ID" >> "$LOG_FILE"
  exec > >(tee -a "$LOG_FILE") 2>&1   # mirror console + file (worker output is secret-free)
  TEE_PID=$!
  alog init "Build log: $LOG_FILE"
fi
alog init "Role: $ROLE"
[ -n "$DEPRECATED_ROLE" ] && alog warn "role '$DEPRECATED_ROLE' is deprecated; treating it as 'storage-proxy'"
alog init "Source ISO: $SRC_ISO"
alog init "Hostname prefix: ${HOST_PREFIX:-<keep stock>}"
[ -n "$CUSTOM_POST" ] && alog init "Custom %post: $CUSTOM_POST (UNSUPPORTED, inserted verbatim)"

# ---- detect the appliance build MODEL from the ISO (STRUCTURE, not version) --
# We key off which kickstarts the ISO actually carries — so a relabeled/dev build
# can't fool a version-number gate. BUILD_ID (parsed later, for the log) only
# corroborates. VSA (vsa/vbem) is single-path and never branches.
#   legacy       (pre-13.1 VIA): per-role kickstarts (vmware-proxy/hardened-repo-ks.cfg)
#   consolidated (13.1+ VIA):    ONE proxy-ks.cfg; role via applianceRole.* at first boot
iso_has() { rm -f "$WORK/.probe"; xorriso -osirrox on -indev "$SRC_ISO" -extract "/$1" "$WORK/.probe" >/dev/null 2>&1 && [ -s "$WORK/.probe" ]; }
if [ "$ROLE_FAMILY" = "vsa" ]; then
  MODEL="vsa"
elif iso_has "vmware-proxy-ks.cfg" || iso_has "hardened-repo-ks.cfg"; then
  MODEL="legacy"
elif iso_has "proxy-ks.cfg"; then
  MODEL="consolidated"
else
  die "unrecognized VIA layout: ISO has no vmware-proxy/hardened-repo/proxy kickstart at root — this build of the appliance ISO is newer than this kit; use a supported ISO or update the kit"
fi
rm -f "$WORK/.probe"
alog init "Detected build model: $MODEL"

# ---- resolve role + model -> kickstart, grub target, applianceRole, tag -----
# GRUB_DEFAULT is "<submenu>><entry>"; a wrong string points the default at a
# missing menu node, so both are tracked. GRUB_EXTRA is the extra kernel-cmdline
# token (before ' quiet') that uniquely identifies the target Install entry.
INSTALL_ENTRY="Install - fresh install, wipes everything (including local backups)"
GRUB_EXTRA=""
APPLIANCE_ROLE=""            # non-empty => inject applianceRole.* into vbr_init.cfg (consolidated VIA)
APPLIANCE_ISCSI=""
DISK_TAG=""
if [ "$MODEL" = "vsa" ]; then
  [ -z "$DISK_LAYOUT" ] || die "--disk-layout applies only to a 13.1+ VIA build; it is not valid for role '$ROLE'"
  case "$ROLE" in
    vsa)  STOCK_KS="vbr-ks.cfg";  GRUB_SUBMENU="Veeam Backup & Replication";       ROLE_TAG="VSA" ;;
    vbem) STOCK_KS="vbem-ks.cfg"; GRUB_SUBMENU="Veeam Backup Enterprise Manager"
          INSTALL_ENTRY="Install - fresh install, wipes everything";              ROLE_TAG="VBEM" ;;
  esac
elif [ "$MODEL" = "legacy" ]; then
  [ -z "$DISK_LAYOUT" ] || die "--disk-layout applies only to a 13.1+ VIA build; this ISO is the pre-13.1 per-role layout"
  case "$ROLE" in
    proxy)         STOCK_KS="proxy-ks.cfg";        GRUB_SUBMENU="Veeam Infrastructure Appliance";                         ROLE_TAG="PROXY" ;;
    storage-proxy) STOCK_KS="vmware-proxy-ks.cfg"; GRUB_SUBMENU="Veeam Infrastructure Appliance (with iSCSI & NVMe/TCP)"; ROLE_TAG="STORAGEPROXY" ;;
    hardened-repo) STOCK_KS="hardened-repo-ks.cfg";GRUB_SUBMENU="Veeam Hardened Repository";                              ROLE_TAG="HARDENEDREPO" ;;
  esac
else   # consolidated (13.1+ VIA): one JEOS install; role via applianceRole.*; grub is disk-topology
  [ -n "$DISK_LAYOUT" ] || die "--disk-layout is REQUIRED for a 13.1+ VIA build (standard|single) — there is no default"
  STOCK_KS="proxy-ks.cfg"
  case "$ROLE" in
    proxy)         APPLIANCE_ROLE="vbproxy";   APPLIANCE_ISCSI="false"; ROLE_TAG="PROXY" ;;
    storage-proxy) APPLIANCE_ROLE="vbproxy";   APPLIANCE_ISCSI="true";  ROLE_TAG="STORAGEPROXY" ;;
    hardened-repo) APPLIANCE_ROLE="veeam-lhr"; APPLIANCE_ISCSI="false"; ROLE_TAG="HARDENEDREPO" ;;
  esac
  if [ "$DISK_LAYOUT" = "single" ]; then
    GRUB_SUBMENU="Single-Disk Deployment"
    INSTALL_ENTRY="Install - fresh install, wipes everything on all devices"
    GRUB_EXTRA=" inst.vsingledisk"
    DISK_TAG="_SINGLEDISK"
  else
    GRUB_SUBMENU="Standard (Multi-Disk) Deployment"
    DISK_TAG="_MULTIDISK"
  fi
  alog init "VIA role -> applianceRole.role=$APPLIANCE_ROLE applianceRole.iSCSI=$APPLIANCE_ISCSI ; disk-layout=$DISK_LAYOUT"
fi
ROLE_TAG="${ROLE_TAG}${DISK_TAG}"
KS_ISO_PATH="/$STOCK_KS"          # path of the stock kickstart inside the ISO
GRUB_DEFAULT="${GRUB_SUBMENU}>${INSTALL_ENTRY}"

# Output name derives from the SOURCE ISO (so it carries the actual build/version,
# whatever it is) + the role tag — version-agnostic and accurate.
OUT_ISO="${OUT_ISO:-$HERE/$(basename "$SRC_ISO" .iso)_${ROLE_TAG}_UNATTENDED.iso}"
alog init "Output ISO: $OUT_ISO"

# ---- extract the stock kickstart; detect the answer-file format --------------
alog extract "Extracting stock kickstart $KS_ISO_PATH from the ISO"
xorriso -osirrox on -indev "$SRC_ISO" -extract "$KS_ISO_PATH" "$WORK/stock-ks.cfg" >/dev/null 2>&1 \
  || die "could not extract $KS_ISO_PATH from the ISO (is this the right ISO for role '$ROLE'?)"
[ -s "$WORK/stock-ks.cfg" ] || die "extracted stock kickstart is empty: $KS_ISO_PATH"

# 13.2+ kickstarts install veeam-apply-init-config, which applies a JSON
# /opt/veeam/hostmanager/veeamhostmanager-init.cfg at first boot. 13.0/13.1 take
# /etc/veeam/vbr_init.cfg, applied by the kit's own first-boot service.
BUILD_ID_SEEN="$(sed -n 's/^BUILD_ID="\{0,1\}\([0-9.]*\)"\{0,1\}$/\1/p' "$WORK/stock-ks.cfg" | head -1)"
if grep -q 'veeam-apply-init-config' "$WORK/stock-ks.cfg"; then
  INIT_FORMAT="json"
  grep -q '/opt/veeam/hostmanager/veeamhostmanager-init.cfg' "$WORK/stock-ks.cfg" \
    || die "unrecognized 13.2+ kickstart: $KS_ISO_PATH installs veeam-apply-init-config but does not reference /opt/veeam/hostmanager/veeamhostmanager-init.cfg; update the kit"
elif grep -q 'veeamhostmanager-init\.cfg' "$WORK/stock-ks.cfg"; then
  die "unrecognized kickstart: $KS_ISO_PATH references veeamhostmanager-init.cfg without veeam-apply-init-config; update the kit"
else
  INIT_FORMAT="ini"
fi
alog init "Answer-file format: $INIT_FORMAT (stock build ${BUILD_ID_SEEN:-unknown})"

# ---- validate the FILLED block template (fast-fail before touching the ISO) --
# Refuse to build while real placeholder tokens remain (<<SET_FOO>>/<<GENERATE_FOO>>),
# ignoring the instructional comments that mention <<SET_...>>/<<GENERATE_...>>.
if grep -qE '<<(SET|GENERATE)_[A-Z_]+>>' "$BLOCK_FILE"; then
  echo "Unreplaced placeholders still present in $(basename "$BLOCK_FILE"):" >&2
  grep -nE '<<(SET|GENERATE)_[A-Z_]+>>' "$BLOCK_FILE" >&2
  die "run ./generate-secrets.sh (or ./make-golden-iso.sh) and set passwords/NTP before building"
fi

# Validate the embedded account passwords against the appliance policy, so even a
# hand-filled (standalone-path) block can't ship an ISO the appliance rejects at
# first boot: 15+ chars, all 4 classes, no >4 same-class / no >3 identical in a row, and
# veeamadmin != veeamso. (veeamso checked only when its account is enabled.)
ROLE="$ROLE" python3 - "$BLOCK_FILE" <<'PY' || die "credentials fail the appliance password policy — fix the block and rebuild"
import sys, re, os
ks = open(sys.argv[1]).read()
def get(k):
    m = re.search(r'^%s=(.*)$' % re.escape(k), ks, re.M)
    return m.group(1) if m else None
cls = lambda c: 'U' if c.isupper() else 'L' if c.islower() else 'D' if c.isdigit() else 'S'
def check(pw, label):
    if pw is None: return ["%s: password line not found" % label]
    e = []
    if len(pw) < 15: e.append("15+ chars")
    if not re.search(r'[A-Z]', pw): e.append("uppercase")
    if not re.search(r'[a-z]', pw): e.append("lowercase")
    if not re.search(r'[0-9]', pw): e.append("digit")
    if not re.search(r'[^A-Za-z0-9]', pw): e.append("special")
    class_run = ident_run = 1
    for i in range(1, len(pw)):
        class_run = class_run + 1 if cls(pw[i]) == cls(pw[i-1]) else 1
        ident_run = ident_run + 1 if pw[i] == pw[i-1] else 1
        if class_run > 4: e.append("no >4 of the same class in a row"); break
        if ident_run > 3: e.append("no >3 identical chars in a row"); break
    return ["%s: %s" % (label, x) for x in e]
admin = get("veeamadmin.password"); so = get("veeamso.password")
problems = check(admin, "veeamadmin")
if get("veeamso.isEnabled") == "true":
    problems += check(so, "veeamso")
    if admin is not None and so == admin:
        problems.append("veeamadmin and veeamso passwords must differ")
    # Same reasoning for the MFA seeds: a shared TOTP seed means one authenticator entry
    # satisfies MFA for both accounts, defeating the separate Security Officer.
    ak = get("veeamadmin.mfaSecretKey"); sk = get("veeamso.mfaSecretKey")
    if ak and sk and ak.upper() == sk.upper():
        problems.append("veeamadmin and veeamso MFA secret keys must differ")
# MFA invariant — HARDENED REPOSITORY ONLY. The appliance's actual rule, verified in
# the 13.1 hostmanager binary and confirmed by Veeam PM:
#   "A Veeam Hardened Repository requires either a configured Security Officer or
#    veeamadmin with MFA enabled."
# An enabled veeamso always carries enforced MFA, so for hardened-repo the rule reduces
# to: veeamso disabled => veeamadmin.isMfaEnabled must be true.
# It is scoped to hardened-repo ON PURPOSE. Other roles (proxy/storage-proxy/vsa/vbem)
# have NO platform MFA requirement — 13.1's own setup wizard lets you disable veeamso
# AND leave veeamadmin MFA off on those — so forcing MFA there would be stricter than
# the product and would block legitimate no-MFA deployments (e.g. an unattended
# %post that authenticates to the VBR API, which cannot pass an MFA challenge).
# Backstop for the scriptable/hand-filled path; the guided builder and GUI mirror it.
if os.environ.get("ROLE") == "hardened-repo" \
   and get("veeamso.isEnabled") != "true" and get("veeamadmin.isMfaEnabled") != "true":
    problems.append("hardened-repo requires MFA somewhere: veeamso is disabled, so "
                    "veeamadmin.isMfaEnabled must be true")
if problems:
    sys.stderr.write("Password policy violations:\n")
    for p in problems: sys.stderr.write("  - %s\n" % p)
    sys.exit(1)
PY

# Heads-up (non-blocking): a custom %post that calls the VBR API/cmdlets can't
# authenticate unattended while veeamadmin MFA is enabled (the token flow hits an
# MFA challenge). This engine stays non-interactive (CI / remote builds), so it
# only WARNS; the guided make-golden-iso.sh prompts (default: stop) for this case.
if [ -n "$CUSTOM_POST" ] && grep -qE '^veeamadmin\.isMfaEnabled=true' "$BLOCK_FILE" \
   && grep -qiE '(/api/v1/|oauth2/token|:9419|Install-VBRLicense|Connect-VBRServer)' "$CUSTOM_POST"; then
  alog warn "--custom-post looks like it calls the VBR API/cmdlets, but veeamadmin MFA is ENABLED in the block —"
  alog warn "unattended API auth will hit an MFA challenge and likely fail at first boot. Deploy with veeamadmin"
  alog warn "MFA disabled (enable it after), or have the snippet compute the TOTP from the baked-in secret."
fi

# (SUDO + WORK are set up earlier, before model detection; cleanup + the
# SUCCESS/FAILURE result line are handled by on_exit, trapped above.)

# ---- insert the unattended block into the stock kickstart -------------------
alog extract "Inserting the unattended block into the stock kickstart"

BLOCK_FILE="$BLOCK_FILE" STOCK="$WORK/stock-ks.cfg" DST="$WORK/derived-ks.cfg" \
HOST_PREFIX="$HOST_PREFIX" CUSTOM_POST="$CUSTOM_POST" INIT_FORMAT="$INIT_FORMAT" \
APPLIANCE_ROLE="$APPLIANCE_ROLE" APPLIANCE_ISCSI="$APPLIANCE_ISCSI" python3 - <<'PY'
import os, re, json
stock = open(os.environ['STOCK']).read()
block = open(os.environ['BLOCK_FILE']).read()

def json_block(block, arole, aiscsi):
    """13.2+: translate the filled vbr_init.cfg heredoc into the JSON answer file."""
    m = re.search(r"(?ms)^cat << 'VEEAM_INIT_CFG_EOF' >> /etc/veeam/vbr_init\.cfg\n(.*?)^VEEAM_INIT_CFG_EOF$", block)
    if not m:
        raise SystemExit("ERROR: could not find the vbr_init.cfg heredoc in the unattended block — block template changed.")
    vals = {}
    for ln in m.group(1).splitlines():
        if not ln.strip() or ln.lstrip().startswith('#'):
            continue
        k, sep, v = ln.partition('=')
        if not sep:
            raise SystemExit("ERROR: unattended block line is not key=value: %r" % ln)
        vals[k.strip()] = v
    def b(k):
        v = vals.get(k)
        if v not in ('true', 'false'):
            raise SystemExit("ERROR: %s must be true or false for a 13.2+ build (got %r)" % (k, v))
        return v == 'true'
    def req(k):
        v = vals.get(k)
        if v is None or v == '':
            raise SystemExit("ERROR: %s is missing or empty in the unattended block" % k)
        return v
    known = {'veeamadmin.password', 'veeamadmin.mfaSecretKey', 'veeamadmin.isMfaEnabled',
             'veeamso.password', 'veeamso.mfaSecretKey', 'veeamso.isMfaEnabled',
             'veeamso.recoveryToken', 'veeamso.isEnabled', 'ntp.servers', 'ntp.runSync',
             'vbr_control.runInitIso', 'vbr_control.runStart'}
    unknown = sorted(set(vals) - known)
    if unknown:
        raise SystemExit("ERROR: no 13.2 answer-file mapping for: %s — remove them or update the kit" % ", ".join(unknown))
    cfg = {}
    if arole:
        cfg['applianceRole'] = {'role': arole, 'iSCSI': aiscsi == 'true'}
    cfg['veeamadmin'] = {'password': req('veeamadmin.password'),
                         'mfaSecretKey': req('veeamadmin.mfaSecretKey'),
                         'isMfaEnabled': b('veeamadmin.isMfaEnabled')}
    if b('veeamso.isEnabled'):
        cfg['veeamso'] = {'password': req('veeamso.password'),
                          'mfaSecretKey': req('veeamso.mfaSecretKey'),
                          'recoveryToken': req('veeamso.recoveryToken'),
                          'isMfaEnabled': b('veeamso.isMfaEnabled')}
    else:
        cfg['veeamso'] = {'isEnabled': False}
    servers = [x.strip() for x in req('ntp.servers').split(',') if x.strip()]
    if not servers:
        raise SystemExit("ERROR: ntp.servers has no server names")
    run_sync = b('ntp.runSync')
    cfg['ntp'] = {'servers': servers, 'runSync': run_sync}
    if not run_sync:
        cfg['ntp']['strict'] = False
    body = json.dumps(cfg, indent=2, ensure_ascii=False)
    term = 'VEEAM_INIT_JSON_EOF'
    if any(l.strip() == term for l in body.splitlines()):
        raise SystemExit("ERROR: answer file content collides with the heredoc terminator")
    return ("\n\n###############################################################################\n"
            "# UNATTENDED DEPLOYMENT CONFIGURATION (Veeam 13.2+)\n"
            "# Added block — NOT part of the stock Veeam kickstart. Writes the first-boot\n"
            "# answer file; the stock veeam-init-config.service applies it at first boot and\n"
            "# then shreds it.\n"
            "###############################################################################\n"
            "log \"Unattended: write first-boot answer file /opt/veeam/hostmanager/veeamhostmanager-init.cfg\"\n"
            "mkdir -p /opt/veeam/hostmanager\n"
            "cat << '%s' > /opt/veeam/hostmanager/veeamhostmanager-init.cfg\n%s\n%s\n"
            "chmod 600 /opt/veeam/hostmanager/veeamhostmanager-init.cfg\n") % (term, body, term)
# Consolidated (13.1+) VIA: the role is chosen at first boot, so add the two
# applianceRole.* keys into the vbr_init.cfg heredoc (just before its terminator).
arole = os.environ.get('APPLIANCE_ROLE', '').strip()
if os.environ.get('INIT_FORMAT') == 'json':
    block = json_block(block, arole, os.environ.get('APPLIANCE_ISCSI', 'false').strip() or 'false')
elif arole:
    aiscsi = os.environ.get('APPLIANCE_ISCSI', 'false').strip() or 'false'
    add = ("# VIA host role (13.1+): applied at first boot by veeamhostmanager.\n"
           "applianceRole.role=%s\napplianceRole.iSCSI=%s\n" % (arole, aiscsi))
    block, n = re.subn(r'(?m)^VEEAM_INIT_CFG_EOF$', lambda _m: add + "VEEAM_INIT_CFG_EOF", block, count=1)
    if n != 1:
        raise SystemExit("ERROR: could not find the vbr_init.cfg heredoc terminator "
                         "(VEEAM_INIT_CFG_EOF) to inject applianceRole.* — block template changed.")
# Our unattended block, optionally followed by the customer's --custom-post snippet
# (inserted verbatim, wrapped in markers — additive, at the customer's own risk).
insert = block.rstrip('\n')
cpost = os.environ.get('CUSTOM_POST', '').strip()
if cpost:
    cp = open(cpost).read().rstrip('\n')
    insert += ("\n\n# === custom %post (customer-supplied via --custom-post) — UNSUPPORTED, at your own risk ===\n"
               + cp +
               "\n# === end custom %post ===")
# Insert at the end of the stock chroot %post — right before its unique "# post end"
# close marker (stable across builds; see PROJECT-NOTES).
cnt = len(re.findall(r'(?m)^# post end$', stock))
if cnt != 1:
    raise SystemExit("ERROR: expected exactly 1 '# post end' anchor in the stock "
                     "kickstart, found %d — stock layout changed; update the injector." % cnt)
stock = re.sub(r'(?m)^# post end$', lambda _m: insert + "\n# post end", stock, count=1)
# Optional custom hostname prefix: rewrite the stock %pre network line in place.
prefix = os.environ.get('HOST_PREFIX', '').strip()
if prefix:
    stock, n = re.subn(r'(--hostname=)[A-Za-z0-9]+(-\$\{MACH_HASH\})',
                       lambda m: m.group(1) + prefix + m.group(2), stock)
    if n != 1:
        raise SystemExit("ERROR: expected exactly 1 '--hostname=<prefix>-${MACH_HASH}' "
                         "line to set the hostname prefix, found %d — stock layout "
                         "changed; update the injector." % n)
open(os.environ['DST'], 'w').write(stock)
PY
DERIVED_KS="$WORK/derived-ks.cfg"
# Safety net: the assembled ks must not contain leftover placeholders.
if grep -qE '<<(SET|GENERATE)_[A-Z_]+>>' "$DERIVED_KS"; then
  die "internal error: derived kickstart still has placeholders"
fi

# ---- derive + patch grub.cfg from the source ISO, per role ------------------
alog grub "Deriving grub.cfg from the ISO and patching for role '$ROLE'"
xorriso -osirrox on -indev "$SRC_ISO" -extract /EFI/BOOT/grub.cfg "$WORK/grub-stock.cfg" >/dev/null 2>&1

GRUB_DEFAULT="$GRUB_DEFAULT" KS_ISO_PATH="$KS_ISO_PATH" GRUB_EXTRA="$GRUB_EXTRA" \
SRC="$WORK/grub-stock.cfg" DST="$WORK/grub.cfg" python3 - <<'PY'
import os, re
src, dst = os.environ['SRC'], os.environ['DST']
default, ks = os.environ['GRUB_DEFAULT'], os.environ['KS_ISO_PATH']
extra = os.environ.get('GRUB_EXTRA', '')   # e.g. ' inst.vsingledisk' (consolidated single-disk); '' otherwise
t = open(src).read()
t, n = re.subn(r'^set default=.*$', 'set default="%s"' % default, t, count=1, flags=re.M)
assert n == 1, "could not set grub default"
t, n = re.subn(r'^set timeout=.*$', 'set timeout=10', t, count=1, flags=re.M)
assert n == 1, "could not set grub timeout"
# Append inst.assumeyes to the TARGET fresh-Install line only. The marker is the ks
# path plus any layout token (GRUB_EXTRA) that uniquely identifies that entry —
# e.g. ':/proxy-ks.cfg quiet' (standard) or ':/proxy-ks.cfg inst.vsingledisk quiet'
# (single). Reinstall/upgrade entries carry inst.vreinst/inst.vlhr-upgrade, so they
# don't collide.
marker = ":%s%s quiet" % (ks, extra)
repl   = ":%s%s inst.assumeyes quiet" % (ks, extra)
t, n = re.subn(re.escape(marker), repl, t)
assert n == 1, "expected exactly 1 fresh-Install line matching '%s', found %d" % (marker, n)
open(dst, 'w').write(t)
PY
GRUB_CFG="$WORK/grub.cfg"

# ---- patch the grub.cfg embedded inside images/efiboot.img ------------------
# On UEFI boot the firmware reads grub.cfg from this FAT image, not the ISO-root
# copy. Method: loop-mount (base 'mount' + kernel vfat — no extra package; needs
# root) and overwrite grub.cfg; fall back to mtools (mcopy) if not root.
alog efiboot "Patching grub.cfg inside images/efiboot.img"
xorriso -osirrox on -indev "$SRC_ISO" -extract /images/efiboot.img "$WORK/efiboot.img" >/dev/null 2>&1
chmod u+w "$WORK/efiboot.img"

patched=0
if [ "$(id -u)" -eq 0 ] || command -v sudo >/dev/null; then
  EBMNT="$WORK/ebmnt"; mkdir -p "$EBMNT"
  if $SUDO mount -o loop "$WORK/efiboot.img" "$EBMNT" 2>/dev/null; then
    $SUDO cp "$GRUB_CFG" "$EBMNT/EFI/BOOT/grub.cfg"
    $SUDO umount "$EBMNT"; EBMNT=""
    alog efiboot "patched via loop-mount (no extra package)"
    patched=1
  else
    EBMNT=""
  fi
fi
if [ "$patched" -eq 0 ] && command -v mcopy >/dev/null; then
  MTOOLS_SKIP_CHECK=1 mcopy -i "$WORK/efiboot.img" -o "$GRUB_CFG" ::/EFI/BOOT/grub.cfg
  alog efiboot "patched via mtools"
  patched=1
fi
[ "$patched" -eq 1 ] || die "could not patch efiboot.img: run as root for loop-mount, or install mtools"

# ---- repack the ISO ---------------------------------------------------------
alog repack "Injecting derived kickstart -> $KS_ISO_PATH"
alog repack "Injecting patched grub.cfg -> /EFI/BOOT/grub.cfg AND inside /images/efiboot.img"

xorriso -indev "$SRC_ISO" -outdev "$OUT_ISO" \
  -boot_image any replay \
  -map "$DERIVED_KS"       "$KS_ISO_PATH" \
  -map "$GRUB_CFG"         /EFI/BOOT/grub.cfg \
  -map "$WORK/efiboot.img" /images/efiboot.img \
  -commit

# Optional: re-implant the anaconda media checksum if the tool is available.
if command -v implantisomd5 >/dev/null; then
  alog repack "Re-implanting ISO MD5 (implantisomd5)"
  implantisomd5 "$OUT_ISO" || alog warn "implantisomd5 failed (non-fatal)"
fi

# Optional: also write the derived kickstart out for inspection/audit. It contains
# live credentials, so it's opt-in and written 0600.
if [ -n "$EMIT_KS" ]; then
  cp "$DERIVED_KS" "$EMIT_KS"; chmod 600 "$EMIT_KS"
  alog emit "Derived kickstart written to: $EMIT_KS (SENSITIVE — contains credentials)"
fi

alog repack "Golden Veeam appliance ISO ($ROLE): $OUT_ISO"
alog verify "Verifying injected files in $OUT_ISO:"
xorriso -indev "$OUT_ISO" -find "$KS_ISO_PATH" -o -find /EFI/BOOT/grub.cfg 2>/dev/null || true
