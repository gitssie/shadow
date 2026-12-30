# Public tests: pure-C checks + static contract scripts only. The full
# engine-linked harness (detector/adversary/fuzz/device batteries) lives
# in the private repo; see tests/README.md.

# Pure-C check for the svc path-munging logic (path_rewrite.c — no
# Foundation, so it compiles and runs on any host, macOS or Linux).
verify-path-rewrite:
	$(CC) -std=c99 -Wall -Wextra -o /tmp/shadow-rewrite-test \
		verify-path-rewrite.c ../src/ShadowCore.dylib/hooks/Universal/path_rewrite.c
	/tmp/shadow-rewrite-test

verify-runtime-image-identity:
	$(CC) -std=c11 -Wall -Wextra -Werror RuntimeImageIdentityTests.c -o /tmp/shadow-runtime-image-identity-test
	/tmp/shadow-runtime-image-identity-test

# Host check for staged realpath output: denied resolutions never reach the
# caller buffer, while approved strings are copied completely and bounded.
verify-realpath-buffer:
	$(CC) -std=c99 -Wall -Wextra -o /tmp/shadow-realpath-buffer-test \
		verify-realpath-buffer.c ../src/ShadowCore.dylib/hooks/Universal/path_rewrite.c
	/tmp/shadow-realpath-buffer-test

# Host check of the actual fstatat/faccessat hook bodies with policy doubles.
verify-at-path-rewrite:
	python3 verify-at-path-rewrite.py

# Host check of the real chflags/lchflags/fchflags hook bodies with policy doubles.
verify-chflags:
	python3 verify-chflags.py

# Pin path-string directory-listing denials to Cocoa's absent-file read error.
verify-foundation-fm-listing:
	python3 verify-foundation-fm-listing.py

# Pin both Foundation filesystem-attribute denials to Cocoa's absent-file error.
verify-foundation-fsattrs:
	python3 verify-foundation-fsattrs.py

# Pin both NSURL resource-value read denials to Cocoa's absent-file read code.
verify-nsurl-values:
	python3 verify-nsurl-values.py

# Host check of the actual lexical path standardizer with pinned spellings.
verify-path-standardize:
	python3 verify-path-standardize.py

verify-stock-cryptex:
	python3 verify-stock-cryptex.py

verify-cryptex-standardize:
	python3 verify-cryptex-standardize.py

.PHONY: verify-stock-cryptex verify-cryptex-standardize

# Host check of the actual fresh fd/DIR path-policy bodies with mutation doubles.
verify-fd-path-freshness:
	python3 verify-fd-path-freshness.py

# Host check of the actual process-policy bodies (classification caches, pid
# list compaction, MIB classifier, boot-args answer) with kinfo doubles.
verify-proc-policy:
	python3 verify-proc-policy.py

# Host check of the actual raw-SVC add-image callback and initializer bodies.
verify-svc-self-image:
	python3 verify-svc-self-image.py

# Host check of the actual accessx_np/SYS_access_extended batch filter with
# predicate doubles and kernel-shaped descriptor buffers.
verify-accessx-filter:
	python3 verify-accessx-filter.py

# Pure-C mount-record filter.
verify-mount-filter:
	$(CC) -std=c99 -Wall -Wextra -o /tmp/shadow-mount-filter-test \
		verify-mount-filter.c
	/tmp/shadow-mount-filter-test

# Host check of the restricted-image span and svc branch-encoding decisions:
# extracts the real bodies (and their constants) from the hook sources and
# drives them with synthetic Mach-O images.
verify-image-span:
	python3 verify-image-span.py

# Host check of the actual KERN_PROCARGS2 payload filter, driven with payloads
# in the kernel's documented string layout (and with the pointer-array shape it
# must never trust again).
verify-procargs-filter:
	python3 verify-procargs-filter.py

# Pure-C check for the anti-fishhook journal/repair core (rebind_slots.h).
verify-rebind-repair:
	python3 verify-late-image-replay.py
	$(CC) -std=c99 -Wall -Wextra -pthread -o /tmp/shadow-rebind-test \
		verify-rebind-repair.c
	/tmp/shadow-rebind-test
	$(CC) -std=c99 -Wall -Wextra -Werror verify-rebind-import-index.c -o /tmp/shadow-rebind-import-index-test
	/tmp/shadow-rebind-import-index-test

