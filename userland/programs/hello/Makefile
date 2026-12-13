# src/programs/hello/Makefile

OUT     ?= hello.bin
OBJ_DIR ?= .
LIB_DIR ?= ../../../zig-out/lib

CC      = musl-gcc

CFLAGS  = -O3 -fno-pie
LDFLAGS = -no-pie -Wl,--no-as-needed

all: $(OUT)

$(OUT): $(OBJ_DIR)/hello.o $(LIB_DIR)/libtest.so Makefile
	$(CC) $(CFLAGS) $(LDFLAGS) -g -o $@ $(OBJ_DIR)/hello.o -L"$(LIB_DIR)" -ltest

$(OBJ_DIR)/hello.o: hello.c Makefile
	mkdir -p "$(OBJ_DIR)"
	$(CC) $(CFLAGS) -g -c -o $@ $<

clean:
	rm -f $(OBJ_DIR)/hello.o $(OUT)
