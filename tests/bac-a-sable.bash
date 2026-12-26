# Bac à sable des tests : le script y tourne pour de vrai (suppressions comprises), mais
# dans une racine vide montée par bubblewrap (bwrap) : seul /usr vient de la machine, en lecture
# seule. Ton dossier personnel, tes disques, /etc, le réseau et les services n'y existent pas ; sudo, flatpak, podman, brew...
# y sont remplacés par des commandes factices qui notent leurs appels dans ~/appels.log.
# shellcheck shell=bash disable=SC2016   # les $ entre apostrophes sont pour les commandes factices, pas pour ce fichier

PROJET="${PROJET:-$(cd "$BATS_TEST_DIRNAME/.." && pwd)}"   # PROJET=/autre/dossier : tester une autre version du script
R="$BATS_TEST_TMPDIR/bac"
FACTICES="sudo rpm-ostree flatpak podman distrobox brew journalctl ujust systemctl uv docker"

# Un fichier de 1,5 Mo : au-dessus du seuil de 1 Mio sous lequel le script ignore un cache ou une corbeille
gros() { mkdir -p "$(dirname "$1")"; head -c 1572864 /dev/zero >"$1"; }

factice() { printf '#!/bin/bash\necho "%s $*" >>"$HOME/appels.log"\n%s\n' "$1" "$2" >"$R/faux/$1"; chmod 755 "$R/faux/$1"; }

preparer() {
  local h="$R/home" perso=/var/home/testeur t s i
  mkdir -p "$h" "$R/faux" "$R/mnt" "$R/core"

  # Ce qui ne doit JAMAIS disparaître
  gros "$h/Documents/precieux/these.odt"
  # Flatpak : installée, ouverte, désinstallée, vide, ancien Steam avec un jeu
  gros "$h/.var/app/org.app.Installee/cache/a"; gros "$h/.var/app/org.app.Installee/data/reglages"
  gros "$h/.var/app/org.app.Ouverte/cache/a"
  gros "$h/.var/app/org.vieille.Appli/data/sauvegarde"
  mkdir -p "$h/.var/app/org.vide.Appli/config"
  gros "$h/.var/app/com.valvesoftware.Steam/.local/share/Steam/steamapps/common/Jeu/jeu.bin"
  # Caches : deux de la liste, un hors liste, un lien vers des documents
  gros "$h/.cache/thumbnails/x/a.png"; gros "$h/.cache/pip/b"; gros "$h/.cache/appli/garde"
  ln -s "$perso/Documents/precieux" "$h/.cache/go-build"
  # Corbeilles : la tienne et celle d'un disque
  t="$h/.local/share/Trash"; gros "$t/files/film.mkv"; mkdir -p "$t/info"
  printf '[Trash Info]\nPath=%s/Documents/film.mkv\nDeletionDate=2026-12-01T10:00:00\n' "$perso" >"$t/info/film.mkv.trashinfo"
  t="$R/mnt/disque/.Trash-1000"; gros "$t/files/vieux.iso"; mkdir -p "$t/info"
  printf '[Trash Info]\nPath=iso/vieux%%20disque.iso\nDeletionDate=2026-12-02T10:00:00\n' >"$t/info/vieux.iso.trashinfo"
  # Steam : 100 installé, 200 désinstallé, 400 désinstallé mais avec un jeu dans son préfixe, 3000000000 non-Steam
  s="$h/.local/share/Steam"
  gros "$s/steamapps/common/JeuInstalle/j.bin"; gros "$s/userdata/1/save"; gros "$s/config/config.vdf"
  gros "$s/compatibilitytools.d/GE-Proton/proton"; echo x >"$s/steamapps/appmanifest_100.acf"
  printf '"libraryfolders"\n{\n\t"0"\n\t{\n\t\t"path"\t\t"%s"\n\t\t"apps"\n\t\t{\n\t\t\t"100"\t\t"5"\n\t\t}\n\t}\n}\n' \
    "$perso/.local/share/Steam" >"$s/steamapps/libraryfolders.vdf"
  for i in 100 200 3000000000; do
    gros "$s/steamapps/compatdata/$i/pfx/drive_c/users/steamuser/Documents/save"; gros "$s/steamapps/shadercache/$i/s"
  done
  gros "$s/steamapps/compatdata/400/pfx/drive_c/Program Files (x86)/Steam/steamapps/common/JeuWin/j.exe"
  gros "$s/steamapps/downloading/200/part"; gros "$s/appcache/httpcache/h"
  gros "$R/core/core.jeu.zst"

  # Commandes factices. ECHEC=1 : elles échouent. ETAT, MAJ_TRACE : ce que systemd dit de la mise à jour.
  factice sudo '[[ "$1" == -A ]] && shift; case "$1" in -*) exit 0 ;; esac; exec "$@"'
  factice rpm-ostree '[[ "$1" == status ]] && { echo "{\"deployments\":[{\"booted\":true,\"version\":\"45.1\"},{\"version\":\"45.0\"}]}"; exit 0; }; exit ${ECHEC:-0}'
  factice flatpak 'case "$1" in list) printf "org.app.Installee\norg.app.Ouverte\norg.app.Deplacee\n"; exit 0 ;; ps) echo org.app.Ouverte; exit 0 ;; esac; exit ${ECHEC:-0}'
  factice podman 'case "$1 ${2:-}" in
    "images "*) printf "%s\tdocker.io/library/vieille:1\n" "$(printf "a%.0s" {1..64})"; exit 0 ;;
    "ps "*) exit 0 ;; "volume ls") echo mesdonnees; exit 0 ;; "volume inspect") echo /nulle/part; exit 0 ;;
    "system df") [[ -z "${PODMAN_DF_ECHEC:-}" ]] && { echo "TYPE TOTAL"; exit 0; }; echo "Error: permission denied" >&2; exit 125 ;;
  esac; exit ${ECHEC:-0}'
  factice distrobox 'echo "ID | NAME | STATUS | IMAGE"'
  factice brew 'case "$*" in
    "cleanup -n"*) echo "==> This operation would free approximately 7.5MB of disk space." ;;
    "autoremove --dry-run") printf "==> Would autoremove 1 unneeded formula:\nvieuxoutil\n" ;;
    *) exit ${ECHEC:-0} ;;
  esac'
  factice journalctl 'case "$*" in
    --disk-usage) echo "Archived and active journals take up 504.3M in the file system."; exit 0 ;;
    *uupd*) [[ "${MAJ_TRACE:-1}" == 1 ]] && echo "Starting uupd-manual.service"; exit 0 ;;
  esac; exit ${ECHEC:-0}'
  factice ujust 'exit 0'      # comme la vraie recette : 0 même en cas d'\''échec'
  factice systemctl '[[ "$*" == *ActiveState* ]] && echo "${ETAT:-inactive}"; exit 0'
  factice uv 'exit 1'
  factice docker 'exit 0'

  # Premier programme lancé dans le bac : refuse de continuer si le bac n'est pas étanche
  cat >"$R/faux/garde-fou" <<'G'
