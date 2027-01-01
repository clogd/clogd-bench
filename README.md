# clogd-bench

Benchmarks that compare the CLOGD (Compact Log Directives) implementations: how long loading a
configuration takes, how long a filter takes to decide on a record, and how much memory a loaded
configuration holds.

## Scenarios

[`scenarios/scenarios.json`](scenarios/scenarios.json) holds the scenarios every runner times,
in the format of [`schema/scenarios.schema.json`](schema/scenarios.schema.json). A scenario gives
the environment, the sink whose filter is timed, up to 64 records and the decision for each of
them. A runner first checks that it makes those decisions and stops without timing when it
does not, so an implementation cannot look fast by skipping work.

| Scenario | What it shows |
| --- | --- |
| `minimal` | Only `LOG_LEVEL`, the most common configuration |
| `typical` | Two sinks, a handful of channels, a glob and a group |
| `wide` | How rule selection scales: 200 rules with exact names, prefix globs and rules for two names |
| `extended` | Field filters, a field veto and patterns |
| `rejected-early` | Almost every record below its level, as with debug logging left in the code |

## Operations

| Operation | What is timed |
| --- | --- |
| `load` | Reading, checking and compiling the configuration from the environment |
| `allows` | The filter's decision on one record |
| `may_allow` | The early check on severity and channel, before a record is built |
| `baseline` | A plain per-channel level check in the same language, making the same decisions; only in the scenarios that a map of channel names to levels can decide (not `wide`, whose globs match names no map lists, nor `extended`, which reads fields and messages) |
| `memory` | The memory a loaded configuration holds, in bytes |

Times between languages mostly measure the language. The comparison therefore also shows
`allows` and `may_allow` as a factor of the baseline in the same language, which does compare
across languages.

## Results

Each runner writes one JSON file in the format of
[`schema/result.schema.json`](schema/result.schema.json). `compare.py` turns any number of them
into Markdown tables, with the implementations in name order. For a full run on one machine it
adds, per scenario, Mermaid bar charts of the `allows` factor and of the load time, which GitHub
renders:

```sh
python3 compare.py results/*.json
```

### How the runners measure

Every runner times each operation the same way, and each step guards against a way a measurement
can mislead:

1. **A batch of calls, timed as a whole.** One call takes 5 to 500 ns, about what reading the
   clock costs; over a batch of thousands to millions of calls, the clock's cost and error vanish.
2. **Sized by time, not by count.** Batches of 1, 2, 4, … calls run until one takes an eighth of
   100 ms; the batch is then scaled to about 100 ms. Operations differ by a factor of a million
   (a `load` against a `may_allow`), and so do machines: this gives each the same precision in
   the same time.
3. **One round to warm up, not counted.** JITs compile code only after it ran many times, and
   OPcache, CPU caches and allocators fill up; the first round measures that start, not the
   steady state of a running application.
4. **Seven rounds, then the median and the fastest.** Other processes, interrupts and garbage
   collection make a round slower, rarely faster. The median ignores up to three disturbed rounds,
   where an average would follow one; the fastest is the closest to undisturbed.
5. **The same loop for every operation of a runner, as cheap as the language allows.** Each
   runner goes through the 64 prepared records in the way its language does fastest: indexing
   with `i & 63` in most, an inner loop over a list in Python, where each bytecode costs several
   nanoseconds. Within one runner, `allows`, `may_allow` and the baseline share that loop, so
   the factor between them is fair.

Memory is measured once per scenario: it is a size, not a time. `--quick` uses rounds of 5 ms
and three of them, to check that a runner works, not to compare. Only results from one machine
compare; the comparison says so when they come from more than one. Comparing a pull request adds
rounds in turns (see below).

## Running

```sh
./bench.sh                 # every runner whose toolchain is installed, then the comparison
./bench.sh --quick         # short rounds, to check that everything works
./bench.sh --only=php,go   # some runners, separated by commas
./bench.sh --docker        # each runner in its official image: only Docker is needed
```

