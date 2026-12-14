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
# Jangkar 2026.9.x: tepat sebelum `if (!access.allowed) return null;`.
# Jangkar 2026.11.x: gerbang akses dirombak; tambal tepat SESUDAH
# `const { senderAccess } = ingressAccess;` dengan syarat decision !== "allow".
anchor_old = "\t\tif (!access.allowed) return null;\n"
anchor_new = "\t\tconst { senderAccess } = ingressAccess;\n"
if src.count(anchor_old) == 1:
    anchor, after, cond = anchor_old, False, "!access.allowed && !group && !msg.key?.fromMe"
elif src.count(anchor_new) == 1:
    anchor, after, cond = anchor_new, True, "!group && !isFromMe && senderAccess.decision !== \"allow\""
else:
    sys.exit("jangkar V2 (access.allowed / senderAccess) tidak tunggal — tambal V2 manual")
patch = (
    "\t\t/* WRG_MONITOR_TAP_V2_DM_KSO — DM terblokir (di luar allowFrom) yang memuat #KSO tetap ditulis ke capture. */\n"
    "\t\tif (" + cond + ") try {\n"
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
src = src.replace(anchor, (anchor + patch) if after else (patch + anchor), 1)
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

# ============================================================
# TAP V3 (2026-11-28) — lewati stub CIPHERTEXT sebelum masuk antrean ingress.
# Kalau Baileys gagal mendekripsi, ia minta kirim ulang ke pengirim TAPI tetap
# meng-upsert stub kosong (messageStubType=2, tanpa message) ber-ID asli. openclaw
# memasukkan stub itu ke antrean durable, menyelesaikannya (isi kosong → tak
# diproses), lalu pesan asli hasil kirim ulang — ID sama — ditolak sebagai
# duplikat "completed" (retensi 7 hari). Foto hilang tanpa jejak (insiden 27 Nov:
# 15 foto, 48% foto HD). Dengan V3 stub tak pernah diantrekan, jadi kiriman ulang
# yang terdekripsi masuk normal. Tiap stub yang dilewati dicatat [WRG_TAP3].
# ============================================================
SENTINEL3="WRG_MONITOR_TAP_V3_SKIP_CIPHERTEXT"
for TARGET in "${CANDIDATES[@]}"; do
  SHORT="${TARGET#$HOME/}"
  if grep -q "$SENTINEL3" "$TARGET"; then
    echo "v Tap V3 sudah ada: $SHORT"
    continue
  fi
  echo "-> Menambal V3: $SHORT"
  cp "$TARGET" "${TARGET}.wrg-orig-v3"
  python3 - "$TARGET" <<'WRG_TAP3_PY'
import sys
path = sys.argv[1]
src = open(path).read()
anchor = "\t\tfor (const msg of upsert.messages ?? []) {\n"
if src.count(anchor) != 1:
    sys.exit("anchor 'for (const msg of upsert.messages ?? [])' tidak tunggal — tambal V3 manual")
patch = (
    "\t\t\t/* WRG_MONITOR_TAP_V3_SKIP_CIPHERTEXT — stub gagal-dekripsi jangan diantrekan; kiriman ulang ber-ID sama akan masuk normal. */\n"
    "\t\t\tif (msg?.messageStubType === 2 && !msg.message) {\n"
    "\t\t\t\ttry { process.stderr.write(\"[WRG_TAP3] stub CIPHERTEXT dilewati \" + String(msg.key?.remoteJid) + \" \" + String(msg.key?.id) + \" \" + JSON.stringify(msg.messageStubParameters ?? []) + \"\\n\"); } catch (_) {}\n"
    "\t\t\t\tcontinue;\n"
    "\t\t\t}\n"
)
src = src.replace(anchor, anchor + patch, 1)
open(path, "w").write(src)
print("patch V3 applied")
WRG_TAP3_PY
  if grep -q "$SENTINEL3" "$TARGET" && node --check "$TARGET" >/dev/null 2>&1; then
    echo "   v V3 terpasang & sintaks valid"
  else
    echo "   x verifikasi V3 gagal - mengembalikan cadangan" >&2
    mv "${TARGET}.wrg-orig-v3" "$TARGET"
    RC=1
  fi
done

# ============================================================
# TAP V4 (2026-11-28) — tumpukan offline yang dibuang filter "append basi".
# Setelah reconnect, WhatsApp mengirim pesan yang tertahan sebagai upsert
# `append`. openclaw menyelesaikan (membuang) append yang lebih tua dari
# connectedAt-60s (shouldSkipStaleAppend; 2026.11.x: maks 20 menit) SEBELUM tap
# V1 — gangguan 26–27 Nov kehilangan 420 pesan grup begini (telat 3 m–17 j).
# V4 tetap tidak membalas, tapi mengunduh media & menulis pesannya ke
# ~/.openclaw/tmp/wrg-monitor/backlog/<tanggal-UTC-TIBA>/<jid>.jsonl dengan
# offline_backlog:true. Dir TERPISAH dari messages/ supaya bridge lama tak
# meneruskannya ke /webhooks/wa (yang membalas); wa-bridge baru mengirimnya ke
# /webhooks/wa/backlog (simpan saja). Batas umur 7 hari. Log: [WRG_TAP4].
# Upstream: openclaw/openclaw#50093.
# ============================================================
SENTINEL4="WRG_MONITOR_TAP_V4_OFFLINE_BACKLOG"
for TARGET in "${CANDIDATES[@]}"; do
  SHORT="${TARGET#$HOME/}"
  if grep -q "$SENTINEL4" "$TARGET"; then
    echo "v Tap V4 sudah ada: $SHORT"
    continue
  fi
  echo "-> Menambal V4: $SHORT"
  cp "$TARGET" "${TARGET}.wrg-orig-v4"
  python3 - "$TARGET" <<'WRG_TAP4_PY'
import sys
path = sys.argv[1]
src = open(path).read()
anchor = "\t\tif (context.skipStaleAppend === true) {\n"
if src.count(anchor) != 1:
    sys.exit("anchor 'if (context.skipStaleAppend === true)' tidak tunggal — tambal V4 manual")
for need in ("enrichWhatsAppInboundMessage(", "_wrgAppend", "_wrgMkdir"):
    if need not in src:
        sys.exit(f"'{need}' tidak ditemukan — V1 belum terpasang / struktur berubah, tambal V4 manual")
patch = (
    "\t\t\t/* WRG_MONITOR_TAP_V4_OFFLINE_BACKLOG — append basi (tumpukan offline) tetap ditulis ke backlog/, tanpa balasan. */\n"
    "\t\t\tif (!msg.key?.fromMe) try {\n"
    "\t\t\t\tconst _arr = Date.now();\n"
    "\t\t\t\tconst _tsm = typeof inbound.messageTimestampMs === \"number\" ? inbound.messageTimestampMs : _arr;\n"
    "\t\t\t\tif (_arr - _tsm <= 7 * 864e5) {\n"
    "\t\t\t\t\tconst _en = await enrichWhatsAppInboundMessage({ msg, sock, mediaMaxMb: options.mediaMaxMb, logVerbose: () => {} });\n"
    "\t\t\t\t\tif (_en) {\n"
    "\t\t\t\t\t\tconst _gid = inbound.from;\n"
    "\t\t\t\t\t\tconst _dir = \"/Users/development/.openclaw/tmp/wrg-monitor/backlog/\" + new Date(_arr).toISOString().slice(0, 10);\n"
    "\t\t\t\t\t\t_wrgMkdir(_dir, { recursive: true });\n"
    "\t\t\t\t\t\t_wrgAppend(_dir + \"/\" + String(_gid).replace(/[^A-Za-z0-9._@-]/g, \"_\") + \".jsonl\", JSON.stringify({\n"
    "\t\t\t\t\t\t\tts: new Date(_tsm).toISOString(), ts_ms: _tsm,\n"
    "\t\t\t\t\t\t\tchat_type: String(_gid).endsWith(\"@g.us\") ? \"group\" : \"direct\",\n"
    "\t\t\t\t\t\t\tgroup_jid: String(_gid).endsWith(\"@g.us\") ? _gid : null,\n"
    "\t\t\t\t\t\t\tsender: _gid, sender_name: msg.pushName ?? null, to: self.e164 ?? \"me\",\n"
    "\t\t\t\t\t\t\tbody: _en.body, media_type: _en.mediaType ?? null, media_path: _en.mediaPath ?? null,\n"
    "\t\t\t\t\t\t\tmedia_filename: _en.mediaFileName ?? null, message_id: inbound.id ?? null,\n"
    "\t\t\t\t\t\t\tmentioned_jids: Array.isArray(_en.mentionedJids) ? _en.mentionedJids : [],\n"
    "\t\t\t\t\t\t\toffline_backlog: true, arrived_ms: _arr\n"
    "\t\t\t\t\t\t}) + \"\\n\");\n"
    "\t\t\t\t\t\tprocess.stderr.write(\"[WRG_TAP4] backlog \" + String(_gid) + \" \" + String(inbound.id) + \" telat \" + Math.round((_arr - _tsm) / 6e4) + \"m\" + (_en.mediaType ? \" \" + _en.mediaType : \"\") + \"\\n\");\n"
    "\t\t\t\t\t}\n"
    "\t\t\t\t}\n"
    "\t\t\t} catch (_wrgErr) { try { process.stderr.write(\"[WRG_TAP4_ERR] \" + String(_wrgErr && _wrgErr.message || _wrgErr) + \"\\n\"); } catch (_) {} }\n"
)
src = src.replace(anchor, anchor + patch, 1)
open(path, "w").write(src)
print("patch V4 applied")
WRG_TAP4_PY
  if grep -q "$SENTINEL4" "$TARGET" && node --check "$TARGET" >/dev/null 2>&1; then
    echo "   v V4 terpasang & sintaks valid"
  else
    echo "   x verifikasi V4 gagal - mengembalikan cadangan" >&2
    mv "${TARGET}.wrg-orig-v4" "$TARGET"
    RC=1
  fi
done

# ============================================================
# TAP V5 (2026-12-01) — versi WA Web live, bukan konstanta bawaan Baileys.
# Sejak 1 Des 2026 ±07.15 WIB WhatsApp menolak (405 "Connection Failure",
# client_too_old) versi yang ditanam Baileys; gateway & `channels login` gagal
# total, bahkan sesi baru tanpa kredensial. V5 membungkus
# fetchLatestBaileysVersion di session.runtime-*.mjs supaya memakai
# fetchLatestWaWebVersion() (web.whatsapp.com) dan jatuh ke versi Baileys bila
# gagal. Hapus bila rilis Baileys/openclaw sudah memperbaikinya.
# ============================================================
SENTINEL5="WRG_MONITOR_TAP_V5_LIVE_WA_VERSION"
while IFS= read -r TARGET; do
  [ -n "$TARGET" ] || continue
  case "$TARGET" in *.wrg-orig*) continue ;; esac
  SHORT="${TARGET#$HOME/}"
  if grep -q "$SENTINEL5" "$TARGET"; then
    echo "v Tap V5 sudah ada: $SHORT"
    continue
  fi
  grep -q 'fetchLatestBaileysVersion, ' "$TARGET" || continue
  echo "-> Menambal V5: $SHORT"
  cp "$TARGET" "${TARGET}.wrg-orig-v5"
  python3 - "$TARGET" <<'WRG_TAP5_PY'
