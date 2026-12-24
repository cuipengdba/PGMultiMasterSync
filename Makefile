GO ?= go
PG_IMAGE ?= postgres@sha256:a197bcc7150b0a7e35796ef0c110693cba6edd41e92b564cc50b976f17532423
.PHONY: build test integration

build:
	mkdir -p bin
	CGO_ENABLED=0 $(GO) build -trimpath -buildvcs=false -o bin/pgmms ./cmd/pgmms
	CGO_ENABLED=0 $(GO) build -trimpath -buildvcs=false -o bin/pgmms-monitor ./cmd/pgmms-monitor

test:
	$(GO) test ./...
	$(GO) vet ./...

integration:
	mkdir -p bin
	GOOS=linux GOARCH=amd64 CGO_ENABLED=0 $(GO) build -trimpath -buildvcs=false -o bin/pgmms-monitor-linux-amd64 ./cmd/pgmms-monitor
	GOOS=linux GOARCH=amd64 CGO_ENABLED=0 $(GO) build -trimpath -buildvcs=false -o bin/pgmms-linux-amd64 ./cmd/pgmms
	docker run --rm --platform linux/amd64 --network none --user postgres \
	  --tmpfs /tmp:rw,exec,size=1800m,mode=1777 \
	  --tmpfs /pressure:rw,noexec,nosuid,nodev,size=16m,nr_inodes=100,mode=1777 \
	  --mount "type=bind,source=$(CURDIR)/bin/pgmms-monitor-linux-amd64,target=/opt/pgmms-monitor,readonly" \
	  --mount "type=bind,source=$(CURDIR)/bin/pgmms-linux-amd64,target=/opt/pgmms,readonly" \
	  --mount "type=bind,source=$(CURDIR)/tests,target=/tests,readonly" \
	  --entrypoint bash $(PG_IMAGE) -ec 'bash /tests/integration.sh && bash /tests/join.sh && bash /tests/mesh.sh && bash /tests/replay.sh && bash /tests/conflicts.sh && bash /tests/archive.sh && bash /tests/rebuild.sh && bash /tests/baseline.sh && bash /tests/repair.sh && bash /tests/migrations.sh && bash /tests/isolation.sh && bash /tests/shadow.sh && bash /tests/pressure.sh'
	docker run --rm --platform linux/amd64 --network none --user postgres \
	  --tmpfs /power:rw,noexec,nosuid,nodev,size=16m,mode=1777 \
	  --tmpfs /tmp:rw,exec,size=1000m,mode=1777 \
	  --mount "type=bind,source=$(CURDIR)/bin/pgmms-linux-amd64,target=/opt/pgmms,readonly" \
	  --mount "type=bind,source=$(CURDIR)/tests,target=/tests,readonly" \
	  --entrypoint bash $(PG_IMAGE) -ec 'exec timeout 480s bash /tests/power-rehearsal.sh --repeat'
	docker run --rm --platform linux/amd64 --network none --user postgres \
	  --tmpfs /tmp:rw,exec,size=1650m,mode=1777 \
	  --mount "type=bind,source=$(CURDIR)/bin/pgmms-monitor-linux-amd64,target=/opt/pgmms-monitor,readonly" \
	  --mount "type=bind,source=$(CURDIR)/bin/pgmms-linux-amd64,target=/opt/pgmms,readonly" \
	  --mount "type=bind,source=$(CURDIR)/tests,target=/tests,readonly" \
	  --entrypoint bash $(PG_IMAGE) -ec 'timeout 240s bash /tests/subscription.sh && exec timeout 540s bash /tests/backup.sh'

.PHONY: storage-test
storage-test:
	mkdir -p bin
	GOOS=linux GOARCH=amd64 CGO_ENABLED=0 $(GO) build -trimpath -buildvcs=false -o bin/pgmms-linux-amd64 ./cmd/pgmms
	docker run --rm --platform linux/amd64 --network none --user postgres --shm-size=128m \
	  --tmpfs /tmp:rw,exec,size=950m,mode=1777 \
	  --tmpfs /events:rw,noexec,nosuid,nodev,size=16m,mode=1777 \
	  --tmpfs /wal:rw,noexec,nosuid,nodev,size=64m,mode=1777 \
	  --mount "type=bind,source=$(CURDIR)/bin/pgmms-linux-amd64,target=/opt/pgmms,readonly" \
	  --mount "type=bind,source=$(CURDIR)/tests,target=/tests,readonly" \
	  --entrypoint bash $(PG_IMAGE) -ec 'exec timeout 440s bash /tests/storage.sh'

.PHONY: reconnect-test
reconnect-test:
	mkdir -p bin
	GOOS=linux GOARCH=amd64 CGO_ENABLED=0 $(GO) build -trimpath -buildvcs=false -o bin/pgmms-linux-amd64 ./cmd/pgmms
	docker run --rm --platform linux/amd64 --network none --user postgres \
	  --cpus=3 --memory=1536m --pids-limit 560 --tmpfs /tmp:rw,exec,size=850m,mode=1777 \
	  --mount "type=bind,source=$(CURDIR)/bin/pgmms-linux-amd64,target=/opt/pgmms,readonly" \
	  --mount "type=bind,source=$(CURDIR)/tests/reconnect.sh,target=/opt/reconnect.sh,readonly" \
	  --entrypoint bash $(PG_IMAGE) -ec 'bash -n /opt/reconnect.sh && exec timeout 480s bash /opt/reconnect.sh'

