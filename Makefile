.PHONY: all dtshd install-dtshd test lint zip clean

HOST_CC ?= $(shell command -v gcc >/dev/null 2>&1 && echo gcc || (command -v clang >/dev/null 2>&1 && echo clang || echo clang-18))
HOST_CFLAGS ?= -O2 -g -std=c11 -Wall -Wextra -Werror -Wmissing-prototypes -Wstrict-prototypes -Wcast-align -fsanitize=address,undefined -fno-sanitize-recover=all
BUILD_DIR := build

all: dtshd test lint

dtshd:
	./src/dtshd/build.sh

install-dtshd:
	./src/dtshd/build.sh --install

test:
	mkdir -p $(BUILD_DIR)
	$(HOST_CC) $(HOST_CFLAGS) -o $(BUILD_DIR)/test_dtshd tests/test_dtshd.c src/dtshd/dtshd_passthrough.c
	UBSAN_OPTIONS=halt_on_error=1:print_stacktrace=1 ./$(BUILD_DIR)/test_dtshd

lint:
	sh -n src/dtshd/build.sh
	@command -v shellcheck >/dev/null 2>&1 || { echo "ERROR: shellcheck not found in PATH" >&2; exit 1; }
	shellcheck -s sh src/dtshd/build.sh

zip:
	@if [ -f src/dtshd/libHwAudio_dtshd.so ] && ! cmp -s src/dtshd/libHwAudio_dtshd.so module/hal/libHwAudio_dtshd.so; then \
		echo "ERROR: src/dtshd/libHwAudio_dtshd.so differs from module/hal/libHwAudio_dtshd.so; run 'make install-dtshd' first" >&2; \
		exit 1; \
	fi
	python3 build-zip.py

clean:
	rm -rf $(BUILD_DIR) src/dtshd/liblog.so src/dtshd/libHwAudio_dtshd.so src/dtshd/*.new onn-lossless-passthrough-*.zip
