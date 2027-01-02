GO := go
GOLANGCI := golangci-lint
MODULES := ./engine/...

# SCALE_TIMEOUT bounds the heavy scale/benchmark tests, which build large
# indexes and can run for many minutes.
SCALE_TIMEOUT := 60m

# TEST_TIMEOUT is for each package, and twice what go test gives one by default.
TEST_TIMEOUT := 20m

.PHONY: build test test-scale test-race lint vet fmt bench tidy vuln ci clean

build:
	$(GO) build $(MODULES)

# test runs the fast suite used in everyday development and CI. The -short flag
# skips the heavy scale tests (tens of thousands of vectors and up), keeping
# this quick. Run make test-scale to exercise those explicitly.
test:
	$(GO) test -short -timeout $(TEST_TIMEOUT) $(MODULES)

# test-scale runs the heavy scale tests that are skipped by make test. They
# build large indexes to observe recall and build behavior at size, so they get
# a long timeout.
test-scale:
	$(GO) test -run 'Scale' -timeout $(SCALE_TIMEOUT) -v $(MODULES)

test-race:
	$(GO) test -short -race -timeout $(TEST_TIMEOUT) $(MODULES)

vet:
	$(GO) vet $(MODULES)

lint:
	cd engine && $(GOLANGCI) run ./...

# vuln scans the module for known vulnerabilities. The scanner is not pinned to
# a version, because its database changes and the newest one is wanted. It reads
# the code as the active toolchain compiles it, and that is never older than the
# one go.work names: with GOTOOLCHAIN=local and an older go, the scan stops. The
# engine has no external dependencies, so the standard library and the toolchain
# are all there is to scan.
vuln:
	cd engine && $(GO) run golang.org/x/vuln/cmd/govulncheck@latest ./...

fmt:
	$(GO) fmt $(MODULES)

bench:
	$(GO) test -bench=. -benchmem -timeout $(SCALE_TIMEOUT) -run '^$$' $(MODULES)

tidy:
	cd engine && $(GO) mod tidy

# ci mirrors the pipeline. vuln comes last because, unlike the hermetic targets
# before it, it reaches the network to fetch the scanner and the vulnerability
# database.
ci: build vet lint test vuln

# clean removes what the tree generates: the binaries, the output of the gate
# under gate/out, and the <name>_result.txt and <name>_bench.txt files that
# heavy tests leave beside their package. The sweeps start at the root of the
# repository, so a new package needs no line here.
#
# What stays:
#   - a folder of gate/out with a file named SEALED. It is the artifact of a run
#     on real machines, which costs hours to make again, and the file says who
#     cites it and why it is kept. Only the first level is looked at. This
#     recipe reads seals and never writes one;
#   - gate/out/certs. gate/build.sh makes those certificates once and uses them
#     again. New ones would leave the hosts with the old ones until the next
#     deploy, and a cluster in that state does not elect a leader;
#   - the logs at the first level of gate/out, which are the consoles of runs;
#   - NAYLAMP_*GATE*.txt, the records of runs on three hosts in the cloud.
#
# `git clean -X` is not used because it takes every ignored path, and
# some of those are the settings of local tools. .DS_Store goes too,
# although no build makes it.
#
# The sweeps use -exec rm and not -delete, because -delete implies -depth,
# which turns -prune off.
PRUNE := -name .git -o -path ./gate/out/certs -o \( -type d -exec test -e {}/SEALED \; \)
# It refuses before it sweeps when an artifact has no seal, so that one nobody
# sealed is not lost in silence. It looks for folders named p<n>-<run id> that
# hold something. The form of the name is what counts, not a list of phases, and
# a rehearsal, p<n>-local-, is left out. An empty folder does not stop it:
# gate/p1.sh does not seal one, so it could be neither sealed nor cleaned.
# RUNNING does not count as content, for the same reason. To go on anyway:
#
#   make clean UNSEALED_OK=1
#
# gate/p1.sh is stricter about the name, because it decides whether to write a
# seal. Here a name that is not known has to stop the recipe. To refuse too much
# costs a second command, and to refuse too little costs the artifact.
#
# It also refuses while a run is still writing. A folder is protected while
# its RUNNING file names a live process. A marker whose process is gone
# protects nothing, or a run killed with -9 would stop every later clean; its
# folder is named as it goes. `kill -0` also fails on a live process of
# another user, so ps is asked as well.
#
# Two limits. If the system has given the old pid to another process, the
# folder looks alive until someone removes the marker. And the loop splits on
# spaces, which no run id has.
#
# UNSEALED_OK=1 lets a finished artifact be deleted. To delete a run that is
# under way takes a switch of its own:
#
#   make clean KILL_RUNNING_OK=1
UNSEALED_OK ?=
KILL_RUNNING_OK ?=
clean:
	@test ! -d gate/out || { \
		alive=; stale=; \
		for m in $$(find gate/out -mindepth 2 -maxdepth 2 -name RUNNING -print 2>/dev/null); do \
			d=$$(basename "$$(dirname "$$m")"); \
			p=$$(sed -n 's/^pid: //p' "$$m" | head -n1); \
			case "$$p" in ''|0|*[!0-9]*) stale="$$stale $$d(no usable pid)"; continue ;; esac; \
			if kill -0 "$$p" 2>/dev/null || ps -p "$$p" >/dev/null 2>&1; then alive="$$alive $$d(pid $$p)"; \
			else stale="$$stale $$d(pid $$p, gone)"; fi; \
		done; \
		if [ -n "$$alive" ] && [ -z "$(KILL_RUNNING_OK)" ]; then \
			echo "make: refusing to clean: a gate run is still writing:$$alive" >&2; \
			echo "make: its RUNNING file names a live process. Wait for it, or stop it." >&2; \
			echo "make: UNSEALED_OK=1 does not cover this. To delete it anyway: make clean KILL_RUNNING_OK=1" >&2; \
			exit 1; \
		fi; \
		if [ -n "$$stale" ]; then \
			echo "make: removing what is left of runs that did not finish:$$stale" >&2; \
		fi; \
	}
	@test ! -d gate/out || { \
		u=$$(find gate/out -mindepth 1 -maxdepth 1 -type d \
			\( -name 'p[0-9]-*' -o -name 'persist-[0-9]*' \) ! -name 'p[0-9]-local-*' \
			! -exec test -e {}/SEALED \; \
			-exec sh -c 'test -n "$$(ls -A "$$1" | grep -vx RUNNING)"' _ {} \; -print | sed 's#.*/##' | tr '\n' ' '); \
		if [ -n "$$u" ] && [ -z "$(UNSEALED_OK)" ]; then \
			echo "make: refusing to clean: artifacts of real runs with no SEALED file: $$u" >&2; \
			echo "make: seal one by writing gate/out/<name>/SEALED with who cites it and why it is kept," >&2; \
			echo "make: or run: make clean UNSEALED_OK=1" >&2; \
			exit 1; \
		fi; \
	}
	test ! -d gate/out || find gate/out -mindepth 1 -maxdepth 1 \
		! -name certs ! -name '*.log' \
		! -exec test -e {}/SEALED \; \
		-exec rm -rf -- {} +
	find . \( $(PRUNE) \) -prune -o -type f \( -name '*_result.txt' -o -name '*_bench.txt' \) -exec rm -f -- {} +
	find . \( $(PRUNE) \) -prune -o -type f \( -name '*.test' -o -name '*.out' \) -exec rm -f -- {} +
	find . \( $(PRUNE) \) -prune -o -type f -name '.DS_Store' -exec rm -f -- {} +
	rm -f -- naylampd engine/naylampd naylamp
