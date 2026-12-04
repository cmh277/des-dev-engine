# 终端显示宽度计算（Unicode East Asian Width 语义）
#
# 用法：awk -v W=42 -f colwidth.awk <<< "文本"     # 输出补齐到 W 列后的文本
#       awk -f colwidth.awk                          # 读 stdin 每行，输出 "<列数>\t<原文>"
#
# 为什么不用 `gsub(/[^ -~]/)` 那种「字符数 + 非ASCII数」：
#   那个模型对三类字符全错——
#   ① 组合序列（👨‍👩‍👧 = 5 码点、🇨🇳 = 2 码点合并成 1 面旗、❤️ = 心+VS16）会多算
#   ② BMP 里的宽 emoji（✅❌⭐⌚ 在 U+231A–U+2B55）会被当 1 列，少算
#   ③ 带重音的拉丁字母（é/ñ）是非 ASCII 但只占 1 列，会被多算
#
# 为什么用 LC_ALL=C 按字节解码，而不是 gawk 的 \uXXXX 转义：
#   \u 是 gawk 扩展，mawk / BSD awk 不支持——那些 awk 下正则变字面量、
#   gsub 命中 0，宽度全部退化成 length()，中文反而少算 1 列，比不做更差。
#   按字节解码只依赖 sprintf("%c",i) 与 substr，所有 awk 实现都支持。
#
# 两张表由 Python unicodedata 从 Unicode 数据生成（区间，十六进制，闭区间）：
#   WIDE  显示宽度 2（East_Asian_Width = W 或 F）
#   ZERO  显示宽度 0（category = Mn / Me / Cf，即组合符与格式控制符）
# 其余可见字符按 1 列。

