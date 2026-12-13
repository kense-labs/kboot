K ?= /Volumes/GXF-Q-8T/kense/kcl/build/k
CLANG ?= clang
JAVA_BIN ?= /opt/homebrew/opt/openjdk@21/bin
TLA_SKILL ?= /Users/roylin/.gemini/config/plugins/dmoka-skills/skills/model-check-design
SUBMODULES := kboot-ddd kboot-config kboot-auth kboot-validation kboot-http kboot-orm kboot-realtime kboot-queue kboot-workflow kboot-inertia kboot-cli kboot-mesh
PACKAGES := $(SUBMODULES) kboot

.PHONY: lock audit test test-c-asan build-cli bench verify test-kpm-race test-dev-server all

lock:
	@set -e; for pkg in $(SUBMODULES); do \
		(cd packages/$$pkg && $(K) lock >/dev/null); \
	done
	$(K) lock

audit:
	$(K) audit

test:
	@set -e; for pkg in $(PACKAGES); do \
		echo "=== Testing $$pkg ==="; \
		(cd packages/$$pkg && $(K) test --locked); \
	done

test-c-asan:
	@mkdir -p build
	@printf '/* mock klang.h for C FFI ASan harness */\n' > build/klang.h
	$(CLANG) -Wall -Wextra -Werror -O1 -g -fsanitize=address,undefined -Ibuild \
		packages/kboot-orm/tests/test_sqlite_c_asan.c -lsqlite3 -o build/test_sqlite_c_asan
	./build/test_sqlite_c_asan
	$(CLANG) -Wall -Wextra -Werror -O1 -g -fsanitize=address,undefined -Ibuild \
		tests/test_native_kernels_asan.c -o build/test_native_kernels_asan
	./build/test_native_kernels_asan

build-cli:
	@mkdir -p build
	cd packages/kboot-cli && $(K) build main.k -O3 --lto --cpu=native -o ../../build/kboot
	./build/kboot doctor

bench:
	@mkdir -p packages/kboot/build
	cd packages/kboot && $(K) build benchmarks/bench_kboot.k -O3 --lto --cpu=native -o build/bench_kboot
	./packages/kboot/build/bench_kboot

verify:
	@set -e; export PATH="$(JAVA_BIN):$$PATH"; \
	for spec in JobQueueLease WorkflowSignal OutboxRelay OptimisticLock; do \
		echo "=== Formal Verify (TLA+ / TLC): $$spec ==="; \
		bash "$(TLA_SKILL)/scripts/anchors.sh" "specs/tla/$$spec.tla" --repo .; \
		bash "$(TLA_SKILL)/scripts/model-check-design.sh" "specs/tla/$$spec.tla" --config "specs/tla/$$spec.cfg"; \
	done; \
	echo "=== Formal Verify (TLA+ / TLC): JobChainHandoff ==="; \
	bash "$(TLA_SKILL)/scripts/anchors.sh" "specs/tla/JobChainHandoff.tla" --repo packages/kboot-queue; \
	bash "$(TLA_SKILL)/scripts/model-check-design.sh" "specs/tla/JobChainHandoff.tla" --config "specs/tla/JobChainHandoff.cfg"; \
	echo "=== Formal Verify (TLA+ / TLC): DistributedLock ==="; \
	bash "$(TLA_SKILL)/scripts/anchors.sh" "specs/tla/DistributedLock.tla" --repo packages/kboot-orm; \
	bash "$(TLA_SKILL)/scripts/model-check-design.sh" "specs/tla/DistributedLock.tla" --config "specs/tla/DistributedLock.cfg"; \
	echo "=== Formal Verify (TLA+ / TLC): CircuitBreaker ==="; \
	bash "$(TLA_SKILL)/scripts/anchors.sh" "specs/tla/CircuitBreaker.tla" --repo packages/kboot-mesh; \
	bash "$(TLA_SKILL)/scripts/model-check-design.sh" "specs/tla/CircuitBreaker.tla" --config "specs/tla/CircuitBreaker.cfg"; \
	echo "=== Formal Verify (TLA+ / TLC): IdempotencyInbox ==="; \
	bash "$(TLA_SKILL)/scripts/anchors.sh" "specs/tla/IdempotencyInbox.tla" --repo packages/kboot-mesh; \
	bash "$(TLA_SKILL)/scripts/model-check-design.sh" "specs/tla/IdempotencyInbox.tla" --config "specs/tla/IdempotencyInbox.cfg"

test-kpm-race:
	bash tests/kpm_cluster/run_kpm_race_e2e.sh

test-dev-server: build-cli
	bash tests/kpm_cluster/test_kboot_dev_e2e.sh

all: lock audit test test-c-asan build-cli
