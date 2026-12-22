K ?= k
CLANG ?= clang
JAVA_BIN ?= /opt/homebrew/opt/openjdk@21/bin
TLA_SKILL ?= /Users/roylin/.gemini/config/plugins/dmoka-skills/skills/model-check-design
SUBMODULES := kboot-ddd kboot-config kboot-auth kboot-validation kboot-http kboot-orm kboot-realtime kboot-queue kboot-workflow kboot-inertia kboot-cli kboot-mesh
PACKAGES := $(SUBMODULES) kboot

.PHONY: deps lock audit pure-k-check test test-examples test-fuzz test-soak test-e2e test-pg-rls test-live-infra build-cli bench verify verify-large coverage test-kpm-race test-dev-server site ci-kact all

# Populate the cache at the committed revisions before the offline CI stages.
deps:
	@set -e; for dir in . $(addprefix packages/,$(PACKAGES)) tests/e2e tests/kpm_cluster examples/orders_api examples/taskboard_realtime examples/payout_saga examples/saas_console; do \
		(cd $$dir && $(K) install --locked); \
	done

lock:
	@set -e; for pkg in $(PACKAGES); do \
		(cd packages/$$pkg && $(K) lock >/dev/null); \
	done
	@set -e; for ex in orders_api taskboard_realtime payout_saga saas_console; do \
		(cd examples/$$ex && $(K) lock >/dev/null); \
	done
	(cd tests/e2e && $(K) lock >/dev/null)
	(cd tests/kpm_cluster && $(K) lock >/dev/null)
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
	$(K) test --offline --locked --build --require-tests tests/public
	@set -e; for pkg in $(PACKAGES); do \
		echo "=== Testing $$pkg ==="; \
		(cd packages/$$pkg && $(K) test --offline --locked --require-tests); \
	done

test-examples:
	@set -e; for ex in orders_api taskboard_realtime payout_saga saas_console; do \
		echo "=== Testing example $$ex ==="; \
		(cd examples/$$ex && $(K) check main.k --locked --offline && $(K) test --offline --locked --require-tests); \
	done

test-e2e:
	@echo "=== Running Full-Platform Native Multi-Threaded E2E Suite ==="
	@cd tests/e2e && $(K) test --build --offline --locked --require-tests

test-fuzz:
	@echo "=== Running Adversarial Protocol Fuzzing Suite (HTTP/Multipart/JWT/WS/W3C/Redact) ==="
	@cd tests/e2e && $(K) test test_protocol_fuzz.k --offline --locked --require-tests

test-soak:
	@echo "=== Running Sustained Soak, Gzip, In-Flight Drain & Lifecycle Hooks E2E ==="
	@cd tests/e2e && $(K) test test_soak_and_drain.k --offline --locked --require-tests

test-pg-rls:
	@echo "=== Running Live PostgreSQL 16 SCRAM-SHA-256 + FORCE RLS DbPool E2E ==="
	@bash tests/e2e/run_pg_rls_e2e.sh

test-live-infra:
	@echo "=== Running Live Redis + KMQ + KFS Kense OS Infrastructure E2E ==="
	@bash tests/e2e/run_live_infra_e2e.sh

build-cli:
	@mkdir -p build
	cd packages/kboot-cli && $(K) build main.k --locked --offline -O3 --lto --cpu=native -o ../../build/kboot
	./build/kboot doctor

bench:
	@mkdir -p packages/kboot/build
	cd packages/kboot && $(K) build benchmarks/bench_kboot.k --locked --offline -O3 --lto --cpu=native -o build/bench_kboot
	./packages/kboot/build/bench_kboot