The result files and the comparison go to `results/`. A runner whose toolchain is missing is
skipped with a note: PHP needs PHP and Composer, Rust needs Cargo, JavaScript needs Node 22 or
later with npm, Go needs Go 1.22 or later, Python needs Python 3.11 or later, Java needs a JDK 17
or later, and the comparison Python 3. With `--docker`, `PHP_IMAGE`, `COMPOSER_IMAGE`,
`RUST_IMAGE`, `NODE_IMAGE`, `GO_IMAGE`, `JAVA_IMAGE` and `PYTHON_IMAGE` choose other images, such
as `PHP_IMAGE=php:8.3-cli`; `PYTHON_IMAGE` runs both the Python runner and the comparison. On macOS
and Windows Docker runs in a virtual machine, which slows every runner alike.

The runners use the implementations in `implementations/`, so they measure the code, not a
release. A missing one is cloned from `CLOGD_OWNER` (default `clogd`), at its default branch or at
`CLOGD_PHP_REF`, `CLOGD_RUST_REF`, `CLOGD_JS_REF`, `CLOGD_GO_REF`, `CLOGD_PYTHON_REF` or
`CLOGD_JAVA_REF`:

```sh
CLOGD_OWNER=ceesgeene ./bench.sh                                  # clone from a fork
CLOGD_JS_REF=v0.1.0 ./bench.sh --only=js                          # clone a branch or tag
CLOGD_PHP_DIR=../clogd-php CLOGD_RUST_DIR=../clogd-rust ./bench.sh  # checkouts you have
```

`CLOGD_JS_DIR`, `CLOGD_GO_DIR`, `CLOGD_PYTHON_DIR` and `CLOGD_JAVA_DIR` name the checkouts of
clogd-js, clogd-go, clogd-python and clogd-java.

PHP runs with OPcache, as in production. Each runner also runs on its own, from its directory:

| Runner | Directory | Command |
| --- | --- | --- |
| PHP | `runners/php` | `composer install`, then `php -d opcache.enable_cli=1 run.php` |
| Rust | `runners/rust` | `cargo run --release --` |
| JavaScript | `runners/js` | build clogd-js (`npm ci && npm run build`), `npm install`, then `node --expose-gc run.mjs` |
| Go | `runners/go` | `go build -o clogd-bench . && ./clogd-bench` |
| Python | `runners/python` | `PYTHONPATH=../../implementations/clogd-python/src python3 run.py` |
| Java | `runners/java` | compile clogd-java's core with the runner (`javac -d out $(find ../../implementations/clogd-java/clogd/src/main/java -name '*.java') Bench.java`), then `java -cp out Bench` |

All take `--scenarios=FILE`, `--out=FILE`, `--version=TEXT` (the implementation's version or
commit, for the results) and `--quick`.

A runner for another implementation reads the same scenarios, checks the decisions, times the
same operations the same way and writes the same result format; `bench.sh` gets a section for it.

## Continuous integration

The Benchmarks workflow runs `./bench.sh` on one machine and shows the comparison in the run's
summary; the result files are kept as the run's artifact. It runs for pull requests, on `main`
and once a week, and checks that `./bench.sh --docker` works. GitHub's shared runners are noisy:
treat differences under about 20% as noise.

## Comparing a pull request

The Compare workflow measures one implementation's pull request against its base, on one
runner: base and head in turns, three rounds by default. Per scenario and operation, the change
is the median of the rounds' ratios head / base, so a slow spell of the runner, which hits both
sides of a round, cancels out; the range beside it shows whether the rounds agree. A change under
10% is within the noise. The baseline is the same code on both sides: its change is the runner's
drift, shown above the table, with a warning above 5%. The workflow never fails because a number
got worse. An implementation's repository calls it:

```yaml
name: Benchmark

on:
  pull_request:
    paths: ["packages/*/src/**"]   # the code that runs; per repository

permissions:
  contents: read

jobs:
  compare:
    uses: clogd/clogd-bench/.github/workflows/compare.yml@main
    with:
      language: php                # php, rust, js, go, python or java
```

`base` and `head` (a branch, tag or commit) and `repository` compare anything else, and
`rounds` sets the rounds. The same comparison runs locally with `compare-runs.py`, on two
directories with one result file per round, the same names on both sides:

```sh
CLOGD_PHP_DIR=../base ./bench.sh --only=php && cp results/clogd-php.json runs/base/1.json
CLOGD_PHP_DIR=../head ./bench.sh --only=php && cp results/clogd-php.json runs/head/1.json
python3 compare-runs.py runs/base runs/head
```

## License

MIT
