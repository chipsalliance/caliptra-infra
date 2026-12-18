# Licensed under the Apache-2.0 license

CONFIG_MODULE_SIG=n

KERNEL ?= $(shell uname -r)
KDIR ?= /lib/modules/$(KERNEL)/build
HOSTCC ?= cc

obj-m += caliptra_fpga_hcd.o

all: modules

modules:
	$(MAKE) -C $(KDIR) M=$(CURDIR) modules

modules_install:
	$(MAKE) -C $(KDIR) M=$(CURDIR) modules_install

test:
	$(HOSTCC) -std=gnu11 -Wall -Wextra -Wno-unused-parameter -Werror -Itests -o tests/test_cfhcd tests/test_cfhcd.c
	./tests/test_cfhcd

clean:
	$(MAKE) -C $(KDIR) M=$(CURDIR) clean
	rm -f tests/test_cfhcd
