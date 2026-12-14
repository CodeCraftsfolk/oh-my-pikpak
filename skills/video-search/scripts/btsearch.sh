#!/usr/bin/env sh
# Search BT/magnet video index metadata via curl + OS-native JS/Perl.
# Zero Python/Node installation required on macOS/Linux (uses node, perl JSON::PP, or macOS osascript).
# Exit codes: 0 ok (even with zero hits), 2 invalid input or network/API/partial failure.

set -eu

DEFAULT_BASE="${BTBIRD_BASE:-https://www.btbird221101.link}"
UA="Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/152.0.0.0 Safari/537.36"
MAX_LIMIT=50

export RE_CJK='[一-鿿]+'
export RE_RES_2160='(2160[pi]|4k(?!\s*(修复|修複|修複版|remaster))(?![a-z])|uhd|ultrahd)'
export RE_RES_1080='(1080[pi]|fhd|蓝光1080)'
export RE_RES_720='(720[pi]|hd720)'
export RE_RES_480='(480p|360p)'
export RE_RESTORATION='4k[\s._-]*(修复|修複|restor|remaster)'
export RE_BAD_SOURCE='(枪版|抢先版|\bts\b|\btc\b|\bcam\b|hdts|hdtc|预告|片花|花絮|sample|访谈)'
export RE_EPISODE_TOKEN='(第\s*\d{1,3}\s*[集话話]|[Ee][Pp]?\d{1,3}(?!\d)|\bS\d{1,2}E\d{1,3}\b|\b\d{1,3}\s*[-~]\s*\d{1,3}\b|全\s*\d{1,3}\s*[集话話]|合集|季)'
export RE_YEAR='(19[3-9]\d|20[0-4]\d)'
export RE_ADULT='(国产av|\bav\b|无码|無碼|有码|有碼|色情|情色|做爱|做愛|口交|肛交|自慰|淫|骚|騷|裸聊|censored|uncensored|jav|xxx|porn|milf|hentai|91制片|麻豆|swag|onlyfans|fc2|caribbeancom|heyzo|一本道|痴汉|癡漢|巨乳|肉便器|调教|調教|约炮|約炮)'
export RE_UNSAFE_ADULT='(萝莉|蘿莉|幼女|未成年|小学生|初中生|儿童色情|child\s*porn|cp\b|迷奸|迷姦|强奸|強姦|强迫|強迫|偷拍|盗摄|盜攝|hidden\s*cam|revenge\s*porn|兽交|獸交|bestiality)'

usage() {
  cat <<'EOF'
Usage: btsearch.sh <query> [options]

Options:
  -n, --top <int>          Max results to output (default: 12)
      --pages <int>        Pages to fetch, 50 items/page (default: 2)
      --type <kind>        movie | tv | any (default: any)
      --quality <res>      4k | 1080p | 720p | any (default: any)
      --min-gb <num>       Minimum size in GiB (default: 0)
      --max-gb <num>       Maximum size in GiB, 0 = no limit (default: 0)
      --year <YYYY>        Preferred release year
      --loose              Keep weak title matches (coverage < 0.5)
      --adult              Include adult-labeled entries (unsafe content still blocked)
      --show-files         Preview up to 4 file names in text output
      --json               Output structured JSON
      --base <url>         Override site root HTTPS URL (or set BTBIRD_BASE)
  -h, --help               Show this help and exit
EOF
}

report_error() {
  _msg="$1"
  _code="$2"
  if [ "$JSON_MODE" -eq 1 ]; then
    ERR_MSG="$_msg"
    export ERR_MSG
    _escaped="$(awk 'BEGIN { s = ENVIRON["ERR_MSG"]; gsub(/\\/, "\\\\", s); gsub(/"/, "\\\"", s); gsub(/\t/, "\\t", s); gsub(/\r/, "\\r", s); gsub(/\n/, "\\n", s); printf "%s", s }')"
    printf '{\n  "error": {\n    "code": "%s",\n    "message": "%s"\n  },\n  "results": []\n}\n' "$_code" "$_escaped"
  else
    printf '[btsearch] %s\n' "$_msg" >&2
  fi
  return 2
}

is_pos_int() {
  case "$1" in ''|*[!0-9]*|0*) return 1 ;; *) return 0 ;; esac
}

is_nonneg_num() {
  awk -v v="$1" 'BEGIN { exit !(v ~ /^([0-9]+([.][0-9]+)?|[.][0-9]+)$/) }'
}

