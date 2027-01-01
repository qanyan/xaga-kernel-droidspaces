#!/usr/bin/env bash
# =============================================================================
# xaga (Redmi Note 11T Pro / MT6895) 5.10.226 内核构建脚本 —— KMI 对齐版
#
# 阶段：
#   M1  基线：AOSP 5.10.226 @ 4968e29 原样源码 + 原样 gki_defconfig + 官方构建链
#   M2  M1 + CONFIG_DEBUG_INFO_BTF=y（其余完全不变）
#   （M3：SYSVIPC/POSIX_MQUEUE + kABI padding 待 M2 验证通过后再加入）
#
# 为什么不再「自己 make gki_defconfig」：
#   1) 原厂内核就是 AOSP GKI 官方流程编译的：
#        源码 common-android12-5.10-2024-11 @ 4968e29（提交时间与原厂 #1 构建时间完全一致）
#        工具链 prebuilt clang r416183b（原厂 /proc/version 里的 Android clang 12.0.5）
#   2) 官方 build.sh 会根据 KMI_SYMBOL_LIST 生成 abi_symbollist.raw 并写入
#      CONFIG_UNUSED_KSYMS_WHITELIST；直接 make 会因 CONFIG_TRIM_UNUSED_KSYMS=y
#      把厂商模块需要但内核自身不用的导出符号（__cfi_slowpath / kasan_flag_enabled 等）裁掉。
#   3) 版本串用 .scmversion 固定为 -android12-9-00047-g4968e29b7f92，
#      配合 BUILD_NUMBER=12786767 得到与原厂逐字节一致的 UTS_RELEASE：
#      5.10.226-android12-9-00047-g4968e29b7f92-ab12786767
# =============================================================================
set -euo pipefail

STAGE="${STAGE:-M1}"
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
WORK="${WORK:-$SCRIPT_DIR/.work}"
ART="$SCRIPT_DIR/artifacts"
CIOUT="$SCRIPT_DIR/ci-out"

# 原厂源码与版本串常量（来自原厂 uname / /proc/config.gz / commit 时间戳）
MANIFEST_BRANCH="${MANIFEST_BRANCH:-common-android12-5.10-2024-11}"
KERNEL_SHA="4968e29b7f9287a83b91a18cb497dca5c34f8506"
KERNEL_REPO="https://github.com/aosp-mirror/kernel_common.git"
KERNEL_REPO_ALT="https://android.googlesource.com/kernel/common"
LOCALVERSION_FIXED="-android12-9-00047-g4968e29b7f92"
BUILD_NUMBER=12786767
EXPECT_RELEASE="5.10.226-android12-9-00047-g4968e29b7f92-ab12786767"

log()  { printf '\n\033[1;36m==> [%s] %s\033[0m\n' "$(date -u +%H:%M:%S)" "$*"; }
die()  { printf '\n\033[1;31m[FAIL] %s\033[0m\n' "$*" >&2; exit 1; }

case "$STAGE" in
  M1|M2) ;;
  *) die "STAGE=$STAGE 暂不支持（当前仅 M1 / M2；M3 需在 M2 验证通过后加 kABI 补丁再启用）" ;;
esac

rm -rf "$ART" "$CIOUT" "$WORK"
mkdir -p "$ART" "$CIOUT" "$WORK"

