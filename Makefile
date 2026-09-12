.PHONY: all setup run headless test clean debug
all:
	./scripts/build.sh
setup:
	./scripts/setup.sh
run:
	./scripts/run.sh
headless:
	./scripts/run.sh --headless
debug:
	./scripts/run.sh --debug
test: all
	./scripts/test-unit.sh
	python3 scripts/smoke.py --no-build
	python3 scripts/persistence_test.py --no-build
	python3 scripts/desktop_test.py --no-build
clean:
	rm -rf zig-out .zig-cache
