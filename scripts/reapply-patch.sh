#!/bin/bash
# ============================================================
# WRG Monitor - Re-apply openclaw inbound-message tap
# Jalankan setelah openclaw di-update (npm i -g openclaw, atau
# openclaw plugins install @openclaw/whatsapp@<versi>).
# Idempotent: cek dulu, hanya patch kalau belum ada.
#
# CATATAN LAYOUT (2026-09-21):
#   openclaw <= 2026.5.x : ~/.openclaw/npm/node_modules/@openclaw/whatsapp/
#                            dist/monitor-*.js
#   openclaw >= 2026.9.x : ~/.openclaw/npm/projects/openclaw-whatsapp-*/
#                            node_modules/@openclaw/whatsapp/dist/.setup/monitor-*.mjs
#
#   Nama direktori projects/ memuat hash yang BERUBAH tiap install ulang, jadi
#   wajib di-glob. Skrip versi lama hanya menyasar layout 2026.5.x; waktu plugin
#   naik ke 2026.9.5 tap-nya tertimpa dan inbound mati SENYAP - gateway tetap
#   "healthy", capture berhenti tanpa satu pun error. Karena itu skrip ini kini:
#     (a) mencari di kedua layout,
#     (b) memverifikasi kandidat benar-benar memuat jangkar "inbound message",
#     (c) menambal SEMUA salinan (install ulang meninggalkan projects/ lama).
# ============================================================

set -euo pipefail

SENTINEL="WRG_MONITOR_TAP_V1"
ANCHOR='"inbound message"'

CANDIDATES=()
while IFS= read -r f; do
  [ -n "$f" ] || continue
  case "$f" in *.wrg-orig|*.wrg-orig-v2) continue ;; esac
  grep -q "$ANCHOR" "$f" 2>/dev/null || continue
  CANDIDATES+=("$f")
