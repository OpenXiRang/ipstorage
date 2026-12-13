# ipstorage

OpenXiRang `L4` DMA 与块存储控制器域工作区，收敛 6 个独立可寻址逻辑包（并保留吸收变体的完整 Git 历史）：

- `dma`：多通道 DMA 引擎（吸收 `idma`、`udma` 变体历史；总线接口严格移至 `dev_deps`）
- `sata`：SATA 存储控制器（吸收 `ahci`、`ata` 变体历史）
- `sdhci`：SD / eMMC 主控制器（吸收 `sdspi` 变体历史）
- `nvme`：NVMe 队列式块存储控制器
- `ufs`：UFS 闪存控制器
- `scsi`：SCSI 块存储控制器