verify:
	python3 scripts/check_bounds.py
	JAVA="$(JAVA_BIN)/java" python3 scripts/check_snapshot.py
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
	bash "$(TLA_SKILL)/scripts/model-check-design.sh" "specs/tla/WsHubLifecycle.tla" --config "specs/tla/WsHubLifecycle.cfg"; \
	echo "=== Formal Verify (TLA+ / TLC): TenantPoolIsolation ==="; \
	bash "$(TLA_SKILL)/scripts/anchors.sh" "specs/tla/TenantPoolIsolation.tla" --repo packages/kboot-orm; \
	bash "$(TLA_SKILL)/scripts/model-check-design.sh" "specs/tla/TenantPoolIsolation.tla" --config "specs/tla/TenantPoolIsolation.cfg"; \
	echo "=== Formal Verify (TLA+ / TLC): StreamConsumerOffset ==="; \
	bash "$(TLA_SKILL)/scripts/anchors.sh" "specs/tla/StreamConsumerOffset.tla" --repo packages/kboot-mesh; \
	bash "$(TLA_SKILL)/scripts/model-check-design.sh" "specs/tla/StreamConsumerOffset.tla" --config "specs/tla/StreamConsumerOffset.cfg"; \
	echo "=== Formal Verify (TLA+ / TLC): WorkflowBudgetCancel ==="; \
	bash "$(TLA_SKILL)/scripts/anchors.sh" "specs/tla/WorkflowBudgetCancel.tla" --repo packages/kboot-workflow; \
	bash "$(TLA_SKILL)/scripts/model-check-design.sh" "specs/tla/WorkflowBudgetCancel.tla" --config "specs/tla/WorkflowBudgetCancel.cfg"; \
	echo "=== Formal Verify (TLA+ / TLC): TlsCertRotation ==="; \
	bash "$(TLA_SKILL)/scripts/anchors.sh" "specs/tla/TlsCertRotation.tla" --repo packages/kboot-http; \
	bash "$(TLA_SKILL)/scripts/model-check-design.sh" "specs/tla/TlsCertRotation.tla" --config "specs/tla/TlsCertRotation.cfg"; \
	echo "=== Formal Verify (TLA+ / TLC): LayeredCacheInvalidation ==="; \
	bash "$(TLA_SKILL)/scripts/anchors.sh" "specs/tla/LayeredCacheInvalidation.tla" --repo packages/kboot-realtime; \
	bash "$(TLA_SKILL)/scripts/model-check-design.sh" "specs/tla/LayeredCacheInvalidation.tla" --config "specs/tla/LayeredCacheInvalidation.cfg"; \
	echo "=== Formal Verify (TLA+ / TLC): NestedTxSavepoint ==="; \
	bash "$(TLA_SKILL)/scripts/anchors.sh" "specs/tla/NestedTxSavepoint.tla" --repo packages/kboot-orm; \
	bash "$(TLA_SKILL)/scripts/model-check-design.sh" "specs/tla/NestedTxSavepoint.tla" --config "specs/tla/NestedTxSavepoint.cfg"; \
	echo "=== Formal Verify (TLA+ / TLC): MigrationLedger ==="; \
	bash "$(TLA_SKILL)/scripts/anchors.sh" "specs/tla/MigrationLedger.tla" --repo packages/kboot-orm; \
	bash "$(TLA_SKILL)/scripts/model-check-design.sh" "specs/tla/MigrationLedger.tla" --config "specs/tla/MigrationLedger.cfg"; \
	echo "=== Formal Verify (TLA+ / TLC): UpgradeRollback ==="; \
	bash "$(TLA_SKILL)/scripts/anchors.sh" "specs/tla/UpgradeRollback.tla" --repo packages/kboot-orm; \
	bash "$(TLA_SKILL)/scripts/model-check-design.sh" "specs/tla/UpgradeRollback.tla" --config "specs/tla/UpgradeRollback.cfg"; \
	echo "=== Formal Verify (TLA+ / TLC): ServiceCredentialRotation ==="; \
	bash "$(TLA_SKILL)/scripts/anchors.sh" "specs/tla/ServiceCredentialRotation.tla" --repo packages/kboot-auth; \
	bash "$(TLA_SKILL)/scripts/model-check-design.sh" "specs/tla/ServiceCredentialRotation.tla" --config "specs/tla/ServiceCredentialRotation.cfg"; \
	echo "=== Formal Verify (TLA+ / TLC): QuotaReservation ==="; \
	bash "$(TLA_SKILL)/scripts/anchors.sh" "specs/tla/QuotaReservation.tla" --repo packages/kboot-orm; \
	bash "$(TLA_SKILL)/scripts/model-check-design.sh" "specs/tla/QuotaReservation.tla" --config "specs/tla/QuotaReservation.cfg"; \
	echo "=== Formal Verify (TLA+ / TLC): AsyncTaskCancelDispose ==="; \
	bash "$(TLA_SKILL)/scripts/anchors.sh" "specs/tla/AsyncTaskCancelDispose.tla" --repo packages/kboot-http; \
	bash "$(TLA_SKILL)/scripts/model-check-design.sh" "specs/tla/AsyncTaskCancelDispose.tla" --config "specs/tla/AsyncTaskCancelDispose.cfg"; \
	echo "=== Formal Verify (TLA+ / TLC): AsyncFanoutTimeout ==="; \
	bash "$(TLA_SKILL)/scripts/anchors.sh" "specs/tla/AsyncFanoutTimeout.tla" --repo packages/kboot-mesh; \
	bash "$(TLA_SKILL)/scripts/model-check-design.sh" "specs/tla/AsyncFanoutTimeout.tla" --config "specs/tla/AsyncFanoutTimeout.cfg"; \
	echo "=== Formal Verify (TLA+ / TLC): AsyncJobLeaseCancel ==="; \
	bash "$(TLA_SKILL)/scripts/anchors.sh" "specs/tla/AsyncJobLeaseCancel.tla" --repo packages/kboot-queue; \
	bash "$(TLA_SKILL)/scripts/model-check-design.sh" "specs/tla/AsyncJobLeaseCancel.tla" --config "specs/tla/AsyncJobLeaseCancel.cfg"; \
	echo "=== Formal Verify (TLA+ / TLC): AsyncServerShutdownDrain ==="; \
	bash "$(TLA_SKILL)/scripts/anchors.sh" "specs/tla/AsyncServerShutdownDrain.tla" --repo packages/kboot-http; \
	bash "$(TLA_SKILL)/scripts/model-check-design.sh" "specs/tla/AsyncServerShutdownDrain.tla" --config "specs/tla/AsyncServerShutdownDrain.cfg"; \
	echo "=== Formal Verify (TLA+ / TLC): JwksKeyRotation ==="; \
	bash "$(TLA_SKILL)/scripts/anchors.sh" "specs/tla/JwksKeyRotation.tla" --repo packages/kboot-auth; \
	bash "$(TLA_SKILL)/scripts/model-check-design.sh" "specs/tla/JwksKeyRotation.tla" --config "specs/tla/JwksKeyRotation.cfg"; \
	echo "=== Formal Verify (TLA+ / TLC): PgAsyncPool ==="; \
	bash "$(TLA_SKILL)/scripts/anchors.sh" "specs/tla/PgAsyncPool.tla" --repo packages/kboot-orm; \
	bash "$(TLA_SKILL)/scripts/model-check-design.sh" "specs/tla/PgAsyncPool.tla" --config "specs/tla/PgAsyncPool.cfg"; \
	echo "=== Formal Verify (TLA+ / TLC): AsyncBulkheadIsolation ==="; \
	bash "$(TLA_SKILL)/scripts/anchors.sh" "specs/tla/AsyncBulkheadIsolation.tla" --repo packages/kboot-mesh; \
	bash "$(TLA_SKILL)/scripts/model-check-design.sh" "specs/tla/AsyncBulkheadIsolation.tla" --config "specs/tla/AsyncBulkheadIsolation.cfg"; \
	echo "=== Formal Verify (TLA+ / TLC): AsyncKeepAliveDrain ==="; \
	bash "$(TLA_SKILL)/scripts/anchors.sh" "specs/tla/AsyncKeepAliveDrain.tla" --repo packages/kboot-http; \
	bash "$(TLA_SKILL)/scripts/model-check-design.sh" "specs/tla/AsyncKeepAliveDrain.tla" --config "specs/tla/AsyncKeepAliveDrain.cfg"; \
	echo "=== Formal Verify (TLA+ / TLC): PgTlsHandshake ==="; \
	bash "$(TLA_SKILL)/scripts/anchors.sh" "specs/tla/PgTlsHandshake.tla" --repo packages/kboot-orm; \
	bash "$(TLA_SKILL)/scripts/model-check-design.sh" "specs/tla/PgTlsHandshake.tla" --config "specs/tla/PgTlsHandshake.cfg"; \
	echo "=== Formal Verify (TLA+ / TLC): GracefulLifecycle ==="; \
	bash "$(TLA_SKILL)/scripts/anchors.sh" "specs/tla/GracefulLifecycle.tla" --repo packages/kboot-config; \
	bash "$(TLA_SKILL)/scripts/model-check-design.sh" "specs/tla/GracefulLifecycle.tla" --config "specs/tla/GracefulLifecycle.cfg"; \
	echo "=== Formal Verify (TLA+ / TLC): PgAsyncTxGuard ==="; \
	bash "$(TLA_SKILL)/scripts/anchors.sh" "specs/tla/PgAsyncTxGuard.tla" --repo packages/kboot-orm; \
	bash "$(TLA_SKILL)/scripts/model-check-design.sh" "specs/tla/PgAsyncTxGuard.tla" --config "specs/tla/PgAsyncTxGuard.cfg"; \
	echo "=== Formal Verify (TLA+ / TLC): TotpReplayGuard ==="; \
	bash "$(TLA_SKILL)/scripts/anchors.sh" "specs/tla/TotpReplayGuard.tla" --repo packages/kboot-auth; \
	bash "$(TLA_SKILL)/scripts/model-check-design.sh" "specs/tla/TotpReplayGuard.tla" --config "specs/tla/TotpReplayGuard.cfg"; \
	echo "=== Formal Verify (TLA+ / TLC): TokenBucketLimiter ==="; \
	bash "$(TLA_SKILL)/scripts/anchors.sh" "specs/tla/TokenBucketLimiter.tla" --repo packages/kboot-mesh; \
	bash "$(TLA_SKILL)/scripts/model-check-design.sh" "specs/tla/TokenBucketLimiter.tla" --config "specs/tla/TokenBucketLimiter.cfg"; \
	echo "=== Formal Verify (TLA+ / TLC): AsyncWorkerPoolDrain ==="; \
	bash "$(TLA_SKILL)/scripts/anchors.sh" "specs/tla/AsyncWorkerPoolDrain.tla" --repo packages/kboot-queue; \
	bash "$(TLA_SKILL)/scripts/model-check-design.sh" "specs/tla/AsyncWorkerPoolDrain.tla" --config "specs/tla/AsyncWorkerPoolDrain.cfg"; \
	echo "=== Formal Verify (TLA+ / TLC): DiGraphResolution ==="; \
	bash "$(TLA_SKILL)/scripts/anchors.sh" "specs/tla/DiGraphResolution.tla" --repo packages/kboot-config; \
	bash "$(TLA_SKILL)/scripts/model-check-design.sh" "specs/tla/DiGraphResolution.tla" --config "specs/tla/DiGraphResolution.cfg"

