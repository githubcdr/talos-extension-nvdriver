REGISTRY ?= ghcr.io
USERNAME ?= local
IMAGE_NAME ?= talos-ext-nvdriver
EXTENSION_VERSION ?= 0.1.0
TALOS_VERSION ?= v1.14.5
TALOS_PKGS_REF ?= f4bda77
LINUX_VERSION ?= 6.18.58
NVDRIVER_REF ?= 71baab8e528ed630fa46049f1df246aac608145c
RUST_VERSION ?= 1.100.0
BUILD_BRIDGES ?= 1
PLATFORM ?= linux/amd64
PUSH ?= false

IMAGE_REF ?= $(REGISTRY)/$(USERNAME)/$(IMAGE_NAME):$(EXTENSION_VERSION)-$(TALOS_VERSION)
INSTALLER_IMAGE_REF ?= $(REGISTRY)/$(USERNAME)/talos-installer-nvdriver:$(TALOS_VERSION)
OUT_DIR ?= _out

BUILD_ARGS = \
	--build-arg RUST_VERSION=$(RUST_VERSION) \
	--build-arg NVDRIVER_REF=$(NVDRIVER_REF) \
	--build-arg TALOS_PKGS_REF=$(TALOS_PKGS_REF) \
	--build-arg LINUX_VERSION=$(LINUX_VERSION) \
	--build-arg BUILD_BRIDGES=$(BUILD_BRIDGES) \
	--build-arg EXTENSION_VERSION=$(EXTENSION_VERSION)-$(TALOS_VERSION)

.PHONY: help build push export-rootfs validate installer clean

help:
	@echo "Talos System Extension for QuixiAI/nvdriver (nvidia_rs.ko)"
	@echo ""
	@echo "Targets:"
	@echo "  make build          Build the Talos system extension OCI image ($(IMAGE_REF))"
	@echo "  make push           Build and push the extension OCI image ($(IMAGE_REF))"
	@echo "  make export-rootfs  Export extension filesystem to $(OUT_DIR)/rootfs-export"
	@echo "  make validate       Validate exported extension layout and manifest"
	@echo "  make installer      Build a Talos installer image embedding $(IMAGE_REF) via imager"
	@echo "  make clean          Remove $(OUT_DIR)"
	@echo ""
	@echo "Key variables (override on command line):"
	@echo "  PLATFORM=$(PLATFORM)  (supports linux/amd64, linux/arm64)"
	@echo "  TALOS_VERSION=$(TALOS_VERSION)"
	@echo "  TALOS_PKGS_REF=$(TALOS_PKGS_REF)"
	@echo "  LINUX_VERSION=$(LINUX_VERSION)"
	@echo "  NVDRIVER_REF=$(NVDRIVER_REF)"
	@echo "  BUILD_BRIDGES=$(BUILD_BRIDGES)"

build:
	docker buildx build \
		--platform $(PLATFORM) \
		--provenance=false \
		--sbom=false \
		$(BUILD_ARGS) \
		-t $(IMAGE_REF) \
		$(if $(filter true,$(PUSH)),--push,--load) \
		.

push:
	$(MAKE) build PUSH=true

export-rootfs:
	mkdir -p $(OUT_DIR)/rootfs-export
	docker buildx build \
		--platform $(PLATFORM) \
		--provenance=false \
		--sbom=false \
		$(BUILD_ARGS) \
		--output type=local,dest=$(OUT_DIR)/rootfs-export \
		.

validate:
	./scripts/validate-extension.sh $(OUT_DIR)/rootfs-export

installer:
	mkdir -p $(OUT_DIR)
	docker run --rm -t -v $(PWD)/$(OUT_DIR):/out \
		ghcr.io/siderolabs/imager:$(TALOS_VERSION) installer \
		--arch $(patsubst linux/%,%,$(firstword $(subst ,,$(PLATFORM)))) \
		--system-extension-image $(IMAGE_REF)
	@echo "Installer tarball written to $(OUT_DIR)/"

clean:
	rm -rf $(OUT_DIR)