import re, sys
path = sys.argv[1]
src = open(path).read()
m = re.search(r'^import \{([^}]*)\bfetchLatestBaileysVersion, ([^}]*)\} from "baileys";\n', src, re.M)
if not m or "fetchLatestWaWebVersion" in m.group(0):
    sys.exit("import baileys dengan fetchLatestBaileysVersion tidak ditemukan — tambal V5 manual")
imp = m.group(0).replace("fetchLatestBaileysVersion, ", "fetchLatestBaileysVersion as _wrgFetchBaileysVersion, fetchLatestWaWebVersion as _wrgFetchWaWebVersion, ", 1)
wrap = (
    "/* WRG_MONITOR_TAP_V5_LIVE_WA_VERSION (2026-12-01) — WhatsApp menolak (405) versi WA Web bawaan Baileys sejak 1 Des 07.15 WIB.\n"
    "   Pakai versi live dari web.whatsapp.com; jatuh ke versi Baileys bila gagal. Hapus bila Baileys rilis perbaikan. */\n"
    "async function fetchLatestBaileysVersion(...args) {\n"
    "\ttry { const r = await _wrgFetchWaWebVersion({}); if (r && Array.isArray(r.version) && r.isLatest !== false) return r; } catch (_e) {}\n"
    "\treturn await _wrgFetchBaileysVersion(...args);\n"
    "}\n"
)
src = src.replace(m.group(0), imp + wrap, 1)
open(path, "w").write(src)
print("patch V5 applied")
WRG_TAP5_PY
  if grep -q "$SENTINEL5" "$TARGET" && node --check "$TARGET" >/dev/null 2>&1; then
    echo "   v V5 terpasang & sintaks valid"
  else
    echo "   x verifikasi V5 gagal - mengembalikan cadangan" >&2
    mv "${TARGET}.wrg-orig-v5" "$TARGET"
    RC=1
  fi
