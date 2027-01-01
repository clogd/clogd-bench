#!/bin/sh
# Runs the benchmarks and prints the comparison. The result files go to results/.
#
#   ./bench.sh [--quick] [--only=php,rust,js,go,python,java] [--docker]
#
#   --quick    short rounds, to check that everything works; the numbers do not compare
#   --only=    the runners to run, separated by commas (default: all)
#   --docker   run each runner in its official image, so only Docker is needed
#
# Environment:
#   CLOGD_OWNER     GitHub owner to clone a missing implementation from (default: clogd)
#   CLOGD_PHP_DIR   a checkout of clogd-php to use instead of implementations/clogd-php
#   CLOGD_RUST_DIR  a checkout of clogd-rust to use instead of implementations/clogd-rust
#   CLOGD_JS_DIR    a checkout of clogd-js to use instead of implementations/clogd-js
#   CLOGD_GO_DIR    a checkout of clogd-go to use instead of implementations/clogd-go
#   CLOGD_PYTHON_DIR  a checkout of clogd-python to use instead of implementations/clogd-python
#   CLOGD_JAVA_DIR  a checkout of clogd-java to use instead of implementations/clogd-java
#   CLOGD_PHP_REF, CLOGD_RUST_REF, CLOGD_JS_REF, CLOGD_GO_REF, CLOGD_PYTHON_REF, CLOGD_JAVA_REF
#                   the branch or tag to clone (default: the default branch)
#   CLOGD_PHP_JIT   run PHP with JIT in this mode, such as tracing (default: without JIT)
#   CARGO_TARGET_DIR  where Cargo builds the Rust runner (default: runners/rust/target)
#   PHP_IMAGE, COMPOSER_IMAGE, RUST_IMAGE, NODE_IMAGE, GO_IMAGE, JAVA_IMAGE, PYTHON_IMAGE
#                   the images for --docker; PYTHON_IMAGE also runs the Python runner

set -eu
cd "$(dirname "$0")"
root=$(pwd -P)

usage() {
    sed -n '2,/^$/s/^# \{0,1\}//p' "$0"
}

quick=
only=php,rust,js,go,python,java
docker=
for arg do
    case $arg in
        --quick) quick=--quick ;;
        --only=*) only=${arg#--only=} ;;
        --docker) docker=1 ;;
        -h | --help) usage; exit 0 ;;
        *) printf '%s: unknown option %s\n\n' "$0" "$arg" >&2; usage >&2; exit 2 ;;
    esac
done
owner=${CLOGD_OWNER:-clogd}
user=$(id -u):$(id -g)

say() {
    printf '%s\n' "$*" >&2
}

wants() {
    case ,$only, in *,"$1",*) return 0 ;; esac
    return 1
}

has() {
    command -v "$1" >/dev/null 2>&1
}

# Makes implementations/REPO the checkout to use, the directory DIR or a clone of REF, and prints
# its commit.
checkout() {
    repo=$1
    dir=$2
    ref=$3
    link=implementations/$repo
    if [ -n "$dir" ]; then
        dir=$(cd "$dir" && pwd -P)
        if [ -L "$link" ] || [ ! -e "$link" ]; then
            ln -sfn "$dir" "$link"
        elif [ "$(cd "$link" && pwd -P)" != "$dir" ]; then
            say "$link is a checkout of its own; remove it to use $dir."
            return 1
        fi
    elif [ ! -e "$link" ]; then
        say "Cloning $owner/$repo${ref:+ ($ref)} into $link"
        git clone -q --depth 1 ${ref:+--branch "$ref"} "https://github.com/$owner/$repo" "$link"
    fi
    git -C "$link" rev-parse --short HEAD
}

# The real directory of an implementation's checkout, for mounting it into a container.
real() {
    (cd "implementations/$1" && pwd -P)
}

mkdir -p results
written=

# PHP runs with OPcache and without JIT, as in production (PHP 8.4 and later disable JIT by
# default, earlier versions give it no buffer); images and builds without OPcache built in load it.
# CLOGD_PHP_JIT turns JIT on in that mode, such as tracing or function.
php_jit="-d opcache.jit=disable"
if [ -n "${CLOGD_PHP_JIT:-}" ]; then
    case $CLOGD_PHP_JIT in
        *[!a-z0-9]*) say "CLOGD_PHP_JIT: use a JIT mode such as tracing or function."; exit 2 ;;
    esac
    php_jit="-d opcache.jit=$CLOGD_PHP_JIT -d opcache.jit_buffer_size=64M"