#!/bin/bash
for c in $FACTICES; do
  [[ "$(command -v "$c")" == "/faux/$c" ]] || { echo "GARDE-FOU : $c n'est pas la commande factice"; exit 99; }
done
[[ "$HOME" == /home/testeur && "$(ls /var/home)" == testeur && ! -e /run/dbus ]] || { echo "GARDE-FOU : bac mal monté"; exit 99; }
source /dev/fd/3
G
  chmod 755 "$R/faux/garde-fou"
  lister >"$R/avant.txt"
}

lister() { ( cd "$R" && find home mnt core \( -type f -o -type l \) ! -name appels.log ! -path '*/.local/state/*' | LC_ALL=C sort ); }

# Lance des lignes de bash dans le bac.  Usage : bac <oui|entree|rien> [VAR=valeur...] -- 'lignes de bash'
#   oui : répond « o » à toutes les questions ; entree : Entrée seule ; rien : pas de clavier
bac() {
  local reponse="$1" code
  local -a env=()
  shift
  while [[ "$1" != -- ]]; do env+=(--setenv "${1%%=*}" "${1#*=}"); shift; done
  shift
  case "$reponse" in oui) reponse=o ;; entree) reponse="" ;; rien) reponse=- ;; esac
  { [[ "$reponse" == - ]] || yes "$reponse" 2>/dev/null; } | timeout 60 bwrap \
    --unshare-all --unshare-user --uid 1000 --gid 1000 --die-with-parent --new-session --cap-drop ALL \
    --ro-bind /usr /usr --symlink ../usr/lib/os-release /etc/os-release --symlink usr/bin /bin --symlink usr/sbin /sbin \
    --symlink usr/lib /lib --symlink usr/lib64 /lib64 --dev /dev --proc /proc --tmpfs /tmp --dir /run \
    --bind "$R/home" /var/home/testeur --symlink var/home /home --bind "$R/mnt" /var/mnt --symlink var/mnt /mnt \
    --bind "$R/core" /var/lib/systemd/coredump --ro-bind "$R/faux" /faux --ro-bind "$PROJET" /projet \
    --clearenv --setenv HOME /home/testeur --setenv USER testeur --setenv LC_ALL C.UTF-8 --setenv PATH /faux:/usr/bin \
    --setenv FACTICES "$FACTICES" --setenv S /projet/nettoyage-bazzite.sh "${env[@]}" --chdir /home/testeur \
    /faux/garde-fou 3<<<"$1"
  code=${PIPESTATUS[1]}
  return "$code"
}

# Ce qui a disparu du bac depuis preparer(), un chemin par ligne
disparus() { LC_ALL=C comm -23 "$R/avant.txt" <(lister); }

# Vérifications : affichent la sortie du script quand elles échouent
egal() { [[ "$1" == "$2" ]] || { printf 'obtenu :\n%s\nattendu :\n%s\nsortie :\n%s\n' "$1" "$2" "${output:-}"; return 1; }; }
contient() { [[ "$output" == *"$1"* ]] || { printf 'absent de la sortie : %s\nsortie :\n%s\n' "$1" "$output"; return 1; }; }
sans() { [[ "$output" != *"$1"* ]] || { printf 'ne devrait pas être dans la sortie : %s\nsortie :\n%s\n' "$1" "$output"; return 1; }; }

setup() { preparer; }
teardown() { chmod -R u+w "$R" 2>/dev/null; rm -rf "$R"; }     # 40 Mo par test : rendus tout de suite
