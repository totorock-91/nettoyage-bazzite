#!/usr/bin/env bash
# Lance tous les tests, un processus par fichier pour aller plus vite.  Usage : tests/lancer.sh
# Il faut bats (brew install bats-core) et bwrap (déjà présent sur Bazzite).
cd "$(dirname "${BASH_SOURCE[0]}")" || exit 1
for o in bats bwrap; do command -v "$o" >/dev/null || { echo "Il manque « $o »." >&2; exit 1; }; done
sorties=$(mktemp -d); trap 'rm -rf "$sorties"' EXIT
pids=(); fichiers=(*.bats); echec=0
for f in "${fichiers[@]}"; do bats "$f" >"$sorties/$f" 2>&1 & pids+=($!); done
for i in "${!pids[@]}"; do wait "${pids[i]}" || echec=1; cat "$sorties/${fichiers[i]}"; done
exit "$echec"