BEGIN {
  WIDE_TBL = "1100-115f,231a-231b,2329-232a,23e9-23ec,23f0-23f0,23f3-23f3,25fd-25fe,2614-2615,2648-2653,267f-267f,2693-2693,26a1-26a1,26aa-26ab,26bd-26be,26c4-26c5,26ce-26ce,26d4-26d4,26ea-26ea,26f2-26f3,26f5-26f5,26fa-26fa,26fd-26fd,2705-2705,270a-270b,2728-2728,274c-274c,274e-274e,2753-2755,2757-2757,2795-2797,27b0-27b0,27bf-27bf,2b1b-2b1c,2b50-2b50,2b55-2b55,2e80-2e99,2e9b-2ef3,2f00-2fd5,2ff0-3029,302e-303e,3041-3096,309b-30ff,3105-312f,3131-318e,3190-31e3,31ef-321e,3220-3247,3250-4dbf,4e00-a48c,a490-a4c6,a960-a97c,ac00-d7a3,f900-faff,fe10-fe19,fe30-fe52,fe54-fe66,fe68-fe6b,ff01-ff60,ffe0-ffe6,16fe0-16fe3,16ff0-16ff1,17000-187f7,18800-18cd5,18d00-18d08,1aff0-1aff3,1aff5-1affb,1affd-1affe,1b000-1b122,1b132-1b132,1b150-1b152,1b155-1b155,1b164-1b167,1b170-1b2fb,1f004-1f004,1f0cf-1f0cf,1f18e-1f18e,1f191-1f19a,1f200-1f202,1f210-1f23b,1f240-1f248,1f250-1f251,1f260-1f265,1f300-1f320,1f32d-1f335,1f337-1f37c,1f37e-1f393,1f3a0-1f3ca,1f3cf-1f3d3,1f3e0-1f3f0,1f3f4-1f3f4,1f3f8-1f43e,1f440-1f440,1f442-1f4fc,1f4ff-1f53d,1f54b-1f54e,1f550-1f567,1f57a-1f57a,1f595-1f596,1f5a4-1f5a4,1f5fb-1f64f,1f680-1f6c5,1f6cc-1f6cc,1f6d0-1f6d2,1f6d5-1f6d7,1f6dc-1f6df,1f6eb-1f6ec,1f6f4-1f6fc,1f7e0-1f7eb,1f7f0-1f7f0,1f90c-1f93a,1f93c-1f945,1f947-1f9ff,1fa70-1fa7c,1fa80-1fa88,1fa90-1fabd,1fabf-1fac5,1face-1fadb,1fae0-1fae8,1faf0-1faf8,20000-2fffd,30000-3fffd"
  ZERO_TBL = "ad-ad,300-36f,483-489,591-5bd,5bf-5bf,5c1-5c2,5c4-5c5,5c7-5c7,600-605,610-61a,61c-61c,64b-65f,670-670,6d6-6dd,6df-6e4,6e7-6e8,6ea-6ed,70f-70f,711-711,730-74a,7a6-7b0,7eb-7f3,7fd-7fd,816-819,81b-823,825-827,829-82d,859-85b,890-891,898-89f,8ca-902,93a-93a,93c-93c,941-948,94d-94d,951-957,962-963,981-981,9bc-9bc,9c1-9c4,9cd-9cd,9e2-9e3,9fe-9fe,a01-a02,a3c-a3c,a41-a42,a47-a48,a4b-a4d,a51-a51,a70-a71,a75-a75,a81-a82,abc-abc,ac1-ac5,ac7-ac8,acd-acd,ae2-ae3,afa-aff,b01-b01,b3c-b3c,b3f-b3f,b41-b44,b4d-b4d,b55-b56,b62-b63,b82-b82,bc0-bc0,bcd-bcd,c00-c00,c04-c04,c3c-c3c,c3e-c40,c46-c48,c4a-c4d,c55-c56,c62-c63,c81-c81,cbc-cbc,cbf-cbf,cc6-cc6,ccc-ccd,ce2-ce3,d00-d01,d3b-d3c,d41-d44,d4d-d4d,d62-d63,d81-d81,dca-dca,dd2-dd4,dd6-dd6,e31-e31,e34-e3a,e47-e4e,eb1-eb1,eb4-ebc,ec8-ece,f18-f19,f35-f35,f37-f37,f39-f39,f71-f7e,f80-f84,f86-f87,f8d-f97,f99-fbc,fc6-fc6,102d-1030,1032-1037,1039-103a,103d-103e,1058-1059,105e-1060,1071-1074,1082-1082,1085-1086,108d-108d,109d-109d,135d-135f,1712-1714,1732-1733,1752-1753,1772-1773,17b4-17b5,17b7-17bd,17c6-17c6,17c9-17d3,17dd-17dd,180b-180f,1885-1886,18a9-18a9,1920-1922,1927-1928,1932-1932,1939-193b,1a17-1a18,1a1b-1a1b,1a56-1a56,1a58-1a5e,1a60-1a60,1a62-1a62,1a65-1a6c,1a73-1a7c,1a7f-1a7f,1ab0-1ace,1b00-1b03,1b34-1b34,1b36-1b3a,1b3c-1b3c,1b42-1b42,1b6b-1b73,1b80-1b81,1ba2-1ba5,1ba8-1ba9,1bab-1bad,1be6-1be6,1be8-1be9,1bed-1bed,1bef-1bf1,1c2c-1c33,1c36-1c37,1cd0-1cd2,1cd4-1ce0,1ce2-1ce8,1ced-1ced,1cf4-1cf4,1cf8-1cf9,1dc0-1dff,200b-200f,202a-202e,2060-2064,2066-206f,20d0-20f0,2cef-2cf1,2d7f-2d7f,2de0-2dff,302a-302d,3099-309a,a66f-a672,a674-a67d,a69e-a69f,a6f0-a6f1,a802-a802,a806-a806,a80b-a80b,a825-a826,a82c-a82c,a8c4-a8c5,a8e0-a8f1,a8ff-a8ff,a926-a92d,a947-a951,a980-a982,a9b3-a9b3,a9b6-a9b9,a9bc-a9bd,a9e5-a9e5,aa29-aa2e,aa31-aa32,aa35-aa36,aa43-aa43,aa4c-aa4c,aa7c-aa7c,aab0-aab0,aab2-aab4,aab7-aab8,aabe-aabf,aac1-aac1,aaec-aaed,aaf6-aaf6,abe5-abe5,abe8-abe8,abed-abed,fb1e-fb1e,fe00-fe0f,fe20-fe2f,feff-feff,fff9-fffb,101fd-101fd,102e0-102e0,10376-1037a,10a01-10a03,10a05-10a06,10a0c-10a0f,10a38-10a3a,10a3f-10a3f,10ae5-10ae6,10d24-10d27,10eab-10eac,10efd-10eff,10f46-10f50,10f82-10f85,11001-11001,11038-11046,11070-11070,11073-11074,1107f-11081,110b3-110b6,110b9-110ba,110bd-110bd,110c2-110c2,110cd-110cd,11100-11102,11127-1112b,1112d-11134,11173-11173,11180-11181,111b6-111be,111c9-111cc,111cf-111cf,1122f-11231,11234-11234,11236-11237,1123e-1123e,11241-11241,112df-112df,112e3-112ea,11300-11301,1133b-1133c,11340-11340,11366-1136c,11370-11374,11438-1143f,11442-11444,11446-11446,1145e-1145e,114b3-114b8,114ba-114ba,114bf-114c0,114c2-114c3,115b2-115b5,115bc-115bd,115bf-115c0,115dc-115dd,11633-1163a,1163d-1163d,1163f-11640,116ab-116ab,116ad-116ad,116b0-116b5,116b7-116b7,1171d-1171f,11722-11725,11727-1172b,1182f-11837,11839-1183a,1193b-1193c,1193e-1193e,11943-11943,119d4-119d7,119da-119db,119e0-119e0,11a01-11a0a,11a33-11a38,11a3b-11a3e,11a47-11a47,11a51-11a56,11a59-11a5b,11a8a-11a96,11a98-11a99,11c30-11c36,11c38-11c3d,11c3f-11c3f,11c92-11ca7,11caa-11cb0,11cb2-11cb3,11cb5-11cb6,11d31-11d36,11d3a-11d3a,11d3c-11d3d,11d3f-11d45,11d47-11d47,11d90-11d91,11d95-11d95,11d97-11d97,11ef3-11ef4,11f00-11f01,11f36-11f3a,11f40-11f40,11f42-11f42,13430-13440,13447-13455,16af0-16af4,16b30-16b36,16f4f-16f4f,16f8f-16f92,16fe4-16fe4,1bc9d-1bc9e,1bca0-1bca3,1cf00-1cf2d,1cf30-1cf46,1d167-1d169,1d173-1d182,1d185-1d18b,1d1aa-1d1ad,1d242-1d244,1da00-1da36,1da3b-1da6c,1da75-1da75,1da84-1da84,1da9b-1da9f,1daa1-1daaf,1e000-1e006,1e008-1e018,1e01b-1e021,1e023-1e024,1e026-1e02a,1e08f-1e08f,1e130-1e136,1e2ae-1e2ae,1e2ec-1e2ef,1e4ec-1e4ef,1e8d0-1e8d6,1e944-1e94a,e0001-e0001,e0020-e007f,e0100-e01ef"
  split(WIDE_TBL, _w, ",")
  for (i in _w) {
    split(_w[i], _p, "-")
    wlo[i] = strtonum_hex(_p[1])
    whi[i] = strtonum_hex(_p[2])
    wn = (i > wn ? i : wn)
  }
  split(ZERO_TBL, _z, ",")
  for (i in _z) {
    split(_z[i], _q, "-")
    zlo[i] = strtonum_hex(_q[1])
    zhi[i] = strtonum_hex(_q[2])
    zn = (i > zn ? i : zn)
  }
  # 字节值表，用于 UTF-8 解码
  for (i = 0; i < 256; i++) ORD[sprintf("%c", i)] = i
  # 这几个是 East_Asian_Width = A（Ambiguous），终端里通常显示 1 列，
  # 但在 CJK 语境下部分终端显示 2 列。这里一律按 1 列，与 wcwidth 默认一致。
  if (W == "") W = -1
}