fi
# shellcheck disable=SC2016 # expanded by the sh that runs it
php_script='ext=; php -m | grep -qx "Zend OPcache" || ext="-d zend_extension=opcache"; exec php $ext -d opcache.enable_cli=1 '"$php_jit"' run.php "$@"'

if wants php; then
    if [ -z "$docker" ] && ! { has php && has composer; }; then
        say "PHP: skipped, PHP or Composer is not installed (or use --docker)."
    else
        say "PHP"
        version=$(checkout clogd-php "${CLOGD_PHP_DIR:-}" "${CLOGD_PHP_REF:-}")
        set -- $quick --version="$version" --out=../../results/clogd-php.json
        # Composer copies the packages into vendor/ and keeps that copy while the lock file stays the
        # same: remove it, so a run measures the checkout linked now.
        rm -rf runners/php/vendor/clogd
        if [ -n "$docker" ]; then
            impl=$(real clogd-php)
            docker run --rm --user "$user" -e HOME=/tmp -e COMPOSER_HOME=/bench/.cache/composer \
                -v "$root:/bench" -v "$impl:/bench/implementations/clogd-php" \
                -w /bench/runners/php "${COMPOSER_IMAGE:-composer:2}" \
                composer install --quiet --no-interaction --no-progress
            docker run --rm --user "$user" -e HOME=/tmp \
                -v "$root:/bench" -v "$impl:/bench/implementations/clogd-php" \
                -w /bench/runners/php "${PHP_IMAGE:-php:cli}" \
                sh -c "$php_script" sh "$@"
        else
            (cd runners/php && composer install --quiet --no-interaction --no-progress && sh -c "$php_script" sh "$@")
        fi
        written="$written results/clogd-php.json"
    fi
fi

if wants rust; then
    if [ -z "$docker" ] && ! has cargo; then
        say "Rust: skipped, Cargo is not installed (or use --docker)."
    else
        say "Rust"
        version=$(checkout clogd-rust "${CLOGD_RUST_DIR:-}" "${CLOGD_RUST_REF:-}")
        set -- $quick --version="$version" --out=../../results/clogd-rust.json
        if [ -n "$docker" ]; then
            # A target directory of its own: a build for the image's system does not suit the host.
            docker run --rm --user "$user" -e HOME=/tmp -e CARGO_HOME=/bench/.cache/cargo \
                -e CARGO_TARGET_DIR=/bench/.cache/target-docker \
                -v "$root:/bench" -v "$(real clogd-rust):/bench/implementations/clogd-rust" \
                -w /bench/runners/rust "${RUST_IMAGE:-rust:1}" \
                sh -c 'cargo build --quiet --release --locked && exec "$CARGO_TARGET_DIR/release/clogd-bench" "$@"' sh "$@"
        else
            (cd runners/rust && cargo build --quiet --release --locked && exec "${CARGO_TARGET_DIR:-target}/release/clogd-bench" "$@")
        fi
        written="$written results/clogd-rust.json"
    fi
fi

if wants js; then
    if [ -z "$docker" ] && ! { has node && has npm; }; then
        say "JavaScript: skipped, Node or npm is not installed (or use --docker)."
    else
        say "JavaScript"
        version=$(checkout clogd-js "${CLOGD_JS_DIR:-}" "${CLOGD_JS_REF:-}")
        set -- $quick --version="$version" --out=../../results/clogd-js.json
        # Build the packages, then install them into the runner and run it.
        # shellcheck disable=SC2016 # expanded by the sh that runs it
        js_script='set -e
            (cd ../../implementations/clogd-js && npm ci --silent --no-audit --no-fund && npm run build --silent)
            npm install --silent --no-audit --no-fund
            exec node --expose-gc run.mjs "$@"'
        if [ -n "$docker" ]; then
            docker run --rm --user "$user" -e HOME=/tmp -e npm_config_cache=/bench/.cache/npm \
                -v "$root:/bench" -v "$(real clogd-js):/bench/implementations/clogd-js" \
                -w /bench/runners/js "${NODE_IMAGE:-node:lts}" \
                sh -c "$js_script" sh "$@"
        else
            (cd runners/js && sh -c "$js_script" sh "$@")
        fi
        written="$written results/clogd-js.json"
    fi
