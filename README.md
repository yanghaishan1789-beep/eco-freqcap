# 省电限频·优化版 (Eco FreqCap)

一个 Magisk 模块，通过限制 CPU/GPU 最高频率来降低功耗和发热，在流畅度和续航之间取一个平衡。

当前版本：**v1.8.2**

## 适用设备

- 高通平台，Adreno 840 GPU（默认频点按该机型快照基线调校）
- 已 root 并安装 Magisk 的 Android 设备
- 其他机型请先查看 `config/eco.conf`，把封顶改到本机可用频点、且低于系统当前上限，否则限频不会生效（模块会在日志里警告）

## 默认封顶

| 项目 | 默认值 |
| --- | --- |
| 大核 | 1670400 kHz |
| 超大核 | 1497600 kHz |
| GPU | 646 MHz |

觉得卡可以放宽：超大核 `1632000`、GPU `750`（实际吸附到 726 MHz）。
更省电可以收紧：大核 `1555200`、超大核 `1382400`、GPU `500`。

## 安装

1. 在 Magisk 里刷入发布包 zip，重启。
2. 不要和原版 `eco_freqcap` 同时启用。
3. 尽量只保留一个频率控制方案；多个控制器（模块或 APK）会互相覆盖，模块检测到时会写进日志。

## 验证是否生效

```sh
cat /sys/devices/system/cpu/cpufreq/policy*/scaling_max_freq
cat /sys/class/kgsl/kgsl-3d0/max_gpuclk
cat /data/adb/eco_freqcap/eco.log
```

## 卸载

在 Magisk 里卸载模块即可，脚本会把频率上限恢复到安装时快照的基线值。

## 说明

- 只压低上限，不会顶高厂商/温控已经降下来的频率。
- 配置文件 `config/eco.conf` 热修改生效，`GPU_MAX_MHZ=0` 表示恢复 GPU 上限。
- 刷机有风险，请先确保能在 Magisk 里禁用模块，并保留旧版本包以便回滚。

## 更新记录

见 [CHANGELOG.md](CHANGELOG.md)。
