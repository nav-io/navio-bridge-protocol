#!/usr/bin/env bash
# Model-check the NBP protocol spec. Usage: ./run.sh [config ...]
# Default: all positive configs + the negative attack config.
set -u
cd "$(dirname "$0")"

# Homebrew OpenJDK is keg-only; pick it up if java is not on PATH
if ! command -v java >/dev/null && [ -x /opt/homebrew/opt/openjdk/bin/java ]; then
  export PATH="/opt/homebrew/opt/openjdk/bin:$PATH"
fi

JAR="${TLA_TOOLS_JAR:-$HOME/.cache/tla2tools/tla2tools.jar}"
if [ ! -f "$JAR" ]; then
  mkdir -p "$(dirname "$JAR")"
  echo "Downloading tla2tools.jar to $JAR ..."
  curl -sL -o "$JAR" \
    https://github.com/tlaplus/tlaplus/releases/latest/download/tla2tools.jar
fi

CONFIGS=("$@")
[ ${#CONFIGS[@]} -eq 0 ] && CONFIGS=(MC_main MC_fraud MC_byz3 MC_live MC_attack)

fail=0
for c in "${CONFIGS[@]}"; do
  echo "=== TLC: $c ==="
  java -XX:+UseParallelGC -cp "$JAR" tlc2.TLC \
      -config "$c.cfg" -workers auto -cleanup MC.tla
  rc=$?
  if [ "$c" = "MC_attack" ]; then
    # Negative test: TLC must FIND a violation (exit code 12).
    if [ $rc -eq 12 ]; then echo "OK (expected violation found)"; else
      echo "FAIL: expected invariant violation, got rc=$rc"; fail=1; fi
  else
    if [ $rc -eq 0 ]; then echo "OK"; else
      echo "FAIL: rc=$rc"; fail=1; fi
  fi
done
exit $fail
