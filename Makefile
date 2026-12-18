K ?= k
CLANG ?= clang
JAVA_BIN ?= /opt/homebrew/opt/openjdk@21/bin
TLA_SKILL ?= /Users/roylin/.gemini/config/plugins/dmoka-skills/skills/model-check-design
SUBMODULES := kboot-ddd kboot-config kboot-auth kboot-validation kboot-http kboot-orm kboot-realtime kboot-queue kboot-workflow kboot-inertia kboot-cli kboot-mesh
PACKAGES := $(SUBMODULES) kboot

.PHONY: lock audit pure-k-check test test-e2e build-cli bench verify verify-large coverage test-kpm-race test-dev-server all

lock:
	@set -e; for pkg in $(SUBMODULES); do \
		(cd packages/$$pkg && $(K) lock >/dev/null); \
	done
	(cd tests/e2e && $(K) lock >/dev/null)
	$(K) lock

audit:
	$(K) audit

pure-k-check:
	@c_files="$$(find packages -name '*.c' -o -name '*.h' -o -name '*.cpp')"; \
	if [ -n "$$c_files" ]; then \
		echo "ERROR: non-pure-K C/C++ source found under packages/: $$c_files"; \
		exit 1; \
	fi; \
	echo "Pure-K gate passed: 0 C/C++ source files under packages/"

test:
	@set -e; for pkg in $(PACKAGES); do \
		echo "=== Testing $$pkg ==="; \
		(cd packages/$$pkg && $(K) test --locked); \
	done

test-e2e:
	@echo "=== Running Full-Platform Native Multi-Threaded E2E Suite ==="
	@cd tests/e2e && $(K) test --build --locked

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
	bash "$(TLA_SKILL)/scripts/model-check-design.sh" "specs/tla/IdempotencyInbox.tla" --config "specs/tla/IdempotencyInbox.cfg"; \
	echo "=== Formal Verify (TLA+ / TLC): WsHubLifecycle ==="; \
	bash "$(TLA_SKILL)/scripts/anchors.sh" "specs/tla/WsHubLifecycle.tla" --repo packages/kboot-realtime; \
	bash "$(TLA_SKILL)/scripts/model-check-design.sh" "specs/tla/WsHubLifecycle.tla" --config "specs/tla/WsHubLifecycle.cfg"

verify-large:
	@set -e; export PATH="$(JAVA_BIN):$$PATH"; \
	for spec in JobQueueLease WorkflowSignal OutboxRelay OptimisticLock JobChainHandoff DistributedLock CircuitBreaker IdempotencyInbox WsHubLifecycle; do \
		echo "=== Formal Verify Large (TLA+ / TLC): $$spec ==="; \
		bash "$(TLA_SKILL)/scripts/model-check-design.sh" "specs/tla/$$spec.tla" --config "specs/tla/$$spec.large.cfg"; \
	done

test-kpm-race:
	bash tests/kpm_cluster/run_kpm_race_e2e.sh

test-dev-server: build-cli
	bash tests/kpm_cluster/test_kboot_dev_e2e.sh

coverage: lock
	python3 scripts/coverage_e2e.py --enforce-min 95.0 --enforce-per-pkg 95.0 --enforce-fn-min 100.0

all: pure-k-check lock audit test test-e2e build-cli
