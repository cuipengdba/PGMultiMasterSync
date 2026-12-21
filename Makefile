GO ?= go
PG_IMAGE ?= postgres@sha256:a197bcc7150b0a7e35796ef0c110693cba6edd41e92b564cc50b976f17532423
.PHONY: build test integration

build:
	mkdir -p bin
	CGO_ENABLED=0 $(GO) build -trimpath -buildvcs=false -o bin/pgmms ./cmd/pgmms

test:
	$(GO) test ./...
	$(GO) vet ./...

integration:
	mkdir -p bin
	GOOS=linux GOARCH=amd64 CGO_ENABLED=0 $(GO) build -trimpath -buildvcs=false -o bin/pgmms-linux-amd64 ./cmd/pgmms
	docker run --rm --platform linux/amd64 --network none --user postgres \
	  --tmpfs /tmp:rw,exec,size=750m,mode=1777 \
	  --mount "type=bind,source=$(CURDIR)/bin/pgmms-linux-amd64,target=/opt/pgmms,readonly" \
	  --mount "type=bind,source=$(CURDIR)/tests/integration.sh,target=/opt/integration.sh,readonly" \
	  --entrypoint bash $(PG_IMAGE) /opt/integration.sh

.PHONY: package
package:
	bash scripts/package.sh