done < <(
  ls -1 "$HOME"/.openclaw/npm/projects/*/node_modules/@openclaw/whatsapp/dist/.setup/monitor-*.mjs 2>/dev/null || true
  ls -1 "$HOME"/.openclaw/npm/node_modules/@openclaw/whatsapp/dist/monitor-*.js 2>/dev/null || true
)

if [ ${#CANDIDATES[@]} -eq 0 ]; then
  echo "x Tidak menemukan file monitor openclaw yang memuat $ANCHOR." >&2
  echo "  Dicari di:" >&2
  echo "    ~/.openclaw/npm/projects/*/node_modules/@openclaw/whatsapp/dist/.setup/monitor-*.mjs" >&2
  echo "    ~/.openclaw/npm/node_modules/@openclaw/whatsapp/dist/monitor-*.js" >&2
  echo "  Layout plugin kemungkinan berubah lagi - tambalan perlu disesuaikan manual." >&2
  exit 1
fi

RC=0
for TARGET in "${CANDIDATES[@]}"; do
  SHORT="${TARGET#$HOME/}"
  if grep -q "$SENTINEL" "$TARGET"; then
    echo "v Tap sudah ada: $SHORT"
    continue
  fi

  echo "-> Menambal: $SHORT"
  cp "$TARGET" "${TARGET}.wrg-orig"

  python3 - "$TARGET" <<'WRG_TAP_PY'
import sys, re
path = sys.argv[1]
with open(path, "r") as f:
    src = f.read()

# Add the fs import on a new line right after the first import statement.
import_line = ('import { appendFileSync as _wrgAppend, mkdirSync as _wrgMkdir } '
               'from "node:fs"; // WRG_MONITOR_TAP_V1 import\n')
m_imp = re.search(r"^(import [^\n]+\n)", src, flags=re.MULTILINE)
if not m_imp:
    sys.exit("could not find any import statement to anchor")
src = src[:m_imp.end()] + import_line + src[m_imp.end():]

# Inject the tap right after the inboundLogger.info(..., "inbound message") call.
inject_marker = re.compile(
    r'(\t\tinboundLogger\.info\(\{\n'
    r'(?:\t\t\t[^\n]+\n)+'
    r'\t\t\}, "inbound message"\);\n)'
)
patch = (
    "\t\t/* WRG_MONITOR_TAP_V1 — appends every inbound message to "
    "~/.openclaw/tmp/wrg-monitor/messages/<date>/<jid>.jsonl. Reapply after openclaw upgrade. */\n"
    "\t\ttry {\n"
    "\t\t\tconst _ts = typeof timestamp === \"number\" ? timestamp : Date.now();\n"
    "\t\t\tconst _date = new Date(_ts).toISOString().slice(0, 10);\n"
    "\t\t\tconst _dir = \"/Users/development/.openclaw/tmp/wrg-monitor/messages/\" + _date;\n"
    "\t\t\t_wrgMkdir(_dir, { recursive: true });\n"
    "\t\t\tconst _gid = inbound.from;\n"
    "\t\t\tconst _safe = String(_gid).replace(/[^A-Za-z0-9._@-]/g, \"_\");\n"
    "\t\t\t_wrgAppend(_dir + \"/\" + _safe + \".jsonl\", JSON.stringify({\n"
    "\t\t\t\tts: new Date(_ts).toISOString(),\n"
    "\t\t\t\tts_ms: _ts,\n"
    "\t\t\t\tchat_type: String(_gid).endsWith(\"@g.us\") ? \"group\" : \"direct\",\n"
    "\t\t\t\tgroup_jid: String(_gid).endsWith(\"@g.us\") ? _gid : null,\n"
    "\t\t\t\tsender: inbound.from,\n"
    "\t\t\t\tsender_name: msg.pushName ?? null,\n"
    "\t\t\t\tto: self.e164 ?? \"me\",\n"
    "\t\t\t\tbody: enriched.body,\n"
    "\t\t\t\tmedia_type: enriched.mediaType ?? null,\n"
    "\t\t\t\tmedia_path: enriched.mediaPath ?? null,\n"
    "\t\t\t\tmedia_filename: enriched.mediaFileName ?? null,\n"
    "\t\t\t\tmessage_id: inbound.id ?? null,\n"
    "\t\t\t\tmentioned_jids: Array.isArray(mentionedJids) ? mentionedJids : []\n"
    "\t\t\t}) + \"\\n\");\n"
    "\t\t} catch (_wrgErr) { try { process.stderr.write(\"[WRG_TAP_ERR] \" + String(_wrgErr && _wrgErr.message || _wrgErr) + \"\\n\"); } catch (_) {} }\n"
)
m = inject_marker.search(src)
if not m:
    sys.exit("could not find inboundLogger.info(..., \"inbound message\") block; "
             "openclaw whatsapp plugin layout changed — patch needs manual update")
src = src[:m.end()] + patch + src[m.end():]

with open(path, "w") as f:
    f.write(src)
print("patch applied")
WRG_TAP_PY

  if grep -q "$SENTINEL" "$TARGET" && node --check "$TARGET" >/dev/null 2>&1; then
    echo "   v terpasang & sintaks valid"
  else
    echo "   x verifikasi gagal - mengembalikan cadangan" >&2
    mv "${TARGET}.wrg-orig" "$TARGET"
    RC=1
  fi
done

# ============================================================
# TAP V2 (2026-11-03) — DM #KSO dari nomor di luar allowFrom.
# Sejak dmPolicy=allowlist, DM dari AM diblokir DIAM oleh openclaw (tanpa
# kode pairing, Kapten tak melihatnya) dan TIDAK sampai ke tap V1 (V1 ada
# sesudah gerbang akses). V2 menulis DM terblokir ke capture HANYA bila
# teksnya memuat #KSO, supaya WRG-OS (Komite KSO) tetap menerimanya.
# Voice note DM tidak ikut (media tak diunduh untuk DM terblokir).
# ============================================================
SENTINEL2="WRG_MONITOR_TAP_V2_DM_KSO"
for TARGET in "${CANDIDATES[@]}"; do
  SHORT="${TARGET#$HOME/}"
  if grep -q "$SENTINEL2" "$TARGET"; then
    echo "v Tap V2 sudah ada: $SHORT"
    continue
  fi
  echo "-> Menambal V2: $SHORT"
  cp "$TARGET" "${TARGET}.wrg-orig-v2"
  python3 - "$TARGET" <<'WRG_TAP2_PY'
import sys
path = sys.argv[1]
src = open(path).read()
anchor = "\t\tif (!access.allowed) return null;\n"
if src.count(anchor) != 1:
    sys.exit("anchor 'if (!access.allowed) return null;' tidak tunggal — tambal V2 manual")
patch = (
    "\t\t/* WRG_MONITOR_TAP_V2_DM_KSO — DM terblokir (di luar allowFrom) yang memuat #KSO tetap ditulis ke capture. */\n"
    "\t\tif (!access.allowed && !group && !msg.key?.fromMe) try {\n"
    "\t\t\tconst _m = msg.message ?? {};\n"
    "\t\t\tconst _t = _m.conversation ?? _m.extendedTextMessage?.text ?? \"\";\n"
    "\t\t\tif (/#\\s*kso\\b/i.test(_t)) {\n"
    "\t\t\t\tconst _ts = typeof messageTimestampMs === \"number\" ? messageTimestampMs : Date.now();\n"
    "\t\t\t\tconst _dir = \"/Users/development/.openclaw/tmp/wrg-monitor/messages/\" + new Date(_ts).toISOString().slice(0, 10);\n"
    "\t\t\t\t_wrgMkdir(_dir, { recursive: true });\n"
    "\t\t\t\t_wrgAppend(_dir + \"/\" + String(from).replace(/[^A-Za-z0-9._@-]/g, \"_\") + \".jsonl\", JSON.stringify({\n"
    "\t\t\t\t\tts: new Date(_ts).toISOString(), ts_ms: _ts, chat_type: \"direct\", group_jid: null,\n"
    "\t\t\t\t\tsender: from, sender_name: msg.pushName ?? null, to: \"me\", body: _t,\n"
    "\t\t\t\t\tmedia_type: null, media_path: null, media_filename: null, message_id: id ?? null,\n"
    "\t\t\t\t\tmentioned_jids: [], blocked_dm: true\n"
    "\t\t\t\t}) + \"\\n\");\n"
    "\t\t\t}\n"
    "\t\t} catch (_wrgErr) { try { process.stderr.write(\"[WRG_TAP2_ERR] \" + String(_wrgErr && _wrgErr.message || _wrgErr) + \"\\n\"); } catch (_) {} }\n"
)
src = src.replace(anchor, patch + anchor, 1)
open(path, "w").write(src)
print("patch V2 applied")
WRG_TAP2_PY
  if grep -q "$SENTINEL2" "$TARGET" && grep -q "WRG_MONITOR_TAP_V1 import" "$TARGET" && node --check "$TARGET" >/dev/null 2>&1; then
    echo "   v V2 terpasang & sintaks valid"
  else
    echo "   x verifikasi V2 gagal - mengembalikan cadangan" >&2
    mv "${TARGET}.wrg-orig-v2" "$TARGET"
    RC=1
  fi
done

[ "$RC" -eq 0 ] || exit "$RC"

cat <<'WRG_HINT'

Restart gateway supaya plugin dimuat ulang:
  for p in $(pgrep -f openclaw-gateway); do kill $p; done
  cd ~ && nohup openclaw gateway --port 18789 > /tmp/gw.log 2>&1 &

Verifikasi:
  grep "Listening for WhatsApp inbound" /tmp/gw.log
  ls -lt ~/.openclaw/tmp/wrg-monitor/messages/$(date -u +%F)/ | head -3

Baris "Listening" harus berbunyi "DM + all groups". Kalau "DM + N configured
group", grup lain tidak diaktifkan untuk agen - lihat channels.whatsapp.groups
di ~/.openclaw/openclaw.json (entri "*" = semua grup).
WRG_HINT