THEOS ?= /opt/theos
SHADOW_LANE ?= rootless
include ../build-support/hookkit.mk
# Host regression pin for copy-source backing aliases and denial shape.
verify-copy-source-policy:
	python3 verify-copy-source-policy.py

# Static contract checks (CWD-agnostic: every script cds to the repo root).
lane-contract:
	sh verify-lane-contract.sh

hook-matrix:
	sh verify-hook-matrix.sh

syscall-meta:
	sh verify-syscall-meta.sh

settings-structure:
	sh verify-settings-structure.sh

# Optional Foundation check; not a dependency of the portable host suite.
settings-behavior:
	python3 verify-settings-behavior.py $(if $(GNUSTEP_IMAGE),--docker $(GNUSTEP_IMAGE),)

.PHONY: settings-behavior

verify-fingerprint:
	python3 verify-manager-apps.py
	python3 verify-fingerprint-manager.py
	python3 verify-fingerprint-config-runtime.py
	python3 verify-fingerprint-localization-config.py
	python3 verify-fingerprint-localization-selection.py
	python3 verify-fingerprint-localization-runtime.py
	python3 verify-fingerprint-contacts.py
	python3 verify-fingerprint-advertising.py
	python3 verify-fingerprint-resources.py
	python3 verify-fingerprint-preferences.py
	python3 verify-preference-installation.py
	python3 verify-localization-bootstrap.py
	HOOKKIT_INCLUDE="$(patsubst -I%,%,$(SHADOW_HOOKKIT_CFLAGS))" python3 verify-localization-function-hook.py
	python3 verify-fingerprint-localization-webkit.py
	python3 verify-localization-web-timezone.py
	python3 verify-fingerprint-digest.py
	python3 verify-fingerprint-raw-memory.py
	python3 verify-fingerprint-system-version.py
	python3 verify-fingerprint-idfv.py
	python3 verify-fingerprint-identity-settings.py
	python3 verify-fingerprint-identity-storage.py
	python3 verify-fingerprint-storage.py
	python3 verify-fingerprint-gps-runtime.py
	python3 verify-map-defaults.py
	python3 verify-fingerprint-interfaces.py
	python3 verify-receipts.py
	python3 verify-fingerprint-memory.py
	python3 verify-fingerprint-environment.py
	python3 verify-fingerprint-version.py
	python3 verify-fingerprint-network.py
	python3 verify-network-user-agent-cache.py
	python3 verify-web-user-agent.py
	python3 verify-fingerprint-webkit.py
	python3 verify-web-clipboard.py

.PHONY: verify-fingerprint

verify-curl-transport:
	python3 verify-transport-diagnostics-disabled.py
	python3 verify-curl-profile-selection.py
	python3 verify-curl-diagnostics.py
	python3 verify-network-diagnostics.py
	python3 verify-web-frame-diagnostics.py
	python3 verify-web-cookie-diagnostics.py
	python3 verify-web-cookie-bridge.py
	python3 verify-curl-initialization.py
	python3 verify-transport-bootstrap.py
	python3 verify-networking-session.py

.PHONY: verify-curl-transport

verify-cleanup:
	python3 verify-reset-baseline.py
	python3 verify-documents-reset.py
	python3 verify-process-stop.py
	python3 verify-cleanup-engine.py
	python3 verify-safari-website-data.py
	python3 verify-ownership-diagnostics.py
	python3 verify-entitlement-der.py
	python3 verify-cleanup-service.py

.PHONY: verify-cleanup

# Optional macOS integration check of the actual AppState archive and store.
verify-app-state:
	python3 verify-state-transition-wait.py
	$(MAKE) verify-directory-exchange
	python3 verify-app-state.py
	python3 verify-archive-links.py
	python3 verify-archive-recovery.py
	python3 verify-backup-capture-boundary.py
	python3 verify-app-state-progress.py
	python3 verify-app-state-index.py
	python3 verify-app-state-index-integration.py
	python3 verify-state-durability.py
	python3 verify-cookie-jar.py

