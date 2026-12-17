SWIFT := /Library/Developer/CommandLineTools/usr/bin/swift
ifeq ($(wildcard $(SWIFT)),)
SWIFT := swift
endif

CLT_CXX := /Library/Developer/CommandLineTools/SDKs/MacOSX.sdk/usr/include/c++/v1
ifneq ($(wildcard $(CLT_CXX)),)
SWIFT_FLAGS := -Xcxx -isystem -Xcxx $(CLT_CXX)
endif

.PHONY: build release test app install doctor demo bench clean

build:
	$(SWIFT) build $(SWIFT_FLAGS)

release:
	$(SWIFT) build -c release $(SWIFT_FLAGS)

test:
	$(SWIFT) run $(SWIFT_FLAGS) GlideSelfTest

app:
	./scripts/build-app.sh

install: app
	mkdir -p ~/Applications ~/.local/bin
	rm -rf ~/Applications/Glide.app
	cp -R dist/Glide.app ~/Applications/Glide.app
	ln -sf ~/Applications/Glide.app/Contents/Resources/bin/glide ~/.local/bin/glide
	@echo "Installed ~/Applications/Glide.app and ~/.local/bin/glide"

doctor:
	$(SWIFT) run glide doctor

demo:
	$(SWIFT) run glide demo

bench:
	$(SWIFT) run glide bench

clean:
	rm -rf .build dist