verify-large:
	@set -e; export PATH="$(JAVA_BIN):$$PATH"; \
	for spec in JobQueueLease WorkflowSignal OutboxRelay OptimisticLock JobChainHandoff DistributedLock CircuitBreaker IdempotencyInbox WsHubLifecycle TenantPoolIsolation StreamConsumerOffset WorkflowBudgetCancel TlsCertRotation LayeredCacheInvalidation NestedTxSavepoint MigrationLedger UpgradeRollback ServiceCredentialRotation QuotaReservation AsyncTaskCancelDispose AsyncFanoutTimeout AsyncJobLeaseCancel AsyncServerShutdownDrain JwksKeyRotation PgAsyncPool AsyncBulkheadIsolation AsyncKeepAliveDrain PgTlsHandshake GracefulLifecycle PgAsyncTxGuard TotpReplayGuard TokenBucketLimiter AsyncWorkerPoolDrain DiGraphResolution; do \
		echo "=== Formal Verify Large (TLA+ / TLC): $$spec ==="; \
		bash "$(TLA_SKILL)/scripts/model-check-design.sh" "specs/tla/$$spec.tla" --config "specs/tla/$$spec.large.cfg"; \
	done

test-kpm-race:
	bash tests/kpm_cluster/run_kpm_race_e2e.sh

test-dev-server: build-cli
	bash tests/kpm_cluster/test_kboot_dev_e2e.sh

coverage: audit
	python3 scripts/coverage_e2e.py --enforce-min 95.0 --enforce-per-pkg 95.0 --enforce-fn-min 100.0

site:
	python3 docs/site/build.py --out build/site --check

ci-kact:
	kact --validate -W .github/workflows/ci.yml
	kact --strict -W .github/workflows/ci.yml -P self-hosted=-self-hosted --bind

all: pure-k-check audit test test-fuzz test-e2e build-cli
