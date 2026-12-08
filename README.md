# ufs

JESD223 UFSHCI 3.1 host controller IP (`RegIf` APB4 slave + optional `RegManager` UTRL DMA).

## Supported Features

- `HCE` controller reset/ready (`HCS.UCRDY`) and UIC `DME_LINKSTARTUP` (`0x16`) -> `HCS.DP`/`UTRLRDY` + `IS.UCCS`.
- `DME_GET` (`0x01`) and `DME_SET` (`0x02`) attribute config registers (`UICARG1..3`).
- SCSI UPIU commands (`0x00` NOP OUT, `0x12` INQUIRY, `0x28` READ10, `0x2A` WRITE10) via PIO (`UTRLDBR`) or `RegManager` DMA (`dma: true`).