function strtonum_hex(s,   i, c, n) {
  s = tolower(s); n = 0
  for (i = 1; i <= length(s); i++) {
    c = substr(s, i, 1)
    n = n * 16 + (c ~ /[0-9]/ ? c + 0 : index("abcdef", c) + 9)
  }
  return n
}

# 把一行 UTF-8 解成码位数组，返回码位个数
function decode(s, cps,   i, n, b) {
  i = 1; n = 0
  while (i <= length(s)) {
    b = ORD[substr(s, i, 1)] + 0
    if (b < 128) { cps[++n] = b; i += 1 }
    else if (b >= 240) {
      cps[++n] = (b - 240) * 262144 + (ORD[substr(s, i+1, 1)] - 128) * 4096 \
               + (ORD[substr(s, i+2, 1)] - 128) * 64 + (ORD[substr(s, i+3, 1)] - 128)
      i += 4
    }
    else if (b >= 224) {
      cps[++n] = (b - 224) * 4096 + (ORD[substr(s, i+1, 1)] - 128) * 64 \
               + (ORD[substr(s, i+2, 1)] - 128)
      i += 3
    }
    else if (b >= 192) {
      cps[++n] = (b - 192) * 64 + (ORD[substr(s, i+1, 1)] - 128)
      i += 2
    }
    else { cps[++n] = b; i += 1 }
  }
  return n
}

