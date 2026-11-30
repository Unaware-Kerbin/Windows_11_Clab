VENDOR=Microsoft
NAME=Windows
IMAGE_FORMAT=qcow2
IMAGE_GLOB=*.qcow2

# windows11.qcow2 -> vrnetlab/microsoft_windows:windows11
VERSION=$(shell basename $(IMAGE) .qcow2 | tr '[:upper:]' '[:lower:]' | sed 's/[^a-z0-9._-]/-/g')

# This Makefile's own directory. Independent of the caller's working directory
# and of where the vrnetlab checkout sits on disk.
THIS_DIR := $(abspath $(dir $(firstword $(MAKEFILE_LIST))))

# The first word of MAKEFLAGS is the short option cluster ("n" for a dry run).
# A recipe that calls $(MAKE) is executed even during a dry run, and the child
# does not inherit that flag unless it is passed again.
SHORTFLAGS := $(firstword $(MAKEFLAGS))
ifeq ($(findstring -,$(SHORTFLAGS)),)
ifneq ($(SHORTFLAGS),)
REEXEC_FLAGS := -$(SHORTFLAGS)
endif
endif

# `make -f /any/path/Makefile` leaves the working directory elsewhere.
# The shared vrnetlab makefile uses relative paths (docker/, *.qcow2), so
# re-run from this directory before those recipes are parsed.
ifneq ($(abspath $(CURDIR)),$(THIS_DIR))
.PHONY: _reexec
_reexec:
	$(MAKE) -C "$(THIS_DIR)" -f "$(THIS_DIR)/Makefile" $(REEXEC_FLAGS) $(MAKECMDGOALS)
.DEFAULT_GOAL := _reexec
%: _reexec
	@:
else

# Walk parents until a directory contains both makefile.include and common/.
# That is the vrnetlab root, whether this folder is vrnetlab/windows,
# vrnetlab/<group>/windows, or nested further, and whether the checkout is
# /home/<user>/vrnetlab or any other path.
VRNETLAB_ROOT := $(shell dir='$(subst ','\'',$(THIS_DIR))'; \
	while [ "$$dir" != "/" ]; do \
		if [ -f "$$dir/makefile.include" ] && [ -d "$$dir/common" ]; then \
			printf '%s\n' "$$dir"; \
			exit 0; \
		fi; \
		parent=$$(dirname "$$dir"); \
		[ "$$parent" = "$$dir" ] && break; \
		dir=$$parent; \
	done; \
	exit 1)

ifeq ($(strip $(VRNETLAB_ROOT)),)
$(error Could not find a vrnetlab root (makefile.include and common/) above $(THIS_DIR))
endif

include $(VRNETLAB_ROOT)/makefile-sanity.include
include $(VRNETLAB_ROOT)/makefile.include

# `make` installs the ISO (once) and then builds the container image.
# See README.md for WIN_ISO, WIN_DISK, BUILD_DIR, OVMF_CODE, and OVMF_VARS.
.DEFAULT_GOAL := build

.PHONY: build install-qcow2
build: install-qcow2
	$(MAKE) -C "$(THIS_DIR)" -f "$(THIS_DIR)/Makefile" $(REEXEC_FLAGS) docker-image

install-qcow2:
	"$(THIS_DIR)/install-windows.sh"

endif # CURDIR == THIS_DIR
