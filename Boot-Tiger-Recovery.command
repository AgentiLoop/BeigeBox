#!/bin/zsh
set -e
cd /Users/toddbruss/Documents/GitHub/BeigeBox
exec .build/release/BeigeBox \
  --rom 'roms/1997-11 - 78F57389 - Power Mac G3 (v3).ROM' \
  --disk Tiger-boot-recovery.img \
  --nvram Tiger-boot-recovery.nvram \
  --direct-boot flat --boot-args '/boot-disk:3,\mach_kernel -v rd=disk0s3' \
  --ram-mib 512 --cpu-speed 4.5 --jit off --graphics mach \
  --ethernet off --survey --display --steps 100000000000000