.PHONY: alert-test
alert-test:
	test -n "$(PGMMS_PACKAGE)" && test -f "$(PGMMS_PACKAGE)" && test -n "$(ALERT_TOOLS)"
	mkdir -p bin
	GOOS=linux GOARCH=amd64 CGO_ENABLED=0 $(GO) build -trimpath -buildvcs=false -o bin/alert-receiver ./tests/alert-receiver.go
	docker run --rm --platform linux/amd64 --network none --user postgres --read-only \
	  --cpus=2 --memory=1g --pids-limit=192 --tmpfs /tmp:rw,exec,size=650m,mode=1777 \
	  --tmpfs /inodes:rw,noexec,nosuid,nodev,size=16m,nr_inodes=100,mode=1777 \
	  --mount "type=bind,source=$(abspath $(PGMMS_PACKAGE)),target=/input/package.tgz,readonly" \
	  --mount "type=bind,source=$(CURDIR)/tests/alerting.sh,target=/input/alerting.sh,readonly" \
	  --mount "type=bind,source=$(CURDIR)/bin/alert-receiver,target=/tools/alert-receiver,readonly" \
	  $(foreach tool,prometheus promtool node_exporter alertmanager,--mount "type=bind,source=$(abspath $(ALERT_TOOLS))/$(tool),target=/tools/$(tool),readonly") \
	  --entrypoint bash $(PG_IMAGE) -ec 'exec timeout 360s bash /input/alerting.sh'

.PHONY: package
package:
	bash scripts/package.sh


.PHONY: relay-test managed-test managed-upgrade-test native-test membership-test timeout-test timeout-reference
membership-test:
	$(MAKE) managed-test PGMMS_SCENARIO=clone
	$(MAKE) managed-test PGMMS_SCENARIO=unknown
	$(MAKE) managed-test PGMMS_SCENARIO=retire

PGMMS_SCENARIO ?= wal
managed-upgrade-test: override PGMMS_SCENARIO = upgrade
managed-upgrade-test: PGMMS_UPGRADE_INPUT = --mount "type=bind,source=$(abspath $(PREVIOUS_PACKAGE)),target=/input/previous.tgz,readonly"
native-test: PGMMS_NATIVE_MONITOR = --mount "type=bind,source=$(CURDIR)/bin/pgmms-monitor-linux-amd64,target=/opt/pgmms-monitor,readonly"
relay-test managed-test managed-upgrade-test native-test timeout-test timeout-reference:
	$(if $(filter managed-upgrade-test,$@),test -n "$(PREVIOUS_PACKAGE)" && test -f "$(PREVIOUS_PACKAGE)")
	test -n "$(PGACTIVE_BUNDLE)" && test -f "$(PGACTIVE_BUNDLE)"
	mkdir -p bin
	GOOS=linux GOARCH=amd64 CGO_ENABLED=0 $(GO) build -trimpath -buildvcs=false -o bin/pgmms-linux-amd64 ./cmd/pgmms
	$(if $(filter native-test,$@),GOOS=linux GOARCH=amd64 CGO_ENABLED=0 $(GO) build -trimpath -buildvcs=false -o bin/pgmms-monitor-linux-amd64 ./cmd/pgmms-monitor)
	docker run --rm --platform linux/amd64 --network none --shm-size=256m \
	  $(if $(filter native-test,$@),$(PGMMS_NATIVE_MONITOR)) \
	  $(if $(filter catchup,$(PGMMS_SCENARIO)),--cpus=3 --memory=3000m --pids-limit=540) \
	  --env PGMMS_SCENARIO=$(PGMMS_SCENARIO) $(if $(filter managed-upgrade-test,$@),$(PGMMS_UPGRADE_INPUT)) \
	  --tmpfs /tmp:rw,exec,size=2800m,mode=1777 \
	  --mount "type=bind,source=$(CURDIR)/bin/pgmms-linux-amd64,target=/opt/pgmms,readonly" \
	  --mount "type=bind,source=$(abspath $(PGACTIVE_BUNDLE)),target=/input/pgactive.tgz,readonly" \
	  --mount "type=bind,source=$(CURDIR)/deploy/pgactive,target=/code/deploy/pgactive,readonly" \
	  --mount "type=bind,source=$(CURDIR)/tests,target=/code/tests,readonly" \
	  --entrypoint bash $(PG_IMAGE) -ec 'tar xzf /input/pgactive.tgz -C /; $(if $(filter native-test,$@),gosu postgres timeout 620 bash /code/tests/native-rehearsal.sh &&) exec gosu postgres timeout 620 bash /code/tests/$(firstword $(subst -, ,$@)).sh $(if $(filter timeout-reference,$@),reference)'
