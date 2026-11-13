# The only entry point. It exists for one reason: hxcpp compiles from its output directory,
# so the native build needs the repo root as an absolute path, and a Makefile is the shortest
# thing that knows it.

ROOT := $(shell pwd)
BIN  := build/cpp/Main

.PHONY: all run clean

all:
	haxe build.hxml -D DJ_ROOT=$(ROOT)
	@mkdir -p build && cp $(BIN) build/dj
	@echo "built   build/dj  $$(lipo -archs build/dj 2>/dev/null || file -b build/dj)"

# make run FILE=/path/to/track.wav
run: all
	./build/dj $(FILE)

clean:
	rm -rf build

# Analysis runs in the Haxe interpreter -- no native code, so no compile step. `--run` rather
# than `--interp` because only `--run` forwards arguments to Sys.args().
.PHONY: check grid

check:
	haxe -cp src --run Test

# make grid FILE=/path/to/track.wav   ->  writes <track>.grid.json
grid:
	haxe -cp src --run Analyze $(FILE)