# 单码位宽度：0 / 1 / 2
function cpw(cp,   i) {
  for (i = 1; i <= zn; i++) if (cp >= zlo[i] && cp <= zhi[i]) return 0
  for (i = 1; i <= wn; i++) if (cp >= wlo[i] && cp <= whi[i]) return 2
  return 1
}

# 整串显示列数。处理规则（与终端渲染一致的简化版）：
#   - 零宽字符（组合符/格式符）不占列
#   - 区域指示符（🇨🇳 = U+1F1E6–1F1FF 两个）合并成 1 面旗，占 2 列
#   - ZWJ 连接序列（👨‍👩‍👧）整体占 2 列（不是每个成员各 2 列）
#   - 变体选择符 VS16（U+FE0F）使前一个字符按 emoji 呈现（2 列）
function cols(s,   cps, n, i, cp, w, ri_pending, zwj_next) {
  n = decode(s, cps)
  w = 0; ri_pending = 0; zwj_next = 0
  for (i = 1; i <= n; i++) {
    cp = cps[i]
    # VS16：把前一个字符提升为 emoji 宽度（2 列）
    if (cp == 0xFE0F) {
      if (w > 0 && cps[i-1] != 0 && cpw(cps[i-1]) == 1) w += 1
      continue
    }
    # ZWJ：下一个字符与前面合并，不另占列
    if (cp == 0x200D) { zwj_next = 1; continue }
    # 区域指示符（🇦-🇿，U+1F1E6–1F1F1FF）：**成对**才合并成一面旗（宽 2）。
    # 单个区域指示符在 Unicode EAW 里是 1 列，不能一律按 2 列算——
    # 全量比对 5.6 万码点只差这 26 个，就是单独出现时多算了 1 列。
    # 所以这里先按 1 列记着，等看到配对的第二个时把第一个补成 2 列。
    if (cp >= 0x1F1E6 && cp <= 0x1F1FF) {
      if (ri_pending) { w += 1; ri_pending = 0 }   # 补上第一个的 +1，成对共 2 列
      else { w += 1; ri_pending = 1 }
      continue
    }
    if (ri_pending) ri_pending = 0   # 上一个区域指示符没配成对，就按 1 列
    if (zwj_next) { zwj_next = 0; continue }   # 被 ZWJ 连上的后续字符不另占列
    w += cpw(cp)
  }
  return w
}

function pad(s, want,   d) {
  d = want - cols(s)
  if (d < 0) d = 0
  return s sprintf("%" d "s", "")
}

# 输出模式：
#   默认            每行输出 "<列数>\t<原文>"
#   -v PADW=42      每行输出「补齐到 PADW 显示列后的原文」
#   -v TSV=1        读 TSV（-F'\t'），对前 TSVN 列分别补齐
#                   -v PADW="42,10,8" -v TSVN=3 → 前三列各按对应宽度补齐，其余列原样
{ 
  if (PADW == "" && !TSV) { print cols($0) "\t" $0; next }

  if (TSV) {
    # 整张表一次处理完：每行几列就 pad 几列，避免每格 fork 一次 awk
    # （200 个任务 × 4 列 = 800 次 fork，在 Windows 上要跑 150 秒）
    n = split(PADW, ws, ",")
    out = ""
    for (i = 1; i <= NF; i++) {
      seg = $i
      w = (i <= n ? ws[i] + 0 : 0)
      out = out (i > 1 ? OFS : "") (w > 0 ? pad(seg, w) : seg)
    }
    print out
    next
  }

  # 单串补齐
  print pad($0, PADW + 0)
}