validate_base_url() {
  _raw="$1"
  [ -z "$(printf '%s' "$_raw" | LC_ALL=C tr -cd '\000-\040\177\\')" ] || return 1
  case "$_raw" in https://*) ;; *) return 1 ;; esac
  _rest="${_raw#https://}"
  case "$_rest" in */) _rest="${_rest%/}" ;; esac
  [ -n "$_rest" ] || return 1
  case "$_rest" in */*|*@*|*\?*|*#*) return 1 ;; esac

  _host="$_rest"
  _port=""
  case "$_rest" in
    \[*\]:*)
      _host="${_rest%%]:*}]"
      _port="${_rest##*:}"
      ;;
    \[*\]) ;;
    *:*)
      _host="${_rest%%:*}"
      _port="${_rest#*:}"
      case "$_port" in *:*) return 1 ;; esac
      ;;
  esac
  if [ -n "$_port" ]; then
    is_pos_int "$_port" || return 1
    [ "$_port" -le 65535 ] 2>/dev/null || return 1
  fi
  case "$_host" in
    \[*\])
      _ip="${_host#\[}"; _ip="${_ip%\]}"
      awk -v h="$_ip" 'BEGIN { exit !(h ~ /^[0-9A-Fa-f:.]+$/ && index(h, ":") > 0) }' || return 1
      ;;
    *)
      awk -v h="$_host" 'BEGIN { exit !(h ~ /^[A-Za-z0-9.-]+$/ && h !~ /^\./ && h !~ /\.$/ && h !~ /\.\./) }' || return 1
      ;;
  esac
  BASE_CLEAN="https://$_rest"
  BIZ_ID="$_rest"
}

JSON_MODE=0
for _arg in "$@"; do
  [ "$_arg" = "--json" ] && { JSON_MODE=1; break; }
done

QUERY=""; QUERY_SET=0; TOP=12; PAGES=2; WANT_TYPE="any"; WANT_QUALITY="any"
MIN_GB="0"; MAX_GB="0"; YEAR_ARG=""; LOOSE=0; ADULT_MODE=0; SHOW_FILES=0; BASE_RAW="$DEFAULT_BASE"

need_val() {
  [ "$1" -ge 2 ] || { report_error "参数 $2 缺少值。" "invalid_arguments"; exit 2; }
}

while [ "$#" -gt 0 ]; do
  case "$1" in
    -h|--help) usage; exit 0 ;;
    -n|--top) need_val "$#" "$1"; TOP="$2"; shift 2 ;;
    --top=*) TOP="${1#*=}"; shift ;;
    --pages) need_val "$#" "$1"; PAGES="$2"; shift 2 ;;
    --pages=*) PAGES="${1#*=}"; shift ;;
    --type) need_val "$#" "$1"; WANT_TYPE="$2"; shift 2 ;;
    --type=*) WANT_TYPE="${1#*=}"; shift ;;
    --quality) need_val "$#" "$1"; WANT_QUALITY="$2"; shift 2 ;;
    --quality=*) WANT_QUALITY="${1#*=}"; shift ;;
    --min-gb) need_val "$#" "$1"; MIN_GB="$2"; shift 2 ;;
    --min-gb=*) MIN_GB="${1#*=}"; shift ;;
    --max-gb) need_val "$#" "$1"; MAX_GB="$2"; shift 2 ;;
    --max-gb=*) MAX_GB="${1#*=}"; shift ;;
    --year) need_val "$#" "$1"; YEAR_ARG="$2"; shift 2 ;;
    --year=*) YEAR_ARG="${1#*=}"; shift ;;
    --base) need_val "$#" "$1"; BASE_RAW="$2"; shift 2 ;;
    --base=*) BASE_RAW="${1#*=}"; shift ;;
    --loose) LOOSE=1; shift ;;
    --adult) ADULT_MODE=1; shift ;;
    --show-files) SHOW_FILES=1; shift ;;
    --json) JSON_MODE=1; shift ;;
    --)
      shift
      while [ "$#" -gt 0 ]; do
        [ "$QUERY_SET" -eq 0 ] || { report_error "多余的位置参数: $1" "invalid_arguments"; exit 2; }
        QUERY="$1"; QUERY_SET=1; shift
      done
      ;;
    -*) report_error "未知参数: $1" "invalid_arguments"; exit 2 ;;
    *)
      [ "$QUERY_SET" -eq 0 ] || { report_error "多余的位置参数: $1" "invalid_arguments"; exit 2; }
      QUERY="$1"; QUERY_SET=1; shift
      ;;
  esac
done

RAW_Q="$QUERY"
export RAW_Q
_trimmed_q="$(awk 'BEGIN { s = ENVIRON["RAW_Q"]; sub(/^[ \t\r\n]+/, "", s); sub(/[ \t\r\n]+$/, "", s); printf "%s", s }')"
if [ "$QUERY_SET" -eq 0 ] || [ -z "$_trimmed_q" ]; then
  report_error "query 不能为空。" "invalid_arguments"; exit 2
fi
if ! is_pos_int "$TOP" || ! is_pos_int "$PAGES"; then
  report_error "--top 和 --pages 必须是正整数。" "invalid_arguments"; exit 2
fi
case "$WANT_TYPE" in movie|tv|any) ;; *) report_error "--type 必须是 movie、tv 或 any。" "invalid_arguments"; exit 2 ;; esac
case "$WANT_QUALITY" in 4k|1080p|720p|any) ;; *) report_error "--quality 必须是 4k、1080p、720p 或 any。" "invalid_arguments"; exit 2 ;; esac
if ! is_nonneg_num "$MIN_GB" || ! is_nonneg_num "$MAX_GB"; then
  report_error "--min-gb 和 --max-gb 必须是有限非负数。" "invalid_arguments"; exit 2
fi
if awk -v min="$MIN_GB" -v max="$MAX_GB" 'BEGIN { exit !(max > 0 && max < min) }'; then
  report_error "--max-gb 不能小于 --min-gb（0 表示不设上限）。" "invalid_arguments"; exit 2
fi
BASE_CLEAN=""; BIZ_ID=""
if ! validate_base_url "$BASE_RAW"; then
  report_error "--base/BTBIRD_BASE 必须是 HTTPS 站点根地址，不含凭据、路径、查询或片段。" "invalid_arguments"; exit 2
fi

if ! command -v curl >/dev/null 2>&1; then
  report_error "系统缺少 curl 命令，无法发起 HTTPS 搜索请求。" "missing_runtime"; exit 2
fi

has_engine() {
  case "$1" in
    node) command -v node >/dev/null 2>&1 ;;
    perl) command -v perl >/dev/null 2>&1 && perl -MJSON::PP -MEncode -e 1 2>/dev/null ;;
    osascript) [ "$(uname -s)" = "Darwin" ] && command -v osascript >/dev/null 2>&1 ;;
    *) return 1 ;;
  esac
}

detect_engine() {
  if [ -n "${BTSEARCH_ENGINE:-}" ]; then
    has_engine "$BTSEARCH_ENGINE" && { printf '%s' "$BTSEARCH_ENGINE"; return 0; }
    return 1
  fi
  for _e in node perl osascript; do
    has_engine "$_e" && { printf '%s' "$_e"; return 0; }
  done
  return 1
}

ENGINE=""
if ! ENGINE="$(detect_engine)"; then
  report_error "未找到可用的系统 JSON 处理工具（需要 node、perl JSON::PP 或 macOS osascript）。" "missing_runtime"; exit 2
fi

TMPDIR_WORK="$(mktemp -d "${TMPDIR:-/tmp}/btsearch.XXXXXX")"
trap 'rm -rf "$TMPDIR_WORK"' EXIT INT TERM

write_js_core() {
  cat <<'EOF'
const RE_CJK = new RegExp(envGet("RE_CJK"), "g");
const RE_RES_2160 = new RegExp(envGet("RE_RES_2160"), "i");
const RE_RES_1080 = new RegExp(envGet("RE_RES_1080"), "i");
const RE_RES_720 = new RegExp(envGet("RE_RES_720"), "i");
const RE_RES_480 = new RegExp(envGet("RE_RES_480"), "i");
const RE_RESTORATION = new RegExp(envGet("RE_RESTORATION"), "ig");
const RE_BAD_SOURCE = new RegExp(envGet("RE_BAD_SOURCE"), "i");
const RE_EPISODE_TOKEN = new RegExp(envGet("RE_EPISODE_TOKEN"), "i");
const RE_YEAR = new RegExp(envGet("RE_YEAR"));
const RE_ADULT = new RegExp(envGet("RE_ADULT"), "i");
const RE_UNSAFE_ADULT = new RegExp(envGet("RE_UNSAFE_ADULT"), "i");
const GB = 1073741824;

function round2(n) { return Math.round(n * 100) / 100; }
function escRe(s) { return s.replace(/[.*+?^${}()|[\]\\]/g, "\\$&"); }
function numVal(v) {
  if (typeof v === "number" && isFinite(v)) return v;
  if (typeof v === "string" && v.trim() !== "") { const n = Number(v); return isFinite(n) ? n : 0; }
  return 0;
}

function tokenize(q, yearArg) {
  const raw = (q.match(/[A-Za-z0-9]+/g) || []).concat(q.match(RE_CJK) || []);
  let wantYear = yearArg || "";
  const tokens = [];
  for (let i = 0; i < raw.length; i++) {
    const low = raw[i].toLowerCase();
    if (!wantYear && /^(19[3-9]\d|20[0-4]\d)$/.test(low)) { wantYear = low; continue; }
    tokens.push(low);
  }
  const finalTokens = tokens.length ? tokens : raw.map(function (t) { return t.toLowerCase(); });
  let longest = "";
  for (let i = 0; i < finalTokens.length; i++) if (finalTokens[i].length > longest.length) longest = finalTokens[i];
  return { tokens: finalTokens, wantYear: wantYear, longest: longest };
}

function resolutionOf(text) {
  const c = text.replace(RE_RESTORATION, " ");
  if (RE_RES_2160.test(c)) return 2160;
  if (RE_RES_1080.test(c)) return 1080;
  if (RE_RES_720.test(c)) return 720;
  if (RE_RES_480.test(c)) return 480;
  return 0;
}

function titleMatch(name, tokens) {
  if (!tokens.length) return 1.0;
  const low = name.toLowerCase();
  let hit = 0;
  for (let i = 0; i < tokens.length; i++) {
    const t = tokens[i];
    if (/^\d{1,2}$/.test(t)) { if (new RegExp("(?<!\\d)" + escRe(t) + "(?!\\d)").test(low)) hit++; }
    else if (low.indexOf(t) !== -1) hit++;
  }
  return hit / tokens.length;
}

function runOp(op, args) {
  if (op === "query-meta") {
    const meta = tokenize(envGet("BT_QUERY"), envGet("BT_YEAR"));
    writeOut(meta.tokens.length + "\n" + meta.longest + "\n");
    return 0;
  }
  if (op === "encode-req") {
    const payload = { biz_id: envGet("BT_BIZ_ID"), limit: Number(envGet("BT_LIMIT")), words: envGet("BT_WORDS") };
    const off = envGet("BT_OFFSET");
    if (off) payload.offset = off;
    writeFileUtf8(args[0], JSON.stringify(payload));
    return 0;
  }
  if (op === "check-page") {
    let data;
    try { data = JSON.parse(readFileUtf8(args[0])); } catch (e) { writeOut("ERR\nAPI 返回无效 JSON。\n"); return 1; }
    if (!data || typeof data !== "object" || Array.isArray(data)) { writeOut("ERR\nAPI 返回格式错误：应为 JSON 对象。\n"); return 1; }
    if (data.error) { writeOut("ERR\nAPI 报错: " + String(data.error_description || data.error) + "\n"); return 1; }
    if (data.bts !== undefined && data.bts !== null && (!Array.isArray(data.bts) || data.bts.some(function (x) { return !x || typeof x !== "object" || Array.isArray(x); }))) {
      writeOut("ERR\nAPI 返回格式错误：bts 应为对象列表。\n"); return 1;
    }
    let totalCount = 0;
    if (data.total_count !== undefined && data.total_count !== null) {
      if (typeof data.total_count !== "number" || !isFinite(data.total_count) || Math.floor(data.total_count) !== data.total_count || data.total_count < 0) {
        writeOut("ERR\nAPI 返回格式错误：total_count 应为非负整数。\n"); return 1;
      }
      totalCount = data.total_count;
    }
    let nextOffset = "";
    if (data.next_offset !== undefined && data.next_offset !== null) {
      if (typeof data.next_offset !== "string") { writeOut("ERR\nAPI 返回格式错误：next_offset 应为字符串。\n"); return 1; }
      nextOffset = data.next_offset;
    }
    const bts = data.bts || [];
    let validCount = 0;
    for (let i = 0; i < bts.length; i++) if (typeof bts[i].info_hash === "string" && /^[0-9a-fA-F]{40}$/.test(bts[i].info_hash)) validCount++;
    writeOut("OK\n" + totalCount + "\n" + bts.length + "\n" + validCount + "\n" + nextOffset + "\n");
    return 0;
  }
  if (op === "process") {
    const query = envGet("BT_QUERY"), searchWords = envGet("BT_SEARCH_WORDS"), yearArg = envGet("BT_YEAR");
    const wantType = envGet("BT_TYPE"), wantQuality = envGet("BT_QUALITY");
    const minGb = Number(envGet("BT_MIN_GB")), maxGb = Number(envGet("BT_MAX_GB")), topN = Number(envGet("BT_TOP"));
    const loose = envGet("BT_LOOSE") === "1", adultMode = envGet("BT_ADULT") === "1";
    const jsonMode = envGet("BT_JSON") === "1", showFiles = envGet("BT_SHOW_FILES") === "1";
    const workDir = args[0], warnPath = args[1], prefix = args[2], pageCount = Number(args[3]);
    const warnRaw = readFileUtf8(warnPath);
    const warnings = warnRaw ? warnRaw.split(/\r?\n/).filter(function (l) { return l.length > 0; }) : [];
    const meta = tokenize(query, yearArg), tokens = meta.tokens, wantYear = meta.wantYear;
    const wantRes = { "4k": 2160, "1080p": 1080, "720p": 720, "any": 0 }[wantQuality] || 0;
    const baseBonus = { 2160: 16, 1080: 14, 720: 6, 480: -6, 0: 0 };
    const seen = Object.create(null), recs = [];
    let totalCount = 0, droppedAdult = 0, droppedUnsafe = 0, droppedWeak = 0;

    for (let p = 0; p < pageCount; p++) {
      const data = JSON.parse(readFileUtf8(workDir + "/p_" + prefix + "_" + p + ".json"));
      if (typeof data.total_count === "number") totalCount = data.total_count;
      const bts = data.bts || [];
      for (let i = 0; i < bts.length; i++) {
        const item = bts[i], rawHash = item.info_hash;
        if (typeof rawHash !== "string" || !/^[0-9a-fA-F]{40}$/.test(rawHash)) continue;
        const hash = rawHash.toUpperCase();
        if (seen[hash]) continue;
        seen[hash] = true;

        const name = typeof item.name === "string" ? item.name : "";
        const subRaw = Array.isArray(item.sub_files) ? item.sub_files : [], sub8 = [];
        for (let j = 0; j < subRaw.length && j < 8; j++) sub8.push(subRaw[j] && typeof subRaw[j].file_path === "string" ? subRaw[j].file_path : "");
        const blob = name + " " + sub8.join(" ");

        if (RE_UNSAFE_ADULT.test(blob)) { droppedUnsafe++; continue; }
        if (RE_ADULT.test(blob) && !adultMode) { droppedAdult++; continue; }
        const coverage = round2(titleMatch(name, tokens));
        if (!loose && coverage < 0.5) { droppedWeak++; continue; }
        const sizeGb = round2(numVal(item.file_size) / GB);
        if ((minGb > 0 && sizeGb < minGb) || (maxGb > 0 && sizeGb > maxGb)) continue;

        const fileNum = Math.floor(numVal(item.file_num)), hotScore = numVal(item.hot_score);
        const recordTime = typeof item.record_time === "string" ? item.record_time : "";
        const res = resolutionOf(blob), ym = name.match(RE_YEAR), itemYear = ym ? ym[1] : "";
        const hasEp = RE_EPISODE_TOKEN.test(name);
        let s = coverage * 45 + (coverage < 0.5 ? -25 : 0);
        if (wantYear) s += name.indexOf(wantYear) !== -1 ? 12 : (itemYear && itemYear !== wantYear ? -15 : 0);
        s += wantRes ? (res >= wantRes ? 25 : (res > 0 ? -10 : -4)) : (baseBonus[res] || 0);
        s += 8 * Math.log10(Math.max(0, hotScore) + 1);
        if (wantType === "tv") s += (hasEp || fileNum >= 2) ? 10 : -12;
        else if (wantType === "movie" && hasEp && fileNum >= 2) s -= 12;
        if (RE_BAD_SOURCE.test(name)) s -= 35;

        recs.push({
          info_hash: hash, name: name, magnet: "magnet:?xt=urn:btih:" + hash,
          size_gb: sizeGb, file_num: fileNum, record_time: recordTime, hot_score: hotScore,
          resolution: res, coverage: coverage, score: round2(s), sub_files: sub8.slice(0, 6)
        });
      }
    }

    recs.sort(function (a, b) { return (b.score - a.score) || (b.hot_score - a.hot_score); });
    const rows = recs.slice(0, topN);

    if (jsonMode) {
      const out = {
        query: query, search_words: searchWords, adult_mode: adultMode, total_count: totalCount,
        filtered_adult: droppedAdult, filtered_unsafe: droppedUnsafe, filtered_weak: droppedWeak,
        results: rows, partial: warnings.length > 0, warnings: warnings
      };
      if (warnings.length > 0) out.error = { code: "partial_search", message: "部分分页失败或游标重复；结果不完整。" };
      writeOut(JSON.stringify(out, null, 2) + "\n");
    } else {
      let note = "已去重排序 " + recs.length + " 条";
      if (droppedAdult) note += "，过滤成人内容 " + droppedAdult + " 条";
      if (droppedUnsafe) note += "，过滤不安全成人内容 " + droppedUnsafe + " 条";
      if (droppedWeak) note += "，剔除弱相关 " + droppedWeak + " 条";
      if (warnings.length) note += "，分页中断，仅显示部分结果";
      const head = '查询: "' + query + '"' + (searchWords !== query.trim() ? '  →  检索词 "' + searchWords + '"' : "");
      if (!rows.length) {
        writeOut(head + "\n" + note + "；已取得结果中无可用条目。\n换个说法再试：用原名或英文名、去掉年份、只保留核心片名。\n");
      } else {
        const lines = [head + "   索引命中 " + totalCount + " 条，" + note, "说明：分辨率均为名称标记，未经媒体核验；索引热度不代表做种数或可下载性。", ""];
        for (let i = 0; i < rows.length; i++) {
          const r = rows[i];
          lines.push("[" + (i + 1) + "] " + r.name.slice(0, 110));
          lines.push("    " + (r.resolution ? r.resolution + "p 标记" : "分辨率未标注") + " | " + r.size_gb + " GB | " + r.file_num + " 文件 | 收录 " + r.record_time + " | 索引热度 " + r.hot_score + " | 评分 " + r.score);
          lines.push("    " + r.magnet);
          if (showFiles && r.sub_files.length) {
            lines.push("      文件名预览（可能截断，不保证完整）：");
            for (let k = 0; k < r.sub_files.length && k < 4; k++) lines.push("      · " + r.sub_files[k].slice(0, 96));
          }
          lines.push("");
        }
        writeOut(lines.join("\n") + "\n");
      }
    }
    return 0;
  }
  return 1;
}
EOF
}

write_node_driver() {
  cat > "$TMPDIR_WORK/driver.js" <<'EOF'
const fs = require("fs");
function envGet(k) { return process.env[k] || ""; }
function readFileUtf8(p) { return fs.readFileSync(p, "utf8"); }
function writeFileUtf8(p, s) { fs.writeFileSync(p, s, "utf8"); }
function writeOut(s) { process.stdout.write(s); }
EOF
  write_js_core >> "$TMPDIR_WORK/driver.js"
  cat >> "$TMPDIR_WORK/driver.js" <<'EOF'
process.exit(runOp(process.argv[2], process.argv.slice(3)));
EOF
}

write_jxa_driver() {
  cat > "$TMPDIR_WORK/driver.jxa" <<'EOF'
ObjC.import("Foundation"); ObjC.import("stdlib");
const _env = $.NSProcessInfo.processInfo.environment;
function envGet(k) { const v = _env.objectForKey(k); return v ? ObjC.unwrap(v) : ""; }
function readFileUtf8(p) { const s = $.NSString.stringWithContentsOfFileEncodingError(p, $.NSUTF8StringEncoding, null); return s ? ObjC.unwrap(s) : ""; }
function writeFileUtf8(p, s) { $.NSString.alloc.initWithUTF8String(s).writeToFileAtomicallyEncodingError(p, true, $.NSUTF8StringEncoding, null); }
function writeOut(s) { $.NSFileHandle.fileHandleWithStandardOutput.writeData($.NSString.alloc.initWithUTF8String(s).dataUsingEncoding($.NSUTF8StringEncoding)); }
EOF
  write_js_core >> "$TMPDIR_WORK/driver.jxa"
  cat >> "$TMPDIR_WORK/driver.jxa" <<'EOF'
function run(argv) { $.exit(runOp(argv[0], argv.slice(1))); }
EOF
}

write_perl_driver() {
  cat > "$TMPDIR_WORK/driver.pl" <<'EOF'
use strict; use warnings; use utf8;
use Encode qw(decode encode);
use JSON::PP qw(decode_json encode_json);
use POSIX qw(floor);

my $RE_CJK = decode("UTF-8", $ENV{RE_CJK});
my $RE_RES_2160 = decode("UTF-8", $ENV{RE_RES_2160});
my $RE_RES_1080 = decode("UTF-8", $ENV{RE_RES_1080});
my $RE_RES_720 = decode("UTF-8", $ENV{RE_RES_720});
my $RE_RES_480 = decode("UTF-8", $ENV{RE_RES_480});
my $RE_RESTORATION = decode("UTF-8", $ENV{RE_RESTORATION});
my $RE_BAD_SOURCE = decode("UTF-8", $ENV{RE_BAD_SOURCE});
my $RE_EPISODE_TOKEN = decode("UTF-8", $ENV{RE_EPISODE_TOKEN});
my $RE_YEAR = decode("UTF-8", $ENV{RE_YEAR});
my $RE_ADULT = decode("UTF-8", $ENV{RE_ADULT});
my $RE_UNSAFE_ADULT = decode("UTF-8", $ENV{RE_UNSAFE_ADULT});
my $GB = 1073741824;

sub slurp { open my $fh, '<:raw', $_[0] or die $!; local $/; my $r = <$fh>; close $fh; defined($r) ? $r : ''; }
sub round2 { floor($_[0] * 100 + 0.5) / 100; }
sub numval { my $v = $_[0]; return 0 if !defined($v) || ref($v); return ($v =~ /\A\s*[+-]?(?:\d+(?:\.\d*)?|\.\d+)(?:[eE][+-]?\d+)?\s*\z/) ? $v + 0 : 0; }

sub tokenize {
  my ($q, $y) = @_;
  my @raw = (($q =~ /([A-Za-z0-9]+)/g), ($q =~ /($RE_CJK)/g));
  my $wy = $y // '';
  my @tokens;
  for my $t (@raw) {
    my $low = lc($t);
    if ($wy eq '' && $low =~ /\A(19[3-9]\d|20[0-4]\d)\z/) { $wy = $low; next; }
    push @tokens, $low;
  }
  @tokens = map { lc($_) } @raw unless @tokens;
  my $longest = '';
  for (@tokens) { $longest = $_ if length($_) > length($longest); }
  return (\@tokens, $wy, $longest);
}

sub resolution_of {
  my $c = $_[0]; $c =~ s/$RE_RESTORATION/ /ig;
  return 2160 if $c =~ /$RE_RES_2160/i; return 1080 if $c =~ /$RE_RES_1080/i;
  return 720 if $c =~ /$RE_RES_720/i; return 480 if $c =~ /$RE_RES_480/i;
  return 0;
}

sub title_match {
  my ($name, $tokens) = @_;
  return 1.0 unless @$tokens;
  my ($low, $hit) = (lc($name), 0);
  for my $t (@$tokens) {
    if ($t =~ /\A\d{1,2}\z/) { my $qt = quotemeta($t); $hit++ if $low =~ /(?<!\d)$qt(?!\d)/; }
    else { $hit++ if index($low, $t) != -1; }
  }
  return $hit / scalar(@$tokens);
}

my $op = shift @ARGV;
if ($op eq 'query-meta') {
  my ($tokens, $_wy, $longest) = tokenize(decode("UTF-8", $ENV{BT_QUERY} // ''), decode("UTF-8", $ENV{BT_YEAR} // ''));
  print encode("UTF-8", scalar(@$tokens) . "\n$longest\n");
  exit 0;
}
if ($op eq 'encode-req') {
  my %p = (biz_id => decode("UTF-8", $ENV{BT_BIZ_ID} // ''), limit => int($ENV{BT_LIMIT} // 50), words => decode("UTF-8", $ENV{BT_WORDS} // ''));
  my $off = decode("UTF-8", $ENV{BT_OFFSET} // '');
  $p{offset} = $off if $off ne '';
  open my $fh, '>:raw', $ARGV[0] or die $!; print {$fh} encode_json(\%p); close $fh;
  exit 0;
}
if ($op eq 'check-page') {
  my $d = eval { decode_json(slurp($ARGV[0])) };
  if ($@ || !defined $d) { print encode("UTF-8", "ERR\nAPI 返回无效 JSON。\n"); exit 1; }
  if (ref($d) ne 'HASH') { print encode("UTF-8", "ERR\nAPI 返回格式错误：应为 JSON 对象。\n"); exit 1; }
  if ($d->{error}) { print encode("UTF-8", "ERR\nAPI 报错: " . ($d->{error_description} || $d->{error}) . "\n"); exit 1; }
  if (defined $d->{bts} && (ref($d->{bts}) ne 'ARRAY' || grep { ref($_) ne 'HASH' } @{$d->{bts}})) {
    print encode("UTF-8", "ERR\nAPI 返回格式错误：bts 应为对象列表。\n"); exit 1;
  }
  my $tc = 0;
  if (defined $d->{total_count}) {
    if (ref($d->{total_count}) || $d->{total_count} !~ /\A\d+\z/) { print encode("UTF-8", "ERR\nAPI 返回格式错误：total_count 应为非负整数。\n"); exit 1; }
    $tc = int($d->{total_count});
  }
  my $no = '';
  if (defined $d->{next_offset}) {
    if (ref($d->{next_offset}) || JSON::PP::is_bool($d->{next_offset})) { print encode("UTF-8", "ERR\nAPI 返回格式错误：next_offset 应为字符串。\n"); exit 1; }
    $no = $d->{next_offset};
  }
  my $bts = $d->{bts} || [];
  my $vc = grep { defined($_->{info_hash}) && !ref($_->{info_hash}) && $_->{info_hash} =~ /\A[0-9a-fA-F]{40}\z/ } @$bts;
  print encode("UTF-8", "OK\n$tc\n" . scalar(@$bts) . "\n$vc\n$no\n");
  exit 0;
}
if ($op eq 'process') {
  my ($work_dir, $warn_path, $prefix, $page_count) = @ARGV;
  my $query = decode("UTF-8", $ENV{BT_QUERY} // '');
  my $search_words = decode("UTF-8", $ENV{BT_SEARCH_WORDS} // '');
  my $year_arg = decode("UTF-8", $ENV{BT_YEAR} // '');
  my ($want_type, $want_quality) = ($ENV{BT_TYPE} // 'any', $ENV{BT_QUALITY} // 'any');
  my ($min_gb, $max_gb, $top_n) = (($ENV{BT_MIN_GB} // 0) + 0, ($ENV{BT_MAX_GB} // 0) + 0, int($ENV{BT_TOP} // 12));
  my ($loose, $adult_mode, $json_mode, $show_files) = map { ($ENV{$_} // '0') eq '1' } qw(BT_LOOSE BT_ADULT BT_JSON BT_SHOW_FILES);
  my @warnings = grep { length($_) > 0 } split(/\r?\n/, decode("UTF-8", slurp($warn_path)));

  my ($tokens, $want_year) = tokenize($query, $year_arg);
  my $want_res = { '4k' => 2160, '1080p' => 1080, '720p' => 720, 'any' => 0 }->{$want_quality} // 0;
  my %base_bonus = (2160 => 16, 1080 => 14, 720 => 6, 480 => -6, 0 => 0);
  my (%seen, @recs);
  my ($total_count, $dropped_adult, $dropped_unsafe, $dropped_weak) = (0, 0, 0, 0);

  for my $p (0 .. int($page_count) - 1) {
    my $data = decode_json(slurp("$work_dir/p_${prefix}_${p}.json"));
    $total_count = int($data->{total_count}) if defined($data->{total_count}) && !ref($data->{total_count});
    for my $item (@{$data->{bts} || []}) {
      my $rh = $item->{info_hash};
      next unless defined($rh) && !ref($rh) && $rh =~ /\A[0-9a-fA-F]{40}\z/;
      my $hash = uc($rh);
      next if $seen{$hash}++;
      my $name = (defined($item->{name}) && !ref($item->{name})) ? $item->{name} : '';
      my $sub_raw = (ref($item->{sub_files}) eq 'ARRAY') ? $item->{sub_files} : [];
      my @sub8 = map { my $f = $sub_raw->[$_]; (ref($f) eq 'HASH' && defined($f->{file_path}) && !ref($f->{file_path})) ? $f->{file_path} : '' } (0 .. ($#$sub_raw < 7 ? $#$sub_raw : 7));
      my $blob = $name . ' ' . join(' ', @sub8);

      if ($blob =~ /$RE_UNSAFE_ADULT/i) { $dropped_unsafe++; next; }
      if ($blob =~ /$RE_ADULT/i && !$adult_mode) { $dropped_adult++; next; }
      my $coverage = round2(title_match($name, $tokens));
      if (!$loose && $coverage < 0.5) { $dropped_weak++; next; }
      my $size_gb = round2(numval($item->{file_size}) / $GB);
      next if ($min_gb > 0 && $size_gb < $min_gb) || ($max_gb > 0 && $size_gb > $max_gb);

      my ($file_num, $hot_score) = (int(numval($item->{file_num})), numval($item->{hot_score}));
      my $record_time = (defined($item->{record_time}) && !ref($item->{record_time})) ? $item->{record_time} : '';
      my $res = resolution_of($blob);
      my $item_year = ($name =~ /$RE_YEAR/) ? $1 : '';
      my $has_ep = ($name =~ /$RE_EPISODE_TOKEN/i) ? 1 : 0;

      my $s = $coverage * 45 + ($coverage < 0.5 ? -25 : 0);
      if ($want_year ne '') { $s += (index($name, $want_year) != -1) ? 12 : (($item_year ne '' && $item_year ne $want_year) ? -15 : 0); }
      $s += $want_res ? (($res >= $want_res) ? 25 : (($res > 0) ? -10 : -4)) : ($base_bonus{$res} // 0);
      $s += 8 * (log(($hot_score > 0 ? $hot_score : 0) + 1) / log(10));
      if ($want_type eq 'tv') { $s += ($has_ep || $file_num >= 2) ? 10 : -12; }
      elsif ($want_type eq 'movie' && $has_ep && $file_num >= 2) { $s -= 12; }
      $s -= 35 if $name =~ /$RE_BAD_SOURCE/i;

      my @sub6 = @sub8[0 .. ($#sub8 < 5 ? $#sub8 : 5)];
      push @recs, {
        info_hash => $hash, name => $name, magnet => "magnet:?xt=urn:btih:$hash",
        size_gb => $size_gb, file_num => $file_num, record_time => $record_time,
        hot_score => $hot_score, resolution => $res, coverage => $coverage,
        score => round2($s), sub_files => \@sub6,
      };
    }
  }

  @recs = sort { ($b->{score} <=> $a->{score}) || ($b->{hot_score} <=> $a->{hot_score}) } @recs;
  my $lim = ($top_n < scalar(@recs)) ? $top_n : scalar(@recs);
  my @rows = $lim > 0 ? @recs[0 .. $lim - 1] : ();

  if ($json_mode) {
    my %out = (
      query => $query, search_words => $search_words,
      adult_mode => $adult_mode ? JSON::PP::true : JSON::PP::false,
      total_count => $total_count, filtered_adult => $dropped_adult,
      filtered_unsafe => $dropped_unsafe, filtered_weak => $dropped_weak,
      results => \@rows, partial => @warnings ? JSON::PP::true : JSON::PP::false,
      warnings => \@warnings,
    );
    $out{error} = { code => "partial_search", message => "部分分页失败或游标重复；结果不完整。" } if @warnings;
    print JSON::PP->new->utf8->pretty->canonical(0)->encode(\%out);
  } else {
    my $note = "已去重排序 " . scalar(@recs) . " 条";
    $note .= "，过滤成人内容 $dropped_adult 条" if $dropped_adult;
    $note .= "，过滤不安全成人内容 $dropped_unsafe 条" if $dropped_unsafe;
    $note .= "，剔除弱相关 $dropped_weak 条" if $dropped_weak;
    $note .= "，分页中断，仅显示部分结果" if @warnings;
    (my $qtrim = $query) =~ s/\A\s+|\s+\z//g;
    my $head = "查询: \"$query\"" . ($search_words ne $qtrim ? "  →  检索词 \"$search_words\"" : "");
    if (!@rows) {
      print encode("UTF-8", "$head\n$note；已取得结果中无可用条目。\n换个说法再试：用原名或英文名、去掉年份、只保留核心片名。\n");
    } else {
      my @lines = ("$head   索引命中 $total_count 条，$note", "说明：分辨率均为名称标记，未经媒体核验；索引热度不代表做种数或可下载性。", "");
      for my $i (0 .. $#rows) {
        my $r = $rows[$i];
        push @lines, "[" . ($i + 1) . "] " . substr($r->{name}, 0, 110);
        push @lines, "    " . ($r->{resolution} ? "$r->{resolution}p 标记" : "分辨率未标注") . " | $r->{size_gb} GB | $r->{file_num} 文件 | 收录 $r->{record_time} | 索引热度 $r->{hot_score} | 评分 $r->{score}";
        push @lines, "    $r->{magnet}";
        if ($show_files && @{$r->{sub_files}}) {
          push @lines, "      文件名预览（可能截断，不保证完整）：";
          my $mf = @{$r->{sub_files}} < 4 ? $#{$r->{sub_files}} : 3;
          push @lines, "      · " . substr($r->{sub_files}[$_], 0, 96) for (0 .. $mf);
        }
        push @lines, "";
      }
      print encode("UTF-8", join("\n", @lines) . "\n");
    }
  }
  exit 0;
}
exit 1;
EOF
}

case "$ENGINE" in
  node) write_node_driver ;;
  osascript) write_jxa_driver ;;
  perl) write_perl_driver ;;
esac

run_engine() {
  case "$ENGINE" in
    node) node "$TMPDIR_WORK/driver.js" "$@" ;;
    osascript) osascript -l JavaScript "$TMPDIR_WORK/driver.jxa" "$@" ;;
    perl) perl "$TMPDIR_WORK/driver.pl" "$@" ;;
  esac
}

is_tls_curl_exit() {
  case "$1" in 35|51|58|60|77|83|90|91) return 0 ;; *) return 1 ;; esac
}

fetch_page() {
  _words="$1"; _offset="$2"; _out_json="$3"
  _req_json="$TMPDIR_WORK/req.json"; _err_log="$TMPDIR_WORK/curl.err"
  BT_BIZ_ID="$BIZ_ID" BT_LIMIT="$MAX_LIMIT" BT_WORDS="$_words" BT_OFFSET="$_offset"
  export BT_BIZ_ID BT_LIMIT BT_WORDS BT_OFFSET
  run_engine encode-req "$_req_json"

  _attempt=0; _last_err=""
  while [ "$_attempt" -lt 3 ]; do
    _attempt=$((_attempt + 1))
    set -- curl -sS --connect-timeout 15 --max-time 25 -X POST \
      -H "content-type: application/json" -H "accept: application/json" \
      -H "origin: $BASE_CLEAN" -H "referer: $BASE_CLEAN/search" -H "user-agent: $UA" \
      --data-binary "@$_req_json" -o "$_out_json" -w '%{http_code}'
    [ -n "${SSL_CERT_FILE:-}" ] && set -- "$@" --cacert "$SSL_CERT_FILE"
    [ -n "${SSL_CERT_DIR:-}" ] && set -- "$@" --capath "$SSL_CERT_DIR"
    set -- "$@" "$BASE_CLEAN/api/search"

    _rc=0
    _http_code="$("$@" 2>"$_err_log")" || _rc=$?
    if [ "$_rc" -ne 0 ]; then
      _curl_msg="$(tr '\n' ' ' < "$_err_log" | sed 's/  */ /g')"
      if is_tls_curl_exit "$_rc"; then
        FETCH_CODE="search_failed"
        FETCH_ERR="TLS 校验/连接失败 (curl=$_rc): ${_curl_msg}。请检查站点证书、本机时钟及 CA 配置，可用 SSL_CERT_FILE 指定可信 CA；不会跳过证书校验或重试此错误。"
        return 1
      fi
      _last_err="curl=$_rc ${_curl_msg}"
    elif [ "$_http_code" = "200" ] || [ "$_http_code" = "201" ]; then
      _check_out="$(run_engine check-page "$_out_json" || true)"
      if [ "$(printf '%s\n' "$_check_out" | sed -n '1p')" = "OK" ]; then
        PAGE_BTS_LEN="$(printf '%s\n' "$_check_out" | sed -n '3p')"
        PAGE_VALID_COUNT="$(printf '%s\n' "$_check_out" | sed -n '4p')"
        PAGE_NEXT_OFFSET="$(printf '%s\n' "$_check_out" | sed -n '5p')"
        return 0
      fi
      _last_err="$(printf '%s\n' "$_check_out" | sed -n '2p')"
      case "$_last_err" in
        "API 报错:"*) FETCH_CODE="search_failed"; FETCH_ERR="$_last_err"; return 1 ;;
        "API 返回格式错误"*) FETCH_CODE="invalid_response"; FETCH_ERR="$_last_err"; return 1 ;;
      esac
    else
      _last_err="HTTP $_http_code"
    fi
    [ "$_attempt" -eq 1 ] && sleep 2 || { [ "$_attempt" -eq 2 ] && sleep 3; }
  done
  FETCH_CODE="search_failed"
  FETCH_ERR="搜索接口不可达: $_last_err。请检查网络及站点 $BASE_CLEAN，仅在确认新地址可信后用 BTBIRD_BASE 或 --base 覆盖。"
  return 1
}

