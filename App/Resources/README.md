# 内置资源目录

本仓库**不包含**九号官方的固件包和主题包。需要 App 内置固件或主题时，请自行从官方 APK / Release 提取后放到本目录，并在本地构建：

- `mios-tft.bin`
- `Stock_TFT_2.5.15_FullAB_Rollback.bin`
- `xiaomi_os.ntm`（v1.6.4 内置，小米澎湃 OS · 光域，892,132 B）
- `eva_system01.ntm`（v1.6.4 内置，EVA 战术蜂窝，463,316 B）
- `bmw_id8.ntm`（v1.6.4 内置，BMW iDrive 8 主题，950,664 B）
- `ktm_track_big.ntm`（v1.6.4 内置，KTM 赛道·大数字主题，482,000 B）

> 从上游 `miosflasher_v1.6.4.apk` 的 `assets/` 提取即可（`unzip -j miosflasher_v1.6.4.apk 'assets/*' -d App/Resources`）。

这些文件已在 `.gitignore` 中忽略，不会被 `git add` 提交。也可以在 App 中直接「导入本地固件 / 本地主题」。