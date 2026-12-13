<div align="center">

<h1>ipstorage</h1>

<a href="https://github.com/OpenXiRang/xrspec"><img alt="spec" src="https://img.shields.io/badge/spec-v2.0.0-4C6A92?style=flat-square"></a>
<img alt="layer" src="https://img.shields.io/badge/layer-L4-2E3440?style=flat-square">
<a href="LICENSE-MIT"><img alt="MIT" src="https://img.shields.io/badge/MIT-5E81AC?style=flat-square"></a>
<a href="LICENSE-APACHE"><img alt="Apache-2.0" src="https://img.shields.io/badge/Apache--2.0-6D8CB5?style=flat-square"></a>
<a href="LICENSE-MULAN"><img alt="MulanPSL-2.0" src="https://img.shields.io/badge/MulanPSL--2.0-8FC6D6?style=flat-square"></a>

<sub>Queue · Burst · Fence — DMA, SATA, SDHCI, NVMe, UFS, and SCSI engines. (6 packages).</sub>

</div>

<hr>

<h3>Packages</h3>

<div align="center">
<table>
<tr><th align="center" valign="middle"><small><small>Package</small></small></th><th align="center" valign="middle"><small><small>Maturity</small></small></th><th align="center" valign="middle"><small><small>Summary</small></small></th></tr>
<tr><td align="center" valign="middle"><small><small><code>dma</code></small></small></td><td align="center" valign="middle"><small><small><code>formal</code></small></small></td><td align="center" valign="middle"><small><small>Multi-channel DMA controller with scatter-gather linked lists, fixed-address burst, and peripheral DREQ handshaking.</small></small></td></tr>
<tr><td align="center" valign="middle"><small><small><code>nvme</code></small></small></td><td align="center" valign="middle"><small><small><code>simulated</code></small></small></td><td align="center" valign="middle"><small><small>NVMe 1.4 controller supporting CC/CSTS, INTMS/INTMC, Admin/NVM PIO, and optional RegManager SQ/CQ DMA.</small></small></td></tr>
<tr><td align="center" valign="middle"><small><small><code>sata</code></small></small></td><td align="center" valign="middle"><small><small><code>simulated</code></small></small></td><td align="center" valign="middle"><small><small>LiteSATA-inspired OOB initialization FSM and GF(2) FIS CRC-32 engine wrapped onto LiteX CSR.</small></small></td></tr>
<tr><td align="center" valign="middle"><small><small><code>scsi</code></small></small></td><td align="center" valign="middle"><small><small><code>simulated</code></small></small></td><td align="center" valign="middle"><small><small>Parameterized SCSI host bus adapter executing SPC/SBC CDB opcodes with SENSE reporting and optional multi-LUN.</small></small></td></tr>
<tr><td align="center" valign="middle"><small><small><code>sdhci</code></small></small></td><td align="center" valign="middle"><small><small><code>simulated</code></small></small></td><td align="center" valign="middle"><small><small>SD host controller with the register layout of the Linux sdhci driver, a one-bit bus and single-block PIO transfers.</small></small></td></tr>
<tr><td align="center" valign="middle"><small><small><code>ufs</code></small></small></td><td align="center" valign="middle"><small><small><code>simulated</code></small></small></td><td align="center" valign="middle"><small><small>JESD223 UFSHCI host controller supporting HCE, UIC link startup, UPIU SCSI commands, and optional RegManager DMA.</small></small></td></tr>
</table>
</div>

<h3>Verify</h3>

```console
$ xirang lint <package>
$ xirang test <package>
```

<hr>

<h3>License</h3>

Licensed under [MIT](LICENSE-MIT), [Apache-2.0](LICENSE-APACHE), or [MulanPSL-2.0](LICENSE-MULAN).