collect_pages() {
  _words="$1"; _prefix="$2"; _warn_file="$3"
  : > "$_warn_file"
  COLLECTED_PREFIX="$_prefix"; COLLECTED_COUNT=0; COLLECTED_VALID=0
  _offset=""; _seen_cursors="$TMPDIR_WORK/cursors_${_prefix}.txt"; : > "$_seen_cursors"
  _p=0
  while [ "$_p" -lt "$PAGES" ]; do
    _pfile="$TMPDIR_WORK/p_${_prefix}_${_p}.json"
    PAGE_BTS_LEN=0; PAGE_VALID_COUNT=0; PAGE_NEXT_OFFSET=""; FETCH_ERR=""; FETCH_CODE="search_failed"
    if ! fetch_page "$_words" "$_offset" "$_pfile"; then
      [ "$_p" -eq 0 ] && return 1
      printf '第 %d 页获取失败，仅保留此前结果：%s\n' "$((_p + 1))" "$FETCH_ERR" >> "$_warn_file"
      break
    fi
    COLLECTED_COUNT=$((COLLECTED_COUNT + 1))
    COLLECTED_VALID=$((COLLECTED_VALID + PAGE_VALID_COUNT))
    [ "$PAGE_BTS_LEN" -eq 0 ] || [ -z "$PAGE_NEXT_OFFSET" ] && break
    if grep -Fxq -- "$PAGE_NEXT_OFFSET" "$_seen_cursors" 2>/dev/null; then
      printf 'API 重复返回分页游标，已停止分页；结果可能不完整。\n' >> "$_warn_file"
      break
    fi
    printf '%s\n' "$PAGE_NEXT_OFFSET" >> "$_seen_cursors"
    _offset="$PAGE_NEXT_OFFSET"
    _p=$((_p + 1))
  done
  return 0
}