fi

if wants go; then
    if [ -z "$docker" ] && ! has go; then
        say "Go: skipped, Go is not installed (or use --docker)."
    else
        say "Go"
        version=$(checkout clogd-go "${CLOGD_GO_DIR:-}" "${CLOGD_GO_REF:-}")
        set -- $quick --version="$version" --out=../../results/clogd-go.json
        if [ -n "$docker" ]; then
            # A binary of its own: a build for the image's system does not suit the host.
            docker run --rm --user "$user" -e HOME=/tmp -e GOCACHE=/bench/.cache/go-build \
                -e GOMODCACHE=/bench/.cache/go-mod -e GOTOOLCHAIN=local \
                -v "$root:/bench" -v "$(real clogd-go):/bench/implementations/clogd-go" \
                -w /bench/runners/go "${GO_IMAGE:-golang:1}" \
                sh -c 'go build -o /bench/.cache/clogd-bench-go . && exec /bench/.cache/clogd-bench-go "$@"' sh "$@"
        else
            (cd runners/go && go build -o clogd-bench . && exec ./clogd-bench "$@")
        fi
        written="$written results/clogd-go.json"
    fi
fi

if wants python; then
    if [ -z "$docker" ] && ! has python3; then
        say "Python: skipped, Python 3 is not installed (or use --docker)."
    else
        say "Python"
        version=$(checkout clogd-python "${CLOGD_PYTHON_DIR:-}" "${CLOGD_PYTHON_REF:-}")
        set -- $quick --version="$version" --out=../../results/clogd-python.json
        # The package needs no installing: it has no dependencies.
        if [ -n "$docker" ]; then
            docker run --rm --user "$user" -e HOME=/tmp -e PYTHONDONTWRITEBYTECODE=1 \
                -e PYTHONPATH=/bench/implementations/clogd-python/src \
                -v "$root:/bench" -v "$(real clogd-python):/bench/implementations/clogd-python" \
                -w /bench/runners/python "${PYTHON_IMAGE:-python:3-slim}" \
                python3 run.py "$@"
        else
            (cd runners/python && PYTHONDONTWRITEBYTECODE=1 PYTHONPATH=../../implementations/clogd-python/src \
                exec python3 run.py "$@")
        fi
        written="$written results/clogd-python.json"
    fi
fi

if wants java; then
    if [ -z "$docker" ] && ! { has java && has javac; }; then
        say "Java: skipped, a JDK is not installed (or use --docker)."
    else
        say "Java"
        version=$(checkout clogd-java "${CLOGD_JAVA_DIR:-}" "${CLOGD_JAVA_REF:-}")
        set -- $quick --version="$version" --out=../../results/clogd-java.json
        # The core has no dependencies: compile its sources with the runner, no Maven needed.
        # shellcheck disable=SC2016 # expanded by the sh that runs it
        java_script='set -e
            out=../../.cache/java-classes
            rm -rf "$out"
            javac -nowarn -d "$out" $(find ../../implementations/clogd-java/clogd/src/main/java -name "*.java") Bench.java
            exec java -cp "$out" Bench "$@"'
        if [ -n "$docker" ]; then
            docker run --rm --user "$user" -e HOME=/tmp \
                -v "$root:/bench" -v "$(real clogd-java):/bench/implementations/clogd-java" \
                -w /bench/runners/java "${JAVA_IMAGE:-eclipse-temurin:21}" \
                sh -c "$java_script" sh "$@"
        else
            (cd runners/java && sh -c "$java_script" sh "$@")
        fi
        written="$written results/clogd-java.json"
    fi
fi

if [ -z "$written" ]; then
    say "No runner ran."
    exit 1
fi

# shellcheck disable=SC2086 # $written is a list of paths without spaces
if [ -n "$docker" ]; then
    docker run --rm --user "$user" -v "$root:/bench" -w /bench "${PYTHON_IMAGE:-python:3-slim}" \
        python3 compare.py $written >results/comparison.md
elif has python3; then
    python3 compare.py $written >results/comparison.md
else
    say "The comparison needs Python 3 (or use --docker); the results are in results/."
    exit 0
fi
cat results/comparison.md