done < <(
  ls -1 "$HOME"/.openclaw/npm/projects/*/node_modules/@openclaw/whatsapp/dist/.setup/session.runtime-*.mjs 2>/dev/null || true
)

# ============================================================
# TAP V6 (2026-12-14) — nama grup (subject) ikut ditulis ke capture.
# inbound.groupSubject sudah diambil openclaw dari metadata grup Baileys, tapi
# V1/V4 tak menuliskannya → grup yang sesi agennya tak pernah terbuka tampil
# sebagai JID angka di dashboard. V6 menambah field group_subject di V1 & V4;
# wrg-os (/webhooks/wa) menyimpannya ke wa_group_subject (migrasi 349).
# Butuh V1 (dan V4 bila ada) terpasang lebih dulu.
# ============================================================
SENTINEL6="WRG_MONITOR_TAP_V6_GROUP_SUBJECT"
for TARGET in "${CANDIDATES[@]}"; do
  SHORT="${TARGET#$HOME/}"
  if grep -q "$SENTINEL6" "$TARGET"; then
    echo "v Tap V6 sudah ada: $SHORT"
    continue
  fi
  echo "-> Menambal V6: $SHORT"
  cp "$TARGET" "${TARGET}.wrg-orig-v6"
  python3 - "$TARGET" <<'WRG_TAP6_PY'
import sys
path = sys.argv[1]
src = open(path).read()
add = "group_subject: inbound.groupSubject ?? null, /* WRG_MONITOR_TAP_V6_GROUP_SUBJECT */ "
v1 = "\t\t\t\tsender_name: msg.pushName ?? null,\n"
if src.count(v1) != 1:
    sys.exit("jangkar V1 'sender_name: msg.pushName ?? null,' tidak tunggal — tambal V6 manual")
src = src.replace(v1, "\t\t\t\tsender_name: msg.pushName ?? null, " + add.rstrip() + "\n", 1)
v4 = "sender: _gid, sender_name: msg.pushName ?? null, to: self.e164 ?? \"me\",\n"
if src.count(v4) == 1:
    src = src.replace(v4, "sender: _gid, sender_name: msg.pushName ?? null, " + add + "to: self.e164 ?? \"me\",\n", 1)
open(path, "w").write(src)
print("patch V6 applied")
WRG_TAP6_PY
  if grep -q "$SENTINEL6" "$TARGET" && node --check "$TARGET" >/dev/null 2>&1; then
    echo "   v V6 terpasang & sintaks valid"
  else
    echo "   x verifikasi V6 gagal - mengembalikan cadangan" >&2
    mv "${TARGET}.wrg-orig-v6" "$TARGET"
    RC=1
  fi
done

[ "$RC" -eq 0 ] || exit "$RC"

cat <<'WRG_HINT'

Restart gateway supaya plugin dimuat ulang (gateway dijalankan launchd,
LaunchAgent ai.openclaw.gateway — JANGAN kill+nohup, nanti dua instans):
  launchctl kickstart -k gui/$(id -u)/ai.openclaw.gateway

Verifikasi:
  grep "Listening for WhatsApp inbound" ~/Library/Logs/openclaw/gateway.log | tail -1
  grep "WRG_TAP3" ~/Library/Logs/openclaw/gateway.log | tail   # stub dekripsi yang dilewati V3
  grep "WRG_TAP4" ~/Library/Logs/openclaw/gateway.log | tail   # tumpukan offline yang ditulis V4
  grep -h group_subject ~/.openclaw/tmp/wrg-monitor/messages/$(date -u +%F)/*.jsonl | tail -1   # V6
  ls -lt ~/.openclaw/tmp/wrg-monitor/messages/$(date -u +%F)/ | head -3

Baris "Listening" harus berbunyi "DM + all groups". Kalau "DM + N configured
group", grup lain tidak diaktifkan untuk agen - lihat channels.whatsapp.groups
di ~/.openclaw/openclaw.json (entri "*" = semua grup).
WRG_HINT