# 全程输出写入 build.log（含早期失败），退出时把日志/错误现场落进 ci-out，
# 保证即使脚本提前退出，workflow 也一定有文件可回传到 ci-artifacts 分支
#
# 过滤 pahole(dwarves 1.22) 在 BTF 阶段对 clang12+LTO DWARF 的刷屏警告：
#   ftype__recode_dwarf_types: couldn't find 0x... type for 0x... (formal_parameter)!
# 这类行有上千万条，会把 build.log 顶到 800MB+：刷屏、拖慢 CI，还导致
# ci-artifacts 的 git push 因单文件 >100MB 被 GitHub 拒绝。
exec > >(awk '
  BEGIN { dropped = 0; bytes = 0; capped = 0 }
  {
    if ($0 ~ /couldn.t find 0x[0-9a-f]+ type for 0x[0-9a-f]+/) {
      dropped++
      if (dropped % 200000 == 0) {
        printf "\n[log-filter] 已折叠 %d 行 pahole DWARF 刷屏警告\n", dropped
        fflush()
      }
      next
    }
    if (bytes > 60000000) {
      if (!capped) { print "\n[log-filter] 日志已超过 60MB，后续输出不再记录"; capped = 1; fflush() }
      next
    }
    print
    bytes += length($0) + 1
    fflush()
  }
  END { if (dropped) printf "\n[log-filter] 共折叠 %d 行 pahole DWARF 刷屏警告\n", dropped }
' | tee -a "$ART/build.log") 2>&1
collect() {
  local rc=$?
  [ -f "$ART/build.log" ] && cp -f "$ART/build.log" "$CIOUT/build.log" 2>/dev/null || true
  echo "exit_code=$rc" > "$CIOUT/result.txt" 2>/dev/null || true
  [ -f "$WORK/failed.cmd" ] && cp -f "$WORK/failed.cmd" "$CIOUT/failed.cmd" 2>/dev/null || true
}
trap collect EXIT
trap 'echo "[ERR] 第 ${LINENO} 行失败（rc=$?）：$BASH_COMMAND" >&2; echo "line=${LINENO} rc=$? cmd=$BASH_COMMAND" > "$WORK/failed.cmd" 2>/dev/null || true' ERR

log "阶段 = $STAGE（目标版本串 $EXPECT_RELEASE）"

# -----------------------------------------------------------------------------
# 1. repo init + sync 官方 manifest（build 脚本 + prebuilt clang 等）
# -----------------------------------------------------------------------------
log "repo init（manifest 分支 $MANIFEST_BRANCH）"
mkdir -p "$WORK/.bin"
curl -fsSL https://storage.googleapis.com/git-repo-downloads/repo -o "$WORK/.bin/repo"
chmod +x "$WORK/.bin/repo"
git config --global user.email "xaga-kmi-build@local" || true
git config --global user.name  "xaga-kmi-build" || true

cd "$WORK"
"$WORK/.bin/repo" init --depth=1 -u https://android.googlesource.com/kernel/manifest \
  -b "$MANIFEST_BRANCH" 2>&1 | tail -5

# 从 manifest 里删掉不需要的项目（尤其是 kernel/common —— 我们后面按精确 SHA 拉取）
python3 - <<'PY'
# 用 XML 解析器删除不需要的项目（注意 kernel/tests 是多行 <project>，不能按行删）
import glob
import xml.etree.ElementTree as ET
DROP = {
    "kernel/common",                 # 后面按精确 SHA 单独拉取
    "kernel/tests",
    "platform/tools/tradefederation/prebuilts",
    "platform/prebuilts/asuite",
    "kernel/common-modules/virtual-device",
    "kernel/hikey-modules",
    "platform/system/tools/mkbootimg",
}
for p in glob.glob('.repo/manifests/*.xml'):
    tree = ET.parse(p)
    root = tree.getroot()
    removed = 0
    for proj in list(root):
        if proj.tag == 'project' and proj.get('name') in DROP:
            root.remove(proj)
            removed += 1
    if removed:
        tree.write(p, encoding='utf-8', xml_declaration=True)
        print('精简 manifest:', p, '移除项目数:', removed)
PY

log "repo sync（首次约 5–15 分钟）"
ok=0
for i in 1 2 3; do
  log "repo sync 第 $i 次"
  if "$WORK/.bin/repo" sync -c --force-sync --no-clone-bundle --no-tags -j"$(nproc)"; then ok=1; break; fi
  sleep 15
done
[ "$ok" = 1 ] || die "repo sync 失败"

# -----------------------------------------------------------------------------
# 2. 拉取精确的内核源码 commit（4968e29 = 原厂 #1 构建实际源码）
# -----------------------------------------------------------------------------
log "拉取 kernel/common @ $KERNEL_SHA"
rm -rf "$WORK/common"; mkdir -p "$WORK/common"
cd "$WORK/common"
git init -q
git remote add origin "$KERNEL_REPO"
if ! git fetch -q --depth 1 origin "$KERNEL_SHA"; then
  log "GitHub 镜像拉取失败，改用 android.googlesource.com"
  git fetch -q --depth 1 "$KERNEL_REPO_ALT" "$KERNEL_SHA" || die "拉取 $KERNEL_SHA 失败"
fi
git checkout -q FETCH_HEAD
GOT_SHA="$(git rev-parse HEAD)"
[ "$GOT_SHA" = "$KERNEL_SHA" ] || die "源码 SHA 不符：$GOT_SHA != $KERNEL_SHA"
log "源码 OK：$(git log -1 --format='%H %cI %s')"

# ---- 固定版本串 -------------------------------------------------------------
# ACK 的 scripts/setlocalversion 会优先读 .scmversion；配合 BUILD_NUMBER 得到
# 与原厂逐字节一致的 UTS_RELEASE（vermagic 里的版本部分必须完全一致）
printf '%s' "$LOCALVERSION_FIXED" > "$WORK/common/.scmversion"

# -----------------------------------------------------------------------------
# 3. 配置处理（M1 原样 gki_defconfig；M2 只追加 BTF）
# -----------------------------------------------------------------------------
if [ "$STAGE" = "M2" ]; then
  log "M2：向 gki_defconfig 追加 CONFIG_DEBUG_INFO_BTF=y（其余不动）"
  printf '\nCONFIG_DEBUG_INFO_BTF=y\n' >> "$WORK/common/arch/arm64/configs/gki_defconfig"
fi

# 官方 build.config.gki 里 POST_DEFCONFIG_CMDS="check_defconfig" 依赖构建环境里的
# 外部脚本，裸环境会 command not found；去掉它（仅跳过一项配置一致性自检）
sed -i 's/check_defconfig//' "$WORK/common/build.config.gki"

# M1/M2 只需要 boot 里的 Image：去掉 modules / Image.lz4 目标并关闭 modules_install。
# 原因：vendor 模块用原厂预编译的，编 in-tree modules 对验证 KMI 没用，还会显著增加
# 4 核 16G runner 的峰值内存（run 5 就是在约 62 分钟时 runner OOM 失联）。
sed -i 's/^IN_KERNEL_MODULES=.*/IN_KERNEL_MODULES=/' "$WORK/common/build.config.common"
sed -i '/^modules$/d' "$WORK/common/build.config.aarch64"
sed -i '/^Image\.lz4$/d' "$WORK/common/build.config.gki.aarch64"
sed -i '/^arch\/arm64\/boot\/Image\.lz4$/d' "$WORK/common/build.config.gki.aarch64"
sed -i 's/^MODULES_ORDER=.*/MODULES_ORDER=/' "$WORK/common/build.config.gki.aarch64"

# ---- 回移上游 6720869：resolve_btfids 允许同名重复类型（5.10 稳定分支未回合）----
# 否则 M2 开 BTF 时 `BTFIDS vmlinux` 会报 "FAILED unresolved symbol xdp_buff"
# （KernelCI 在 5.10 GKI 上同样命中；多个同名 struct 时保留较低 ID 并打印 WARN）
python3 - "$WORK/common/tools/bpf/resolve_btfids/main.c" <<'PY'
import sys
p = sys.argv[1]
s = open(p).read()

# 1) 增加 pr_info 宏
a1 = '''#define pr_err(fmt, ...) \\
\teprintf(0, verbose, pr_fmt(fmt), ##__VA_ARGS__)

static bool is_btf_id(const char *name)'''
b1 = '''#define pr_err(fmt, ...) \\
\teprintf(0, verbose, pr_fmt(fmt), ##__VA_ARGS__)
#define pr_info(fmt, ...) \\
\teprintf(0, verbose, pr_fmt(fmt), ##__VA_ARGS__)

static bool is_btf_id(const char *name)'''
assert a1 in s, 'anchor1 not found'
s = s.replace(a1, b1, 1)

# 2) nr 改名 nr_types（避免与外层变量混淆）
a2 = '''\t__u32 nr;

\tbtf = btf__parse(obj->btf ?: obj->path, NULL);'''
b2 = '''\t__u32 nr_types;

\tbtf = btf__parse(obj->btf ?: obj->path, NULL);'''
assert a2 in s, 'anchor2 not found'
s = s.replace(a2, b2, 1)
a3 = '''\tnr  = btf__get_nr_types(btf);

\t/*
\t * Iterate all the BTF types and search for collected symbol IDs.
\t */
\tfor (type_id = 1; type_id <= nr; type_id++) {'''
b3 = '''\tnr_types = btf__get_nr_types(btf);

\t/*
\t * Iterate all the BTF types and search for collected symbol IDs.
\t */
\tfor (type_id = 1; type_id <= nr_types; type_id++) {'''
assert a3 in s, 'anchor3 not found'
s = s.replace(a3, b3, 1)

# 3) 重复类型名时保留第一个（较低）ID 并打印 WARN，不覆盖
a4 = '''\t\tid = btf_id__find(root, str);
\t\tif (id) {
\t\t\tid->id = type_id;
\t\t\t(*nr)--;
\t\t}'''
b4 = '''\t\tid = btf_id__find(root, str);
\t\tif (id) {
\t\t\tif (id->id) {
\t\t\t\tpr_info("WARN: multiple IDs found for '%s': %d, %d - using %d\\n",
\t\t\t\t\tstr, id->id, type_id, id->id);
\t\t\t} else {
\t\t\t\tid->id = type_id;
\t\t\t\t(*nr)--;
\t\t\t}
\t\t}'''
assert a4 in s, 'anchor4 not found'
s = s.replace(a4, b4, 1)

open(p, 'w').write(s)
print('patched resolve_btfids: allow duplicate type names (backport of 6720869)')
PY
# 限制并行度到 2（build.sh 内部默认 MAKEFLAGS="-j$(nproc)"，4 路 clang + full LTO 容易 OOM）
sed -i 's/-j$(nproc)/-j2/' "$WORK/build/build.sh"

# 只编 Image（不编 modules）时，5.10 不会生成 Module.symvers，只会生成 vmlinux.symvers；
# 而官方 build.sh 末尾的 KMI 严格比对读的是 Module.symvers。这里在比对前回退拷贝一份，
# 保证比对对象还是 vmlinux 的导出符号，KMI 检查依旧有效。
python3 - "$WORK/build/build.sh" <<'PY'
import sys
p = sys.argv[1]
s = open(p).read()
anchor = '''  echo " Comparing the KMI and the symbol lists:"
  set -x
  ${ROOT_DIR}/build/abi/compare_to_symbol_list "${OUT_DIR}/Module.symvers"'''
rep = '''  echo " Comparing the KMI and the symbol lists:"
  # 只编 Image 时没有 Module.symvers，用 vmlinux.symvers 顶替后再比对
  [ -f "${OUT_DIR}/Module.symvers" ] || [ ! -f "${OUT_DIR}/vmlinux.symvers" ] || cp -f "${OUT_DIR}/vmlinux.symvers" "${OUT_DIR}/Module.symvers"
  set -x
  ${ROOT_DIR}/build/abi/compare_to_symbol_list "${OUT_DIR}/Module.symvers"'''
assert anchor in s, 'compare_to_symbol_list anchor not found'
open(p, 'w').write(s.replace(anchor, rep, 1))
print('patched build/build.sh: Module.symvers fallback')
PY
grep -n "MAKE_GOALS\|IN_KERNEL_MODULES\|MAKEFLAGS=" "$WORK/common/build.config.common" "$WORK/common/build.config.aarch64" "$WORK/common/build.config.gki.aarch64" 2>/dev/null | head -20 || true

# -----------------------------------------------------------------------------
# 4. 工具链：官方 prebuilt clang r416183b（原厂 Android clang 12.0.5）
# -----------------------------------------------------------------------------
CLANG_BIN=""
for cand in \
  "$WORK/prebuilts-master/clang/host/linux-x86/clang-r416183b/bin" \
  "$WORK/prebuilts/clang/host/linux-x86/clang-r416183b/bin"; do
  if [ -x "$cand/clang" ]; then CLANG_BIN="$cand"; break; fi
done
if [ -z "$CLANG_BIN" ]; then
  log "未找到 clang-r416183b，回退系统 clang：$(command -v clang || true)"
  [ -n "$(command -v clang || true)" ] || die "没有可用的 clang"
else
  export PATH="$CLANG_BIN:$PATH"
fi
log "clang: $(clang --version | head -1)"

# ---- 替换 build-tools 预置 pahole ------------------------------------------
# AOSP manifest 的 kernel/prebuilts/build-tools 里自带一个 pahole（很旧，1.19），
# 且 _setup_env.sh 会把这个目录放到 PATH 最前面 —— 所以系统里装 1.22/1.25 都没用，
# 真正跑的仍是那个预置版本。它对 5.10 + LTO 的 DWARF 会：
#   - 刷上千万行 "couldn't find 0x... type for 0x..."（build.log 撑到 800MB）
#   - 类型解析错位 → 每个编译单元的 task_struct/path/file 都留一份 → BTF ~150MB → Image 194MB
# 解决：workflow 里源码编译 pahole 1.31 到 /usr/local/bin，这里把预置 pahole 换成
# 指向它的 wrapper，并显式带上 skip 标志（enum64/decl_tag/type_tag 5.10 不支持）。
if [ -x /usr/local/bin/pahole ]; then
  PAHOLE_REAL=/usr/local/bin/pahole   # workflow 源码编译安装的 1.31
else
  PAHOLE_REAL="$(command -v pahole || true)"
fi
if [ -n "$PAHOLE_REAL" ]; then
  # 预置 pahole 的具体位置随 manifest 变化（build/build-tools/path/... 或 prebuilts/...），直接全盘扫
  while IFS= read -r cand; do
    [ -n "$cand" ] || continue
    rm -f "$cand"
    printf '#!/bin/sh\nexec %s --skip_encoding_btf_enum64 --skip_encoding_btf_decl_tag --skip_encoding_btf_type_tag "$@"\n' "$PAHOLE_REAL" > "$cand"
    chmod +x "$cand"
    log "已替换预置 pahole: $cand -> $PAHOLE_REAL"
  done < <(find "$WORK/build" "$WORK/prebuilts" "$WORK/prebuilts-master" -maxdepth 7 -name pahole \( -type f -o -type l \) 2>/dev/null || true)
fi
log "pahole 将使用: $PAHOLE_REAL ($("$PAHOLE_REAL" --version 2>&1 || true))"

# -----------------------------------------------------------------------------
# 5. 构建（AOSP 官方 build.sh：自动生成 abi_symbollist.raw / TRIM 白名单 / KMI 校验）
# -----------------------------------------------------------------------------
log "开始构建（build.config.gki.aarch64，LTO=full）"
cd "$WORK"
# 复刻原厂 /proc/version 里的构建元信息（不影响 KMI/vermagic）
export KBUILD_BUILD_USER="build-user"
export KBUILD_BUILD_HOST="build-host"
export KBUILD_BUILD_TIMESTAMP="Wed Dec 11 21:50:47 UTC 2024"
export BUILD_NUMBER="$BUILD_NUMBER"

# 不裁剪导出符号：TRIM_NONLISTED_KMI=0 + KMI_SYMBOL_LIST_STRICT_MODE=0
#   - 原厂白名单比 AOSP 公开 KMI 列表大（还含 vendor_boot 模块所需 + 标准导出），
#     裁剪会漏掉 prepare_creds 等 87 个 KSU 符号和 274 个厂商模块符号
#   - 关掉后 AOSP 源码中所有 EXPORT_SYMBOL 全部保留（原厂导出集合的超集）
set +e
BUILD_CONFIG=common/build.config.gki.aarch64 LTO=full \
  HERMETIC_TOOLCHAIN=0 TRIM_NONLISTED_KMI=0 KMI_SYMBOL_LIST_STRICT_MODE=0 \
  build/build.sh
RC=$?
set -e
if [ "$RC" -ne 0 ]; then
  log "build.sh 失败（rc=$RC），末尾 60 行："
  tail -n 60 "$ART/build.log" || true
  # 失败也把 .config 留下来方便排查
  C="$(find "$WORK/out" -maxdepth 3 -path '*/common/.config' | head -1)"
  [ -n "$C" ] && cp -f "$C" "$CIOUT/config-failed"
  die "内核构建失败，详见 artifacts/build.log"
fi

# -----------------------------------------------------------------------------
# 6. 收集产物与校验材料
# -----------------------------------------------------------------------------
DIST="$(find "$WORK/out" -maxdepth 3 -type d -name dist | head -1)"
[ -d "$DIST" ] || die "找不到 dist 目录"
CFG_OUT="$(find "$WORK/out" -maxdepth 3 -path '*/common/.config' | head -1)"
[ -f "$CFG_OUT" ] || die "找不到编译后的 .config"
SYMVERS="$(find "$WORK/out" -maxdepth 3 -name 'vmlinux.symvers' | head -1)"
[ -n "$SYMVERS" ] || SYMVERS="$(find "$WORK/out" -name 'Module.symvers' | head -1)"
[ -n "$SYMVERS" ] || die "找不到 vmlinux.symvers/Module.symvers"
KREL_SRC="$(find "$WORK/out" -maxdepth 6 -name kernel.release | head -1)"

log "dist 产物："
ls -lh "$DIST" | head -30
log "kernel.release = $(cat "$KREL_SRC" 2>/dev/null || echo '?')"

# 轻量自检（只做记录，供本地复核）
{
  echo "== kernel.release =="
  cat "$KREL_SRC" 2>/dev/null || true
  echo
  echo "== Linux version =="
  strings "$DIST/Image" 2>/dev/null | grep -m1 '^Linux version 5\.10\.' || true
  echo "== .BTF =="
  if readelf -S -W "$DIST/vmlinux" 2>/dev/null | grep -q '] .BTF '; then echo "present"; else echo "absent"; fi
} > "$CIOUT/selfcheck.txt"

cp -f "$CFG_OUT" "$CIOUT/config"
cp -f "$SYMVERS" "$CIOUT/vmlinux.symvers"
[ -n "$KREL_SRC" ] && cp -f "$KREL_SRC" "$CIOUT/kernel.release"
cp -f "$ART/build.log" "$CIOUT/build.log"
{
  echo "image_sha256=$(sha256sum "$DIST/Image" | cut -d' ' -f1)"
  echo "image_size=$(stat -c%s "$DIST/Image")"
  echo "vmlinux_size=$(stat -c%s "$DIST/vmlinux" 2>/dev/null || echo 0)"
} > "$CIOUT/artifacts.txt"

# -----------------------------------------------------------------------------
# 7. 打 AnyKernel3 boot-only 包（与之前一致：只换 boot 内 Image）
# -----------------------------------------------------------------------------
log "打 AnyKernel3 boot-only 包"
gzip -n -9 -c "$DIST/Image" > "$ART/Image.gz"
cp -f "$DIST/Image" "$ART/Image"
AK="$WORK/ak3"
rm -rf "$AK"
git clone --depth 1 -q https://github.com/osm0sis/AnyKernel3 "$AK" || die "AnyKernel3 克隆失败"
rm -rf "$AK/.git" "$AK/.github" "$AK/README.md" "$AK/modules" "$AK/patch" "$AK/ramdisk"
cp -f "$SCRIPT_DIR/anykernel.sh" "$AK/anykernel.sh"
cp -f "$ART/Image.gz" "$AK/Image.gz"
for f in dtb dtbo.img Image Image-dtb; do
  [ -e "$AK/$f" ] && die "包根目录出现 $f，必须移除"
done

ZIP="$ART/xaga-gki-5.10.226-${STAGE}-$(date -u +%Y%m%d).zip"
( cd "$AK" && zip -r9 -q "$ZIP" anykernel.sh Image.gz tools META-INF )
[ -f "$AK/LICENSE" ] && ( cd "$AK" && zip -q9 "$ZIP" LICENSE ) || true
( cd "$ART" && sha256sum "$(basename "$ZIP")" > "$(basename "$ZIP").sha256" )

{
  echo "stage=$STAGE"
  echo "source=https://github.com/aosp-mirror/kernel_common@$KERNEL_SHA"
  echo "manifest_branch=$MANIFEST_BRANCH"
  echo "expected_release=$EXPECT_RELEASE"
  echo "clang=$(clang --version | head -1)"
  echo "image_sha256=$(sha256sum "$DIST/Image" | cut -d' ' -f1)"
  echo "image_size=$(stat -c%s "$DIST/Image")"
  echo "built_at=$(date -u +%Y-%m-%dT%H:%M:%SZ)"
} | tee "$ART/BUILD-INFO.txt" > "$CIOUT/BUILD-INFO.txt"

log "全部完成"
ls -lh "$ART"
