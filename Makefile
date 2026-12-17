.PHONY: build test bench-quick bench install clean

build:
	swift build -c release

test: build
	swift run -c release agy-cu-tests

bench-quick: build
	node benchmarks/run_benchmarks.mjs --quick --no-model

bench: build
	node benchmarks/run_benchmarks.mjs

install:
	bash scripts/install.sh

clean:
	swift package clean
	rm -rf .build
