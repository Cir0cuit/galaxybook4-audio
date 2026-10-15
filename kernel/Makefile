# SPDX-License-Identifier: GPL-2.0
#
# Out-of-tree build of the MAX98390 speaker amplifier driver.
#
#   make                    build against the running kernel
#   make KDIR=/path/to/kernel/build
#   make clean
#
# DKMS uses the Kbuild file directly; this Makefile is for manual builds.

KDIR ?= /lib/modules/$(shell uname -r)/build

all: modules

modules clean:
	$(MAKE) -C $(KDIR) M=$(CURDIR) $@

.PHONY: all modules clean
