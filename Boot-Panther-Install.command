#!/bin/zsh
set -e
cd /Users/toddbruss/Documents/GitHub/BeigeBox
# Panther 10.3 Disk 1 with a Tiger BootX 74.1 Apple_Rhapsody_Loader partition appended
# and the CD's Extensions folder date set one second before Extensions.mkext (BootX mkext rule).
exec .build/release/BeigeBox \
  --rom 'roms/1997-11 - 78F57389 - Power Mac G3 (v3).ROM' \
  --cdrom disks/Panther-10.3-Disk1-direct-boot.iso \
  --disk Panther-blank-6GB-20261215-093313.img --new-disk-mib 6144 \
  --nvram Panther-blank-6GB-20261215-093313.nvram \
  --direct-boot flat --boot-args '/boot-disk:9,\mach_kernel -v rd=disk1s0s9' \
  --ram-mib 512 --cpu-speed 4.5 --jit on --graphics direct \
  --ethernet off --survey --display --steps 100000000000000
