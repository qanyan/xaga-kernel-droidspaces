# xaga GKI 内核（5.10.226，KMI 对齐版）

Redmi Note 11T Pro / xaga（MT6895，澎湃 OS 2，原厂内核
`5.10.226-android12-9-00047-g4968e29b7f92-ab12786767`）的可刷入内核构建套件。

## 为什么改成这套构建方式

上一版（自己 `make gki_defconfig` 直接编）刷入后 init 第一阶段卡死、无限重启。原因：

1. 没走 AOSP 官方 `build/build.sh`，没有生成 `abi_symbollist.raw`，而原厂 config 开着
   `CONFIG_TRIM_UNUSED_KSYMS=y`，厂商模块需要但内核自身不用的导出符号
   （`__cfi_slowpath`、`kasan_flag_enabled` 等）被裁掉；
2. 原厂 vendor 模块的 `__versions` CRC 新内核对不上：
   `mkp.ko: disagrees about version of symbol module_layout`。

本版做法（M1/M2 分级验证）：

- **源码**：`aosp-mirror/kernel_common @ 4968e29b7f9287a83b91a18cb497dca5c34f8506`
  （提交时间 `2024-12-11T21:50:47Z` 与原厂 `#1 SMP PREEMPT Wed Dec 11 21:50:47 UTC 2024` 完全一致）
- **构建**：AOSP 官方 `kernel/build`（`master-kernel-build-2021`）+ manifest
  `common-android12-5.10-2024-11` + prebuilt clang `r416183b`（原厂 Android clang 12.0.5），
  与原厂 config 里 `CONFIG_UNUSED_KSYMS_WHITELIST=/mnt/.../common-android12-5.10-2024-11/...` 的线索吻合
- **配置**：M1 用 4968e29 自带的 `gki_defconfig` 原样构建，产出 `.config` 回传到
  `ci-artifacts/runs/<run>/config` 与原厂 `/proc/config.gz` 逐项比对
- **版本串**：`.scmversion` 固定 `-android12-9-00047-g4968e29b7f92` + `BUILD_NUMBER=12786767`
  → `5.10.226-android12-9-00047-g4968e29b7f92-ab12786767`
- **构建元信息**：`KBUILD_BUILD_USER=build-user` / `HOST=build-host` / timestamp 复刻原厂

## 阶段

| 阶段 | 内容 |
|---|---|
| M1 | 基线：原厂源码原样 + 原样 gki_defconfig → 验证能开机 + 厂商模块全加载 |
| M2 | M1 + `CONFIG_DEBUG_INFO_BTF=y`（只多 `.BTF` 段，不改生成代码） |
| M3 | M2 + `SYSVIPC/POSIX_MQUEUE`（kABI padding，待 M2 通过后再加） |

阶段由 `configs/stage` 决定（默认 `M1`），也可在 Actions 手动触发时传 `stage`。

## 怎么跑

推送 `main` 即触发 Actions：`repo sync → 拉取 4968e29 → build/build.sh → 打包 →
回传校验数据到 ci-artifacts 分支 → 上传 artifact`。

每次 run 的校验数据在分支 `ci-artifacts` 的 `runs/<run_number>/`：
`config`、`vmlinux.symvers`、`kernel.release`、`selfcheck.txt`、`BUILD-INFO.txt`、`build.log`。
本地用这份 `vmlinux.symvers` 对比手机原厂 222 个 `.ko` 的 `__versions` CRC 基线即可确认 KMI 一致。

Actions 产物（`xaga-kmi-kernel-<run>`）：
- `xaga-gki-5.10.226-<STAGE>-<日期>.zip`：AnyKernel3 boot-only 卡刷包
- `Image` / `Image.gz`

## 刷入与回滚

- 刷入：KernelFlasher / HorizonKernelFlasher 选 zip → 刷到当前槽（b）→ 重启
- 回滚：`kernelsu_patched_20270101_023122.img`（sha256 `b21e0a33...`，原厂内核 + KSU LKM，
  已验证可开机）随时可刷回
- 只改 boot 内 Image，不碰 vendor_boot / vendor_dlkm / ramdisk

## 刷完验证

```sh
uname -r                       # 5.10.226-android12-9-00047-g4968e29b7f92-ab12786767
cat /proc/version
dmesg | grep -iE "disagrees|Unknown symbol"   # 应为空
ls /sys/kernel/btf/vmlinux     # M2 起存在
```