verify-directory-exchange:
	@work=$$(mktemp -d "$${TMPDIR:-/tmp}/shadow-directory-exchange.XXXXXX") || exit; \
	trap 'rm -rf "$$work"' EXIT; \
	$(CC) -std=c11 -D_DARWIN_C_SOURCE -Wall -Wextra -Werror -Dfsync=SHDWTestFsync -c ../src/AppState/DirectoryExchange.c -o "$$work/exchange.o" && \
	$(CC) -std=c11 -D_DARWIN_C_SOURCE -Wall -Wextra -Werror DirectoryExchangeTests.c "$$work/exchange.o" -o "$$work/test" && "$$work/test"

.PHONY: verify-app-state verify-directory-exchange

verify-backups: verify-app-state
	python3 verify-app-state-client.py
	python3 verify-external-catalog.py
	python3 verify-backup-service.py
	python3 verify-backup-query-request.py
	python3 verify-backup-pagination.py
	python3 verify-backup-prompt.py
	python3 verify-backup-business.py
	python3 verify-backup-selection.py
	python3 verify-backup-details.py
	python3 verify-backup-delete-lock.py
	python3 verify-backup-keychain.py
	python3 verify-state-backend.py

.PHONY: verify-backups

# Compile the identifier arrays and check their data and consumer wiring.
jb-identifiers:
	python3 verify-jb-identifiers.py

verify-environment-storage:
	python3 verify-environment-storage.py

verify-rules-generation:
	python3 verify-rules-generation.py

verify-plugin-table:
	python3 verify-plugin-table.py

verify-binary-compat:
	bash BinaryCompatTests.sh

# The matrix's own stale-entry detector must fail on a deliberate drift entry.
hook-matrix-selftest:
	@if sh verify-hook-matrix.sh --selftest-drift >/tmp/shadow-matrix-selftest.log 2>&1; then \
		echo 'MATRIX SELFTEST: stale entry was not detected'; exit 1; \
	fi
	@grep -q 'MATRIX STALE' /tmp/shadow-matrix-selftest.log || { \
		echo 'MATRIX SELFTEST: failure was not the stale-entry path'; exit 1; }

test: verify-realpath-buffer verify-path-rewrite verify-at-path-rewrite verify-chflags verify-foundation-fsattrs verify-foundation-fm-listing verify-nsurl-values verify-path-standardize verify-fd-path-freshness verify-proc-policy verify-svc-self-image verify-accessx-filter verify-image-span verify-mount-filter verify-rebind-repair verify-procargs-filter verify-copy-source-policy lane-contract hook-matrix hook-matrix-selftest syscall-meta settings-structure jb-identifiers verify-environment-storage verify-rules-generation verify-plugin-table verify-binary-compat

test: verify-runtime-image-identity verify-stock-cryptex

clean:
	rm -f harness harness.d
.PHONY: test verify-realpath-buffer verify-path-rewrite verify-at-path-rewrite verify-chflags verify-foundation-fsattrs verify-foundation-fm-listing verify-nsurl-values verify-path-standardize verify-fd-path-freshness verify-proc-policy verify-svc-self-image verify-accessx-filter verify-image-span verify-procargs-filter verify-mount-filter verify-rebind-repair verify-procargs-filter verify-copy-source-policy lane-contract hook-matrix hook-matrix-selftest syscall-meta settings-structure jb-identifiers verify-environment-storage verify-rules-generation verify-plugin-table verify-binary-compat clean

.PHONY: test verify-runtime-image-identity verify-realpath-buffer verify-path-rewrite verify-at-path-rewrite verify-path-standardize verify-fd-path-freshness verify-proc-policy verify-svc-self-image verify-image-span verify-procargs-filter verify-mount-filter verify-rebind-repair lane-contract hook-matrix syscall-meta settings-structure jb-identifiers verify-environment-storage verify-rules-generation verify-binary-compat clean

