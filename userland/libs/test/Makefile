CC = musl-gcc
CFLAGS ?= -O2 -g
LDFLAGS ?=
OUT ?= ../../../zig-out/lib/libtest.so

.PHONY: all clean

all: $(OUT)

$(OUT): libtest.c Makefile
	mkdir -p "$(dir $(OUT))"
	$(CC) $(CPPFLAGS) $(CFLAGS) -fPIC -shared $(LDFLAGS) \
		-Wl,-soname,libtest.so -o "$@" libtest.c

clean:
	rm -f "$(OUT)"

