K ?= /Volumes/GXF-Q-8T/kense/kcl/build/k
PACKAGES := kboot-ddd kboot-config kboot-auth kboot-validation kboot-http kboot-orm kboot-realtime kboot-queue kboot-workflow kboot-inertia kboot-cli kboot

.PHONY: lock audit check test all

lock:
	$(K) lock

audit:
	$(K) audit

test:
	@set -e; for pkg in $(PACKAGES); do \
		echo "=== Testing $$pkg ==="; \
		(cd packages/$$pkg && $(K) test --locked); \
	done

all: lock audit test