# Optional CoreFoundation host check of the shared image-header index.
image-header-index:
	$(CC) -std=c11 -Wall -Wextra -Werror -pthread -framework CoreFoundation ImageHeaderIndexTests.c -o /tmp/shadow-image-header-index-test
	/tmp/shadow-image-header-index-test

.PHONY: image-header-index

rebind-image-scheduler:
	python3 verify-validated-entry.py
	python3 verify-native-http2-runtime.py
	python3 verify-native-tls-profile-selection.py
	python3 verify-background-attribution.py
	python3 verify-background-owner.py
	python3 verify-background-discovery.py
	python3 verify-native-http2-discovery.py
	python3 verify-rebind-image-scheduler.py
	python3 verify-rebind-session.py
	python3 verify-dyld-load-order.py

.PHONY: rebind-image-scheduler

network-queries:
	python3 verify-network-queries.py

.PHONY: network-queries

.PHONY: verify-ip-switch
verify-ip-switch:
	python3 verify-ip-switch-config.py
	python3 verify-ip-switch.py

ifeq ($(shell uname -s),Darwin)
verify-loaded-image-registry:
	$(CC) -fobjc-arc -fblocks -Wall -Wextra -Werror -framework Foundation -I../src/Shadow.framework/Headers LoadedImageRegistryTests.m ../src/Shadow.framework/LoadedImageRegistry.m -o /tmp/shadow-loaded-image-registry-test
	/tmp/shadow-loaded-image-registry-test

test: verify-loaded-image-registry
else
verify-loaded-image-registry:
	@echo "SKIP: loaded image registry host checks require macOS Foundation"
endif
.PHONY: verify-loaded-image-registry

verify-deb-ownership:
	python3 verify-deb-ownership.py

.PHONY: verify-deb-ownership
test: verify-deb-ownership

verify-hookkit-version:
	python3 verify-hookkit-version.py

.PHONY: verify-hookkit-version
test: verify-hookkit-version

verify-toolchain:
	bash ToolchainTests.sh

test: verify-toolchain
.PHONY: verify-toolchain

verify-reset-baseline:
	python3 verify-reset-baseline.py

test: verify-reset-baseline
.PHONY: verify-reset-baseline

verify-advertising:
	python3 verify-advertising.py

test: verify-advertising
.PHONY: verify-advertising

verify-fingerprint-diagnostics:
	python3 verify-fingerprint-diagnostics.py

test: verify-fingerprint-diagnostics
.PHONY: verify-fingerprint-diagnostics

verify-prepared-original:
	python3 verify-prepared-original.py

.PHONY: verify-prepared-original
test: verify-prepared-original

verify-native-tls-read:
	python3 verify-native-tls-read.py
	python3 verify-native-tls-write.py
	python3 verify-native-tls-io.py
	python3 verify-native-tls-shutdown.py --check-regression

.PHONY: verify-native-tls-read
test: verify-native-tls-read

verify-native-http2-policy:
	$(CC) -std=c11 -Wall -Wextra -Werror verify-native-http2-policy.c -o /tmp/shadow-native-http2-policy-test
	/tmp/shadow-native-http2-policy-test

.PHONY: verify-native-http2-policy
test: verify-native-http2-policy

verify-native-http2-stubs:
	$(CC) -std=c11 -Wall -Wextra -Werror verify-native-http2-stubs.c -o /tmp/shadow-native-http2-stubs-test
	/tmp/shadow-native-http2-stubs-test

.PHONY: verify-native-http2-stubs
test: verify-native-http2-stubs

verify-curl-http2-config:
	python3 verify-curl-http2-config.py

.PHONY: verify-curl-http2-config
test verify-curl-transport: verify-curl-http2-config

verify-hookkit-source:
	python3 verify-hookkit-source.py

.PHONY: verify-hookkit-source
test: verify-hookkit-source

verify-accessx-admission:
	python3 verify-accessx-admission.py

verify-foundation-path-policy:
	python3 verify-foundation-path-policy.py

.PHONY: verify-accessx-admission verify-foundation-path-policy
test: verify-accessx-admission
ifeq ($(shell uname -s),Darwin)
test: verify-foundation-path-policy
endif