SEARCH_WORDS="$_trimmed_q"
WARN_FILE="$TMPDIR_WORK/warnings.txt"

if ! collect_pages "$SEARCH_WORDS" "a" "$WARN_FILE"; then
  report_error "$FETCH_ERR" "${FETCH_CODE:-search_failed}"; exit 2
fi

if [ "$COLLECTED_VALID" -eq 0 ] && [ ! -s "$WARN_FILE" ]; then
  BT_QUERY="$QUERY" BT_YEAR="$YEAR_ARG"
  export BT_QUERY BT_YEAR
  _meta_out="$(run_engine query-meta)"
  TOKEN_COUNT="$(printf '%s\n' "$_meta_out" | sed -n '1p')"
  LONGEST_TOKEN="$(printf '%s\n' "$_meta_out" | sed -n '2p')"
  if [ "$TOKEN_COUNT" -gt 1 ] && [ -n "$LONGEST_TOKEN" ]; then
    SEARCH_WORDS="$LONGEST_TOKEN"
    if ! collect_pages "$SEARCH_WORDS" "b" "$WARN_FILE"; then
      report_error "$FETCH_ERR" "${FETCH_CODE:-search_failed}"; exit 2
    fi
  fi
fi

if [ -s "$WARN_FILE" ]; then
  while IFS= read -r _wline; do
    [ -n "$_wline" ] && printf '[btsearch] %s\n' "$_wline" >&2
  done < "$WARN_FILE"
fi

BT_QUERY="$QUERY" BT_SEARCH_WORDS="$SEARCH_WORDS" BT_YEAR="$YEAR_ARG"
BT_TYPE="$WANT_TYPE" BT_QUALITY="$WANT_QUALITY" BT_MIN_GB="$MIN_GB" BT_MAX_GB="$MAX_GB"
BT_TOP="$TOP" BT_LOOSE="$LOOSE" BT_ADULT="$ADULT_MODE" BT_JSON="$JSON_MODE" BT_SHOW_FILES="$SHOW_FILES"
export BT_QUERY BT_SEARCH_WORDS BT_YEAR BT_TYPE BT_QUALITY BT_MIN_GB BT_MAX_GB BT_TOP BT_LOOSE BT_ADULT BT_JSON BT_SHOW_FILES
run_engine process "$TMPDIR_WORK" "$WARN_FILE" "$COLLECTED_PREFIX" "$COLLECTED_COUNT"

[ -s "$WARN_FILE" ] && exit 2
exit 0
