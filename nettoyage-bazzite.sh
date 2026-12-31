#!/usr/bin/env bash
# =============================================================================
#  nettoyage-bazzite.sh — Analyse et nettoyage PRUDENT d'un PC sous Bazzite
#  Version 1.3.6 — 2026-12-26
# =============================================================================
#  Bazzite est une distribution « atomique » (Fedora Atomic + rpm-ostree) :
#  le système (/usr) est une image en lecture seule, donc on ne nettoie PAS
#  le système comme sur une distro classique (pas de « dnf autoremove »).
#  Ce qui grossit avec le temps, ce sont surtout :
#    - les runtimes Flatpak et images Podman qui ne servent plus,
#    - le cache Homebrew, les journaux systemd, les core dumps,
#    - les caches de ton dossier perso et des applis Flatpak,
#    - Steam : caches de shaders et préfixes Proton de jeux désinstallés.
#
#  GARANTIES DE SÉCURITÉ
#    • Mode par défaut = ANALYSE : rien n'est supprimé.
#    • Le déploiement de secours (rollback) n'est JAMAIS supprimé.
#    • Jamais touchés : jeux Steam (steamapps/common), userdata Steam, config
#      Steam, versions de Proton installées, tes documents, tes disques.
#    • Les données qui peuvent contenir des SAUVEGARDES (préfixes Proton,
#      données Flatpak d'applis désinstallées) sont demandées une par une [o/N],
#      jamais en automatique (même avec --auto).
#    • Chaque suppression est inscrite dans un journal (voir le Bilan).
#    • Garde-fou : le script refuse de supprimer hors de zones connues.
# =============================================================================

set -uo pipefail   # -u : erreur si variable non définie ; pipefail : une erreur dans un pipe est remontée
shopt -s nullglob  # un motif comme dossier/* qui ne trouve rien donne une liste vide (et pas le texte du motif)
VERSION_SCRIPT="1.3.6"

# ---------------------------------------------------------------------------
# Aide et choix du mode
# ---------------------------------------------------------------------------
aide() {
  cat <<'EOF'
Usage :
  ./nettoyage-bazzite.sh              Mode ANALYSE : mesure tout, ne supprime RIEN
  ./nettoyage-bazzite.sh --nettoyer   Mode NETTOYAGE : demande [o/N] avant chaque action
  ./nettoyage-bazzite.sh --auto       Comme --nettoyer, mais répond « oui » tout seul aux
                                      nettoyages SANS RISQUE (caches, runtimes inutiles,
                                      logs...). Tout ce qui peut contenir tes données
                                      (sauvegardes, corbeille, téléchargements Steam,
                                      mises à jour) est TOUJOURS demandé.
  ./nettoyage-bazzite.sh --aide       Affiche cette aide

À lancer en utilisateur normal (SANS sudo). Le mot de passe sera demandé
uniquement pour les étapes système (rpm-ostree, journaux, core dumps,
réparation Flatpak système) ; Flatpak peut aussi ouvrir sa propre fenêtre
d'authentification pour les applis installées « pour tout le système ».
Ferme tes jeux et tes applis avant de nettoyer.
Code de sortie : 0 = tout va bien, 1 = le script n'a pas démarré (option refusée,
lancé en root), 2 = au moins une étape acceptée n'a pas abouti (listée au Bilan),
130 = arrêté avec Ctrl+C.
Astuce : ./nettoyage-bazzite.sh | tee rapport.txt  → garde une copie du rapport.
EOF
}

MODE="analyse"
if (( $# > 1 )); then { echo "Une seule option à la fois."; aide; } >&2; exit 1; fi
case "${1:-}" in
  ""|--analyse|-a)  MODE="analyse" ;;
  --nettoyer|-n)    MODE="nettoyer" ;;
  --auto)           MODE="auto" ;;
  --aide|-h|--help) aide; exit 0 ;;
  *) { echo "Option inconnue : $1"; aide; } >&2; exit 1 ;;
esac

if [[ $EUID -eq 0 ]]; then
  echo "Lance ce script SANS sudo : sinon il nettoierait le dossier de root au lieu du tien." >&2
  exit 1
fi

# ---------------------------------------------------------------------------
# Affichage (couleurs seulement si on écrit dans un vrai terminal)
# ---------------------------------------------------------------------------
if [[ -t 1 ]]; then
  GRAS=$'\e[1m'; VERT=$'\e[32m'; JAUNE=$'\e[33m'; ROUGE=$'\e[31m'; BLEU=$'\e[36m'; RAZ=$'\e[0m'
else
  GRAS=""; VERT=""; JAUNE=""; ROUGE=""; BLEU=""; RAZ=""
fi

titre()  { printf '\n%s━━━ %s ━━━%s\n' "$GRAS$BLEU" "$1" "$RAZ"; }
info()   { printf '  %s\n' "$*"; }
astuce() { printf '  %s💡 %s%s\n' "$JAUNE" "$*" "$RAZ"; }
alerte() { printf '  %s⚠  %s%s\n' "$ROUGE" "$*" "$RAZ"; }
ok()     { printf '  %s✔ %s%s\n' "$VERT" "$*" "$RAZ"; }
ligne()  { printf '    %-10s %s\n' "$1" "$2"; }      # « taille   description »
existe() { command -v "$1" >/dev/null 2>&1; }       # la commande existe-t-elle ?
# shellcheck disable=SC2088   # le « ~ » est affiché tel quel, ce n'est pas un chemin à développer
court()  {    # ton dossier perso affiché « ~ », qu'il soit écrit /var/home/... (vrai chemin) ou /home/... (lien)
  local p="$1"
  if [[ "$p" == "$HOME_REEL"/* ]]; then p="~/${p#"$HOME_REEL"/}"
  elif [[ "$p" == "$HOME"/* ]]; then p="~/${p#"$HOME"/}"; fi
  printf '%s' "$p"
}

# Journal des actions acceptées (uniquement hors mode analyse)
LOG=""
if [[ "$MODE" != "analyse" ]]; then
  _dir_log="${XDG_STATE_HOME:-$HOME/.local/state}/nettoyage-bazzite"
  if mkdir -p "$_dir_log" 2>/dev/null; then LOG="$_dir_log/$(date +%F_%H-%M-%S).log"; fi
fi
journaliser() { [[ -n "$LOG" ]] && printf '%s  %s\n' "$(date '+%F %T')" "$1" >>"$LOG"; return 0; }

# Retient ce qui a été accepté mais n'a pas abouti : inscrit au journal, rappelé au Bilan, et code de sortie 2
ECHECS=()
noter_echec() { ECHECS+=("$1"); journaliser "ÉCHEC : $1"; }
refuser() { alerte "Refusé ($1) : $2"; noter_echec "refusé ($1) : $2"; }

# Taille réellement occupée sur le disque (en octets) d'un ou plusieurs chemins.
# du -s : total d'un dossier ; -B1 : en octets. 0 si le chemin n'existe pas.
octets() {
  local total=0 t p
  for p in "$@"; do
    [[ -e "$p" ]] || continue
    t=$(du -s -B1 -- "$p" 2>/dev/null | awk '{print $1}')
    total=$(( total + ${t:-0} ))
  done
  echo "$total"
}

# Octets → texte lisible (ex : 1.5Go). numfmt fait partie de coreutils. Moins de 1 Kio : « 0 o », « 512 o ».
humain() {
  local n="${1:-0}"
  [[ "$n" =~ ^[0-9]+$ ]] || n=0
  if (( n < 1024 )); then printf '%s o\n' "$n"; return; fi
  numfmt --to=iec --suffix=o --format='%.1f' "$n" 2>/dev/null || echo "$n o"
}

# Date de dernière modification d'un chemin (AAAA-MM-JJ)
date_modif() { local v; v=$(stat -c %y -- "$1" 2>/dev/null) || return 0; printf '%s' "${v%% *}"; }

# Cumul de l'espace « récupérable » mesuré pendant l'analyse
POTENTIEL=0
compter() { POTENTIEL=$(( POTENTIEL + ${1:-0} )); }

# Pose une question o/N.  Usage : demander "question" [sur]
#  - mode analyse : ne demande rien, affiche ce qui serait proposé, répond « non ».
#  - mode auto + niveau « sur » : répond « oui » tout seul (nettoyages sans risque).
#  - sinon : demande. Par défaut (Entrée) : NON.
demander() {
  local q="$1" niveau="${2:-sensible}" rep=""
  if [[ "$MODE" == "analyse" ]]; then
    printf '  %s[analyse] proposé avec --nettoyer : %s%s\n' "$BLEU" "$q" "$RAZ"
    return 1
  fi
  if [[ "$MODE" == "auto" && "$niveau" == "sur" ]]; then
    printf '  %s➜ [auto] %s%s\n' "$BLEU" "$q" "$RAZ"
    journaliser "ACCEPTÉ (auto) : $q"
    return 0
  fi
  read -r -p "  ${GRAS}➜ $q [o/N] ${RAZ}" rep || return 1
  rep=${rep,,}                                   # en minuscules : « Oui », « OUI », « O »... sont acceptés
  if [[ "$rep" =~ ^(o|oui|y|yes)$ ]]; then journaliser "ACCEPTÉ : $q"; return 0; fi
  return 1
}

# Lance une commande puis dit si elle a réussi ; un échec (mot de passe refusé,
# appli ouverte...) est affiché et inscrit au journal.  Usage : executer "message si réussite" commande [arguments...]
executer() {
  local msg="$1" rc
  shift
  "$@"; rc=$?
  if (( rc == 0 )); then ok "$msg"; return 0; fi
  alerte "Échec de : $* (code $rc)"
  noter_echec "$* (code $rc)"
  return "$rc"
}

# Ajoute un élément à un tableau s'il n'y est pas déjà (le 1er argument est le NOM du tableau)
ajouter_unique() {
  local -n _tab="$1"   # « nameref » : _tab devient un alias du tableau dont on a passé le nom
  local e
  for e in "${_tab[@]}"; do [[ "$e" == "$2" ]] && return 0; done
  _tab+=("$2")
}

# ---------------------------------------------------------------------------
# Garde-fou de suppression
# ---------------------------------------------------------------------------
# On ne supprime QUE dans des « zones autorisées » connues à l'avance, et JAMAIS
# dans les chemins sensibles listés dans autorise().
# Le dossier parent est résolu (realpath) mais PAS le dernier élément :
# si la cible est un lien symbolique, on supprime le lien, jamais ce vers quoi il pointe.
HOME_REEL=$(realpath -- "$HOME")
ZONES_AUTORISEES=()
autoriser_zone() {
  local z
  z=$(realpath -m -- "$1")
  [[ "$z" == /?* ]] && ajouter_unique ZONES_AUTORISEES "$z"      # vide (realpath en échec) ou « / » : tout le disque serait autorisé
}
for _z in "$HOME_REEL/.cache" "$HOME_REEL/.npm" "$HOME_REEL/.cargo/registry" \
          "$HOME_REEL/.nv" "$HOME_REEL/.var/app" "$HOME_REEL/.local/share/Trash"; do
  autoriser_zone "$_z"
done

normaliser() { printf '%s/%s' "$(realpath -m -- "$(dirname -- "$1")")" "$(basename -- "$1")"; }

# $1 = chemin normalisé ; $2 = « strict » (doit être DANS une zone) ou « large » (la zone elle-même est acceptée)
autorise() {
  local c="$1" z
  # Chemins critiques : refusés quoi qu'il arrive
  case "$c" in
    */steamapps/common|*/steamapps/common/*|*/steamapps/workshop|*/steamapps/workshop/*) return 1 ;;
    */steamapps/compatdata) return 1 ;;                       # le dossier lui-même (seuls ses sous-dossiers orphelins sont visés)
    */userdata|*/userdata/*|*/Steam/config|*/Steam/config/*) return 1 ;;
    */compatibilitytools.d|*/compatibilitytools.d/*) return 1 ;;
  esac
  for z in "${ZONES_AUTORISEES[@]}"; do
    [[ "$c" == "$z"/* ]] && return 0
    [[ "${2:-strict}" == "large" && "$c" == "$z" ]] && return 0
  done
  return 1
}

# Chemins refusés quoi qu'il arrive (le 1er argument est le chemin NORMALISÉ) : la racine,
# ton dossier perso lui-même, et tout chemin qui finit par « . » ou « .. »
# (ex : ~/.cache/.. désigne ton dossier perso entier, ~/.var/app/. toutes les données Flatpak).
chemin_dangereux() {
  local n="$1"
  [[ "$n" =~ ^/+$ || "$n" == "$HOME_REEL" || "$n" == */. || "$n" == */.. ]]
}

# Le dossier $1 contient-il des jeux Steam ou des versions de Proton ?
# Cherché à toute profondeur : dans une bouteille de Bottles, « steamapps » est 8 niveaux plus bas.
# Exception : beaucoup de préfixes Proton ont un « steamapps » (dans pfx/drive_c/...) réduit à un minuscule
# libraryfolders.vdf. Aucun jeu dedans : le compter rendait ces préfixes impossibles à supprimer.
# Majuscules ignorées : le Steam de Windows a longtemps nommé ce dossier « SteamApps ».
contient_steam() {
  local s
  while IFS= read -r -d '' s; do
    if [[ "${s,,}" == */drive_c/*/steamapps && -r "$s" && -x "$s" \
          && -z "$(find "$s" -mindepth 1 ! -iname libraryfolders.vdf -print -quit 2>/dev/null)" ]]; then continue; fi
    return 0
  done < <(find "$1" -type d \( -iname steamapps -o -iname compatibilitytools.d \) -print0 2>/dev/null)
  return 1
}

# Le numéro $1 est-il celui d'un raccourci « jeu non-Steam » ? Leur appid dépasse 2147483647 (bit de poids fort à 1)
# et ils n'ont pas d'appmanifest : il ne faut donc PAS les prendre pour des orphelins.
# La longueur est testée d'abord : bash compte sur 64 bits signés, un numéro plus grand y devient négatif.
jeu_non_steam() { (( ${#1} > 10 )) || (( 10#$1 > 2147483647 )); }

# Steam a pu être ouvert pendant qu'une question attendait sa réponse : on revérifie juste avant d'agir.
# 0 = le chemin (normalisé) appartient à Steam et Steam tourne : il ne faut pas y toucher.
steam_occupe() {
  [[ "$1" == */steamapps/* || "$1" == */appcache/httpcache ]] || return 1
  steam_ouvert || return 1
  refuser "Steam vient d'être ouvert" "$(court "$1")"
}

supprimer() {
  local n
  n="$(normaliser "$1")"
  if chemin_dangereux "$n"; then refuser "chemin dangereux" "$1"; return 1; fi
  if ! autorise "$n" strict; then refuser "zone protégée ou hors des zones prévues" "$n"; return 1; fi
  # Refus aussi si la cible CONTIENT des jeux Steam ou des versions de Proton
  # (ex : données d'un ancien Steam Flatpak restées dans ~/.var/app/com.valvesoftware.Steam).
  if [[ -d "$n" && ! -L "$n" ]] && contient_steam "$n"; then
    refuser "contient une bibliothèque Steam ou des versions de Proton" "$n"; return 1
  fi
  if steam_occupe "$n"; then return 1; fi
  journaliser "SUPPRIMÉ : $n"
  # --one-file-system : si un autre disque est monté quelque part dedans, on ne descend pas dans ce disque
  rm -rf --one-file-system -- "$n" || { alerte "Suppression incomplète : $n"; noter_echec "suppression incomplète de $n"; return 1; }
}

# Vide un dossier (garde le dossier lui-même, supprime son contenu, fichiers cachés compris)
vider() {
  local n
  n="$(normaliser "$1")"
  if chemin_dangereux "$n"; then refuser "chemin dangereux" "$1"; return 1; fi
  if [[ -L "$n" ]]; then alerte "Ignoré (lien symbolique, on n'y touche pas) : $(court "$n")"; noter_echec "ignoré (lien symbolique) : $n"; return 1; fi
  [[ -d "$n" ]] || return 0                                    # rien à vider
  if ! autorise "$n" large; then
    refuser "zone protégée ou hors des zones prévues" "$n"; return 1
  fi
  if steam_occupe "$n"; then return 1; fi
  journaliser "VIDÉ : $n"
  # -xdev : même prudence que rm --one-file-system
  find "$n" -xdev -mindepth 1 -delete 2>/dev/null || { noter_echec "vidage incomplet de $n"; return 1; }
}

# Des éléments n'ont pas pu être supprimés (dossier protégé en écriture...) : on garde LEURS fiches .trashinfo,
# sinon Dolphin ne saurait plus où les restaurer. Les autres fiches partent.
vider_fiches() {
  local c="$1" n f nom
  local -a partantes=()
  n="$(normaliser "$c/info")"
  if [[ -L "$n" || ! -d "$n" ]] || chemin_dangereux "$n" || ! autorise "$n" large; then return 1; fi
  for f in "$n"/*.trashinfo "$n"/.[!.]*.trashinfo "$n"/..?*.trashinfo; do
    nom=${f##*/}; nom=${nom%.trashinfo}
    [[ -e "$c/files/$nom" || -L "$c/files/$nom" ]] || partantes+=("$f")
  done
  (( ${#partantes[@]} )) || return 0
  journaliser "VIDÉ (sauf les fiches des éléments restants) : $n"
  printf '%s\0' "${partantes[@]}" | xargs -0 rm -f --      # par stdin : des milliers de fiches dépasseraient la longueur maximale d'une commande
}

# Vide une corbeille en gardant sa structure (files/, info/) pour que Dolphin la retrouve
vider_corbeille() {
  local c="$1" e=0
  if vider "$c/files"; then vider "$c/info" || e=1; else e=1; vider_fiches "$c"; fi
  if [[ -e "$c/directorysizes" ]]; then supprimer "$c/directorysizes" || e=1; fi
  return "$e"
}

# Le client Steam s'appelle « steam » : ubuntu12_32/steam (ancien client 32 bits) ou steamrt64/steam (client 64 bits).
# pgrep -f en secours, au cas où le nom du processus serait différent.
steam_ouvert() { pgrep -x steam >/dev/null 2>&1 || pgrep -f '(ubuntu12_32|steamrt64)/steam' >/dev/null 2>&1; }

# Liste des applis Flatpak installées (identifiants de type org.exemple.App), une par ligne
liste_flatpak() {
  flatpak list --app --columns=application 2>/dev/null | grep -E '^[A-Za-z0-9_-]+(\.[A-Za-z0-9_-]+)+$' || true
}

# Dit pourquoi garder ~/.var/app/$1 quand « flatpak list » ne donne pas ce nom ; rien, et 1, si l'appli est bien désinstallée.
#  - Appli renommée par une mise à jour : ses données ne passent sous le nouveau nom qu'à son premier lancement. D'ici là,
#    seul le fichier « deploy » de la nouvelle cite l'ancien nom (-z : les textes y sont séparés par des octets nuls).
#  - Appli abîmée : « flatpak list » la saute sans rien dire, mais son dossier d'installation est encore là.
encore_installee() {
  local base f
  for base in /var/lib/flatpak/app "$HOME_REEL/.local/share/flatpak/app"; do
    if [[ -e "$base/$1" ]]; then echo "appli installée mais abîmée : « flatpak list » ne la voit plus"; return 0; fi
    f=$(grep -lzxsF -- "$1" /dev/null "$base"/*/*/*/active/deploy | head -n1)      # /dev/null : sans aucun fichier, grep lirait le clavier
    if [[ -n "$f" ]]; then f=${f#"$base"/}; echo "une mise à jour a renommé cette appli en ${f%%/*}, qui reprend ces données à son premier lancement"; return 0; fi
  done
  return 1
}

# Applis Flatpak en cours d'exécution (une par ligne ; une appli peut apparaître plusieurs fois)
liste_flatpak_en_cours() {
  flatpak ps --columns=application 2>/dev/null | grep -E '^[A-Za-z0-9_-]+(\.[A-Za-z0-9_-]+)+$' || true
}

# ---------------------------------------------------------------------------
# Repérage de Steam et de ses bibliothèques (y compris sur ton 2e SSD)
# ---------------------------------------------------------------------------
STEAM_RACINES=()
STEAM_BIBLIOS=()
STEAM_MANQUANTES=()   # bibliothèques déclarées dans Steam mais introuvables (disque non monté ?)
STEAM_BLOQUEES=()     # bibliothèques dont le disque ne répond pas (USB en panne, ntfs-3g bloqué... voir repond())
declare -A STEAM_APPS_VDF=()   # « bibliothèque<TAB>appid » → taille : les jeux que Steam y croit installés

# Lit un libraryfolders.vdf. Sortie : « P<TAB>chemin » pour chaque bibliothèque, puis
# « A<TAB>chemin<TAB>appid<TAB>taille » pour chaque jeu de son bloc "apps".
# shellcheck disable=SC2016   # programme awk : ses $0, $1... sont pour awk, pas pour bash
PARSE_VDF='
  match($0, /^[[:space:]]*"path"[[:space:]]*"/) {
    p = substr($0, RLENGTH + 1); sub(/"[[:space:]]*$/, "", p); print "P\t" p; apps = 0; next
  }
  /^[[:space:]]*"apps"[[:space:]]*$/ { apps = 1; next }
  apps && /^[[:space:]]*}/ { apps = 0; next }
  apps && /^[[:space:]]*"[0-9]+"[[:space:]]+"[0-9]+"/ { gsub(/"/, ""); print "A\t" p "\t" $1 "\t" $2 }
'
decouvrir_steam() {
  local d r vdf p type id t
  local -A sonde=()   # chemin → ok / bloque : les deux .vdf listent les mêmes bibliothèques, on ne sonde chacune qu'une fois
  # Bazzite installe Steam en natif (~/.local/share/Steam, ~/.steam/steam est un lien vers lui).
  # On regarde aussi l'emplacement de la version Flatpak, au cas où.
  for d in "$HOME_REEL/.local/share/Steam" "$HOME_REEL/.steam/steam" \
           "$HOME_REEL/.var/app/com.valvesoftware.Steam/.local/share/Steam"; do
    [[ -d "$d/steamapps" ]] || continue
    r=$(realpath -- "$d")
    ajouter_unique STEAM_RACINES "$r"
  done
  for r in "${STEAM_RACINES[@]}"; do
    ajouter_unique STEAM_BIBLIOS "$r"
    # libraryfolders.vdf liste toutes les bibliothèques (lignes  "path"  "/chemin") et, pour chacune, ses jeux
    for vdf in "$r/steamapps/libraryfolders.vdf" "$r/config/libraryfolders.vdf"; do
      [[ -f "$vdf" ]] || continue
      while IFS=$'\t' read -r type p id t; do
        if [[ "$type" == A ]]; then STEAM_APPS_VDF["$p"$'\t'"$id"]=$t; continue; fi
        # Disque qui ne répond pas : le moindre test dessus (même [[ -d ]]) figerait le script pour toujours
        if [[ -n "$p" ]]; then
          if [[ -z "${sonde[$p]:-}" ]]; then
            if repond "$p"; then sonde["$p"]=ok; else sonde["$p"]=bloque; fi
          fi
          if [[ "${sonde[$p]}" == bloque ]]; then ajouter_unique STEAM_BLOQUEES "$p"; continue; fi
        fi
        if [[ -d "$p/steamapps" ]]; then
          ajouter_unique STEAM_BIBLIOS "$(realpath -- "$p")"
        else
          ajouter_unique STEAM_MANQUANTES "$p"
        fi
      done < <(awk "$PARSE_VDF" "$vdf")
    done
  done
}

# Espace libre (octets) et point de montage d'un chemin
libre()   { df -B1 --output=avail -- "$1" 2>/dev/null | tail -n1 | tr -d ' '; }
montage() { df --output=target -- "$1" 2>/dev/null | tail -n1; }

# Le dossier $1 est-il un disque monté à part ? Les points de montage du système (/, /run, /var...)
# ne comptent pas : une clé USB débranchée dont /run/media/<toi> n'existe plus remonterait jusqu'à /run.
disque_monte() {
  case "$1" in
    /|/run|/run/media|/var|/var/mnt|/mnt|/media|/tmp|/home|/var/home|/usr|/etc|/sysroot|/boot) return 1 ;;
  esac
  [[ "$1" == /run/media/* && "${1#/run/media/}" != */* ]] && return 1    # /run/media/<utilisateur>
  mountpoint -q -- "$1" 2>/dev/null
}

# Disque prévu dans /etc/fstab pour le point de montage $1 (UUID=..., /dev/disk/by-uuid/..., LABEL=...).
# fstab peut dire /mnt/x quand Steam dit /var/mnt/x (/mnt est un lien vers /var/mnt) : on compare les vrais chemins.
source_fstab() {
  local s m cible
  cible=$(realpath -m -- "$1")      # les DEUX côtés sont résolus : Steam peut lui aussi écrire /mnt/x
  while read -r s m; do
    [[ "$(realpath -m -- "$(printf '%b' "$m")")" == "$cible" ]] && { printf '%b' "$s"; return 0; }   # findmnt -r écrit « \x20 » pour une espace
  done < <(findmnt --fstab -rn -o SOURCE,TARGET 2>/dev/null)
  return 1
}

# Ce disque est-il branché ? 0 = oui, 1 = non, 2 = impossible à dire (disque réseau...)
disque_branche() {
  case "$1" in
    UUID=*)     [[ -e "/dev/disk/by-uuid/${1#UUID=}" ]] ;;
    LABEL=*)    [[ -e "/dev/disk/by-label/${1#LABEL=}" ]] ;;
    PARTUUID=*) [[ -e "/dev/disk/by-partuuid/${1#PARTUUID=}" ]] ;;
    /dev/*)     [[ -e "$1" ]] ;;
    *)          return 2 ;;
  esac
}
declare -A LIBRE_AVANT=()
MAJ_LANCEE=0   # 1 si « ujust update » a été lancé : ce qu'il télécharge fausse le gain affiché au Bilan

# =============================================================================
# 0. Mises à jour (facultatif)
# =============================================================================
etat_service() { systemctl show -p ActiveState --value "$1" 2>/dev/null; }   # active, inactive, failed...

section_maj() {
  titre "0. Mises à jour (facultatif)"
  info "Mettre à jour AVANT de nettoyer rend « inutiles » les anciens runtimes Flatpak et images : le nettoyage libère alors plus."
  if ! existe ujust; then info "ujust absent : étape ignorée."; return; fi
  if demander "Lancer 'ujust update' (système, Flatpak, Distrobox, Brew : peut durer un moment) ?"; then
    MAJ_LANCEE=1
    # La recette de Bazzite passe l'affichage à jq et rend le code de jq : 0, même si la mise à jour a échoué.
    # On demande donc à systemd comment s'est fini le service qui l'a faite (le même que choisit la recette :
    # la mise à jour automatique si elle tourne déjà, sinon la manuelle).
    local unite=uupd-manual.service en_route=0 debut
    case "$(etat_service "$unite")" in ""|inactive|failed) ;; *) en_route=1 ;; esac
    case "$(etat_service uupd.service)" in ""|inactive|failed) ;; *) unite=uupd.service; en_route=1 ;; esac
    debut=$(date +%s)
    if ujust update && [[ "$(etat_service "$unite")" != failed ]]; then
      # Autorisation refusée : le service ne démarre pas, et la recette rend 0 quand même. systemd oublie l'état d'un
      # service dès qu'il a fini : la seule preuve qu'il a tourné est sa trace dans le journal du système.
      if (( ! en_route )) && existe journalctl && [[ -z "$(journalctl -q -u "$unite" --since "@$debut" -n 1 -o cat 2>/dev/null)" ]]; then
        alerte "La mise à jour ne semble pas avoir démarré (autorisation refusée ?) : aucune trace de $unite dans le journal du système."
        noter_echec "ujust update (pas démarré ?)"
      else
        ok "Mises à jour terminées (un redémarrage peut être nécessaire pour utiliser le nouveau système)"
      fi
    else
      alerte "La mise à jour a échoué, en tout ou en partie. Détails : journalctl -e -u $unite"
      noter_echec "ujust update (voir journalctl -u $unite)"
    fi
  fi
}

# =============================================================================
# 1. Système de base : rpm-ostree
# =============================================================================
# Petit programme Python (python3 est présent sur Bazzite) qui lit l'état
# rpm-ostree au format JSON et l'affiche lisiblement. Partout, « python3 -I » : sans -I, un fichier json.py
# qui se trouve dans le dossier courant (celui où tu fais un clic droit dans Dolphin) serait exécuté.
# Dernière ligne = « @@ nb_déploiements nb_épinglés nb_secours ».
PY_DEPLOIEMENTS=$(cat <<'PY'
import json, sys
try:
    deps = json.load(sys.stdin).get("deployments", [])
except Exception:
    sys.exit(1)
if not deps:
    sys.exit(1)
actuel = next((i for i, d in enumerate(deps) if d.get("booted")), 0)
for i, d in enumerate(deps):
    if i == actuel:
        etat = "● actuel (celui qui tourne)"
    elif i < actuel:
        etat = "⏳ en attente (au prochain redémarrage)"
    else:
        etat = "↩ secours / rollback"
    pin = "  📌 épinglé" if d.get("pinned") else ""
    version = str(d.get("version", "?"))
    print("    [%d] %-22s %s%s" % (i, version, etat, pin))
b = deps[actuel]
couches = list(b.get("requested-packages", [])) + list(b.get("requested-local-packages", []))
if couches:
    print("  Paquets ajoutés par-dessus l'image (layering) : " + ", ".join(couches))
else:
    print("  Aucun paquet ajouté par-dessus l'image (layering) : parfait.")
print("@@ %d %d %d" % (len(deps), sum(1 for d in deps if d.get("pinned")), len(deps) - 1 - actuel))
PY
)

section_systeme() {
  titre "1. Système de base (rpm-ostree)"
  info "Chaque mise à jour crée un nouveau « déploiement » (une image complète du système)."
  info "Le précédent est gardé comme secours : au démarrage tu peux le choisir si la mise à jour casse quelque chose."
  if ! existe rpm-ostree; then info "rpm-ostree absent : étape ignorée."; return; fi

  local sortie="" pin=0 secours=0 _
  if existe python3; then
    sortie=$(rpm-ostree status --json 2>/dev/null | python3 -I -c "$PY_DEPLOIEMENTS" 2>/dev/null) || sortie=""
  fi
  if [[ -n "$sortie" ]]; then
    read -r _ _ pin secours <<<"$(tail -n1 <<<"$sortie")"
    sed '$d' <<<"$sortie"     # tout sauf la dernière ligne technique
  else
    rpm-ostree status 2>/dev/null | head -n 30 | sed 's/^/    /'
  fi

  astuce "'rpm-ostree cleanup -bm' efface les fichiers temporaires (-b) et le cache des métadonnées RPM (-m). Aucun déploiement n'est touché : sans risque."
  if demander "Lancer 'sudo rpm-ostree cleanup -bm' ?" sur; then
    executer "Nettoyage rpm-ostree terminé" sudo rpm-ostree cleanup -bm
  fi

  if (( pin > 0 )); then
    info "$pin déploiement(s) épinglé(s) : jamais supprimés automatiquement (pour en libérer un : sudo ostree admin pin --unpin <numéro>)."
  fi
  if (( secours > 0 )); then
    ok "Déploiement de secours conservé : c'est ton filet de sécurité, ce script n'y touche jamais."
  fi
}

# =============================================================================
# 2. Flatpak
# =============================================================================
section_flatpak() {
  titre "2. Applications Flatpak"
  if ! existe flatpak; then info "flatpak absent : étape ignorée."; return; fi
  info "Une appli Flatpak tourne dans un bac à sable et s'appuie sur un « runtime » partagé (KDE, GNOME, Freedesktop...)."
  info "Quand une appli passe à un runtime plus récent ou est désinstallée, l'ancien runtime peut rester."
  info "Taille actuelle : système $(humain "$(octets /var/lib/flatpak)") · utilisateur $(humain "$(octets "$HOME_REEL/.local/share/flatpak")") (approximatif : Flatpak déduplique les fichiers)"

  if demander "Désinstaller les runtimes/extensions plus utilisés (flatpak uninstall --unused) ?" sur; then
    executer "Runtimes inutilisés supprimés" flatpak uninstall --unused -y
  fi
  if demander "Réparer les installations Flatpak (flatpak repair : utile seulement si une appli Flatpak refuse de se lancer ou de se mettre à jour ; prend plusieurs minutes) ?"; then
    executer "Réparation Flatpak terminée (applis de ton compte)" flatpak repair --user
    executer "Réparation Flatpak terminée (applis du système)" sudo flatpak repair --system
  fi

  local -A installees=()
  local id d t total=0
  while IFS= read -r id; do [[ -n "$id" ]] && installees["$id"]=1; done < <(liste_flatpak)
  if (( ${#installees[@]} == 0 )); then
    alerte "Impossible de lister les applis Flatpak installées : vérification de ~/.var/app ignorée par prudence."
    return
  fi

  # --- Caches des applis installées (~/.var/app/<appli>/cache) : se recréent tout seuls.
  # Ceux des applis ouvertes sont laissés de côté (Discord & co tournent souvent en fond).
  local -A en_cours=()
  while IFS= read -r id; do [[ -n "$id" ]] && en_cours["$id"]=1; done < <(liste_flatpak_en_cours)
  local -a caches_app=() ouvertes=() deplacees=()
  local -A taille_c=()
  local total_c=0
  for d in "$HOME_REEL"/.var/app/*/cache; do
    [[ -d "$d" && ! -L "$d" ]] || continue
    id=${d%/cache}; id=${id##*/}
    [[ -n "${installees[$id]:-}" ]] || continue     # appli désinstallée : traitée plus bas avec le reste de ses données
    t=$(octets "$d"); (( t >= 1048576 )) || continue
    if [[ -n "${en_cours[$id]:-}" ]]; then ouvertes+=("$id"); continue; fi
    # Dossier d'appli déplacé (~/.var/app/<appli> est un lien vers un autre disque) : vider() le refuserait, on ne propose donc rien
    if ! autorise "$(normaliser "$d")" strict; then deplacees+=("$id"); continue; fi
    caches_app+=("$d"); taille_c["$d"]=$t; total_c=$(( total_c + t ))
  done
  if (( ${#caches_app[@]} )); then
    compter "$total_c"
    info "Caches des applis Flatpak : $(humain "$total_c") au total ; les plus gros :"
    for d in "${caches_app[@]}"; do printf '%s\t%s\n' "${taille_c[$d]}" "$d"; done \
      | sort -rn | head -n 5 | while IFS=$'\t' read -r t d; do
          ligne "$(humain "$t")" "$(basename -- "$(dirname -- "$d")")"
        done
    if demander "Vider ces ${#caches_app[@]} caches d'applis Flatpak (sans toucher à leurs réglages ni leurs données) ?" sur; then
      local err=0
      for d in "${caches_app[@]}"; do vider "$d" || err=1; done
      if (( err )); then alerte "Certains caches Flatpak n'ont pas pu être vidés entièrement (appli ouverte ?)"; else ok "Caches Flatpak vidés"; fi
    fi
  fi
  if (( ${#ouvertes[@]} )); then
    info "Caches laissés de côté car l'appli est ouverte : ${ouvertes[*]} (ferme-la puis relance pour les vider)."
  fi
  if (( ${#deplacees[@]} )); then
    info "Caches laissés de côté car le dossier de l'appli a été déplacé (lien symbolique) : ${deplacees[*]} (à vider à la main)."
  fi

  # --- Données laissées dans ~/.var/app par des applis désinstallées
  local -a orphelins=() vides=() steam_gardes=() gardees=()
  local raison
  local -A taille=()
  total=0
  for d in "$HOME_REEL"/.var/app/*/; do
    d=${d%/}; id=${d##*/}
    [[ -n "${installees[$id]:-}" ]] && continue
    # Dossier sans aucun fichier (au plus des sous-dossiers vides) : rien à perdre ni à gagner, on ne demande rien.
    # L'intégration navigateur de Plasma en recrée un par navigateur Flatpak connu (Edge, Chromium...) à chaque connexion.
    if [[ -z "$(find "$d" -mindepth 1 ! -type d -print -quit 2>/dev/null)" ]]; then vides+=("$id"); continue; fi
    if raison=$(encore_installee "$id"); then gardees+=("$id ($raison)"); continue; fi
    # Jeux ou versions de Proton dedans (ex : ancien Steam Flatpak) : le garde-fou de supprimer() refuserait, on ne demande donc rien
    if contient_steam "$d"; then
      steam_gardes+=("$id"); continue
    fi
    orphelins+=("$d"); t=$(octets "$d"); taille["$d"]=$t; total=$(( total + t ))
  done
  if (( ${#vides[@]} )); then
    info "${#vides[@]} dossier(s) vide(s) d'applis désinstallées ignoré(s) dans ~/.var/app : aucun fichier dedans (Plasma en recrée un par navigateur Flatpak à chaque connexion)."
  fi
  for id in "${gardees[@]}"; do info "Gardé : ~/.var/app/$id."; done
  for id in "${steam_gardes[@]}"; do
    info "Gardé : ~/.var/app/$id (appli désinstallée, mais il contient des jeux Steam ou des versions de Proton : à trier à la main)."
  done
  if (( ${#orphelins[@]} == 0 )); then ok "Aucune donnée d'appli désinstallée dans ~/.var/app"; return; fi

  info "Données d'applis Flatpak DÉSINSTALLÉES restées dans ~/.var/app :"
  for d in "${orphelins[@]}"; do ligne "$(humain "${taille[$d]}")" "${d##*/}  (modifié le $(date_modif "$d"))"; done
  compter "$total"
  alerte "Ces dossiers peuvent contenir des sauvegardes ou des réglages (émulateurs, jeux...). Vérifie avant de supprimer."
  if demander "Passer en revue ces ${#orphelins[@]} dossier(s) un par un ?"; then
    # Toujours demandé, même en --auto : un dossier peut contenir des sauvegardes ou des mots de passe
    for d in "${orphelins[@]}"; do
      if demander "Supprimer ${d##*/} ($(humain "${taille[$d]}")) ?"; then
        supprimer "$d" && ok "Supprimé : ${d##*/}"
      fi
    done
  fi
}

# =============================================================================
# 3. Conteneurs : Podman / Distrobox
# =============================================================================
section_conteneurs() {
  titre "3. Conteneurs (Podman / Distrobox)"
  if ! existe podman; then info "podman absent : étape ignorée."; return; fi
  info "Distrobox crée des conteneurs Podman (ex : une Ubuntu ou une Arch qui tourne dans ton Bazzite)."
  info "Les « images » téléchargées restent sur le disque même quand plus aucun conteneur ne les utilise."
  local tailles boites
  if tailles=$(podman system df 2>/dev/null); then
    printf '    %s\n' "${tailles//$'\n'/$'\n'    }"
  else
    alerte "Podman n'arrive pas à mesurer la place prise (podman system df) ; le reste de cette étape n'en dépend pas. Sa réponse :"
    info "  $(podman system df 2>&1 >/dev/null | tail -n1 | cut -c1-200)"
  fi
  if existe distrobox; then
    boites=$(distrobox list 2>/dev/null)
    if [[ "$boites" == *$'\n'* ]]; then          # au moins une ligne sous l'en-tête « ID | NAME | STATUS | IMAGE »
      info "Tes conteneurs distrobox :"
      printf '    %s\n' "${boites//$'\n'/$'\n'    }"   # chaque ligne décalée de 4 espaces
    else
      info "Aucun conteneur distrobox."
    fi
  fi
  astuce "On utilise 'podman image prune -a' et PAS 'podman system prune' : ce dernier supprimerait aussi tes conteneurs distrobox arrêtés."
  astuce "Les images utilisées par un conteneur (même arrêté) sont gardées : seules les images orphelines partent (elles seront retéléchargées si besoin)."
  # Les images qu'aucun conteneur (même arrêté) n'utilise : ce sont elles que « podman image prune -a » supprime.
  # Exception : une image construite sur ce PC (podman build → « localhost/... ») ne peut PAS être retéléchargée.
  # (listes lues d'abord dans des variables : avec pipefail, « podman | grep -q » peut échouer à tort)
  local niveau_img=sur images utilisees id nom sans_nom=0 lisible=1
  local -a partantes=()
  if ! images=$(podman images --no-trunc --format '{{.ID}}\t{{.Repository}}:{{.Tag}}' 2>/dev/null) \
     || ! utilisees=$(podman ps -a --no-trunc --format '{{.ImageID}}' 2>/dev/null); then
    lisible=0; niveau_img=sensible     # listes illisibles : dans le doute, on demande
    alerte "Impossible de lister les images ou les conteneurs Podman : la suppression te sera demandée."
  else
    while IFS=$'\t' read -r id nom; do
      id=${id#sha256:}
      [[ "$id" =~ ^[0-9a-f]{12} ]] || continue
      grep -qE "^(sha256:)?${id:0:12}" <<<"$utilisees" && continue      # un conteneur s'en sert : elle reste
      if [[ "$nom" == "<none>:<none>" ]]; then sans_nom=$(( sans_nom + 1 )); else partantes+=("$nom"); fi
      [[ "$nom" == localhost/* ]] && niveau_img=sensible
    done <<<"$images"
    if (( ${#partantes[@]} == 0 && sans_nom == 0 )); then ok "Aucune image Podman inutilisée."; fi
  fi
  if (( ! lisible || ${#partantes[@]} || sans_nom )); then
    if (( lisible )); then
      info "Images qu'aucun conteneur n'utilise (un outil qui en a besoin, comme un banc d'essai, les retéléchargera) :"
      for nom in "${partantes[@]}"; do info "  • $nom"; done
      (( sans_nom )) && info "  • $sans_nom image(s) sans nom (restes de construction)"
      [[ "$niveau_img" == sensible ]] && alerte "Certaines ont été construites sur ce PC (localhost/...) : elles devront être reconstruites, pas retéléchargées."
    fi
    if demander "Supprimer les images Podman qu'aucun conteneur n'utilise ?" "$niveau_img"; then
      executer "Images inutilisées supprimées" podman image prune -af
    fi
  fi

  # Volumes : peuvent contenir des DONNÉES (bases de données...) → un par un, jamais en automatique
  local -a vols=()
  local v mp t
  while IFS= read -r v; do [[ -n "$v" ]] && vols+=("$v"); done \
    < <(podman volume ls -f dangling=true --format '{{.Name}}' 2>/dev/null)
  if (( ${#vols[@]} )); then
    alerte "Volumes Podman utilisés par aucun conteneur : ils peuvent contenir des données (bases, fichiers de projet)."
    for v in "${vols[@]}"; do
      mp=$(podman volume inspect --format '{{.Mountpoint}}' "$v" 2>/dev/null); t=$(octets "$mp")
      ligne "$(humain "$t")" "$v"
    done
    for v in "${vols[@]}"; do
      mp=$(podman volume inspect --format '{{.Mountpoint}}' "$v" 2>/dev/null); t=$(octets "$mp")
      if demander "Supprimer le volume Podman $v ($(humain "$t")) ?"; then
        executer "Volume supprimé : $v" podman volume rm "$v"
      fi
    done
  fi

  astuce "Pour supprimer un conteneur distrobox qui ne sert plus : distrobox rm <nom>"
  if existe docker; then
    info "Docker est aussi présent. Pour voir sa place : docker system df ; pour nettoyer : docker image prune -a"
  fi
}

# =============================================================================
# 4. Homebrew
# =============================================================================
section_brew() {
  titre "4. Homebrew (outils en ligne de commande)"
  if ! existe brew; then info "brew absent : étape ignorée."; return; fi
  info "Sur Bazzite, Homebrew installe des outils CLI dans /home/linuxbrew, sans toucher à l'image système."
  # « brew cleanup » lance aussi « brew autoremove » tout seul, sauf si HOMEBREW_NO_AUTOREMOVE est défini.
  # On le définit (aperçu compris) : l'autoremove reste une question à part, posée même en --auto.
  local apercu auto
  apercu=$(HOMEBREW_NO_AUTOREMOVE=1 brew cleanup -n --prune=all 2>/dev/null | tail -n1)
  apercu=${apercu#==> }
  # « This operation would free approximately 7.5MB of disk space. » → « environ 7.5MB à libérer »
  [[ "$apercu" =~ approximately\ (.+)\ of\ disk\ space ]] && apercu="environ ${BASH_REMATCH[1]} à libérer"
  auto=$(brew autoremove --dry-run 2>/dev/null | tail -n +2 | tr '\n' ' ')
  [[ -n "$auto" ]] && info "Dépendances devenues inutiles : $auto"
  # L'aperçu ne dit rien quand il n'y a rien à retirer : pas de question pour rien
  if [[ -z "$apercu" ]]; then
    ok "Cache Homebrew : rien à nettoyer."
  else
    info "Cache/anciennes versions : $apercu"
    if demander "Lancer 'brew cleanup --prune=all' (anciennes versions et cache) ?" sur; then
      executer "Cache Homebrew nettoyé" env HOMEBREW_NO_AUTOREMOVE=1 brew cleanup --prune=all
    fi
  fi
  # autoremove peut retirer un outil installé comme dépendance mais que tu utilises directement : toujours demandé
  if [[ -n "$auto" ]] && demander "Désinstaller ces dépendances devenues inutiles (brew autoremove) ?"; then
    executer "Dépendances inutiles désinstallées" brew autoremove
  fi
}

# =============================================================================
# 5. Journaux systemd et rapports de plantage
# =============================================================================
section_journaux() {
  titre "5. Journaux système et rapports de plantage"
  if existe journalctl; then
    info "systemd-journald garde l'historique des logs ; par défaut il peut monter jusqu'à 10 % du disque (plafonné à 4 Go)."
    local usage; usage=$(journalctl --disk-usage 2>/dev/null)      # « Archived and active journals take up 504.3M in the file system. »
    [[ "$usage" =~ take\ up\ ([0-9.,]+[A-Z]?)\ in ]] && usage="Les journaux occupent ${BASH_REMATCH[1]}."
    [[ -n "$usage" ]] && info "$usage"
    if demander "Ne garder que les 2 dernières semaines de logs (sudo journalctl --vacuum-time=2weeks) ?" sur; then
      executer "Journaux allégés" sudo journalctl --vacuum-time=2weeks
    fi
    local conf=/etc/systemd/journald.conf.d/50-limite-taille.conf
    if [[ ! -e "$conf" ]]; then
      astuce "Pour plafonner les logs durablement à 500 Mo, on peut créer $conf (le dossier /etc reste modifiable sur Bazzite)."
      if demander "Créer ce réglage (SystemMaxUse=500M) ?"; then
        if sudo mkdir -p "$(dirname "$conf")" \
          && printf '[Journal]\nSystemMaxUse=500M\n' | sudo tee "$conf" >/dev/null \
          && sudo systemctl restart systemd-journald; then
          ok "Limite de 500 Mo appliquée"
        else
          alerte "Échec de la création de $conf"; noter_echec "création de $conf"
        fi
      fi
    fi
  fi

  local dir_core=/var/lib/systemd/coredump t n
  if [[ -d "$dir_core" ]]; then
    n=$(find "$dir_core" -mindepth 1 -type f 2>/dev/null | wc -l)
    if (( n == 0 )); then
      ok "Aucun core dump."
    else
      t=$(octets "$dir_core")
      info "Core dumps : $n fichier(s), $(humain "$t") dans $dir_core"
      info "Ce sont des copies de la mémoire de programmes qui ont planté (jeux, Proton...). Utiles seulement pour déboguer."
      compter "$t"
      if demander "Supprimer les core dumps (sudo) ?" sur; then
        executer "Core dumps supprimés" sudo find "$dir_core" -mindepth 1 -type f -delete
      fi
    fi
  fi
}

# =============================================================================
# 6. Caches du dossier perso
# =============================================================================
# Format : seuil|chemin|explication. Uniquement des caches qui se recréent tout seuls.
# Seuil (en Mio) : en dessous, on n'y touche pas. Les caches de shaders GPU ne sont proposés qu'au-delà de
# 1,5 Gio : Mesa les plafonne lui-même à 1 Gio (MESA_SHADER_CACHE_MAX_SIZE, 1G par défaut) en retirant les plus
# anciens. Les vider plus tôt ne fait que ramener des saccades en jeu : en 1.2, avec un seuil de 256 Mio,
# ~/.cache/mesa_shader_cache était vidé à chaque passage et revenait à 400 Mo en deux jours. Un seuil de 1 Gio
# ne suffit pas : Mesa ne compte pas son index (2 Mio), donc un cache simplement plein peut le dépasser.
SEUIL_GPU=1536
CACHES_SURS=(
  "1|$HOME_REEL/.cache/thumbnails|miniatures d'images et de vidéos (recréées à l'affichage)"
  "$SEUIL_GPU|$HOME_REEL/.cache/mesa_shader_cache|shaders GPU compilés par Mesa (recréés ; petites saccades au 1er lancement)"
  "$SEUIL_GPU|$HOME_REEL/.cache/mesa_shader_cache_db|shaders GPU Mesa (nouveau format)"
  "$SEUIL_GPU|$HOME_REEL/.cache/radv_builtin_shaders|shaders intégrés du pilote AMD RADV (recréés)"
  "$SEUIL_GPU|$HOME_REEL/.cache/nvidia/GLCache|cache OpenGL NVIDIA (recréé)"
  "$SEUIL_GPU|$HOME_REEL/.nv/GLCache|cache OpenGL NVIDIA, ancien emplacement (recréé)"
  "1|$HOME_REEL/.cache/pip|paquets Python téléchargés par pip"
  "1|$HOME_REEL/.npm/_cacache|paquets téléchargés par npm"
  "1|$HOME_REEL/.cache/yarn|paquets téléchargés par Yarn"
  "1|$HOME_REEL/.cache/go-build|cache de compilation Go"
  "1|$HOME_REEL/.cargo/registry/cache|archives .crate téléchargées par Cargo (Rust)"
  "1|$HOME_REEL/.cache/winetricks|installeurs téléchargés par winetricks"
)

section_caches() {
  titre "6. Caches de ton dossier perso"
  info "Un cache = des fichiers recréables (miniatures, paquets déjà téléchargés...). Les supprimer est sans danger."
  # Une seule lecture du disque pour le total et les sous-dossiers : ~/.cache peut peser des centaines de Go.
  # Le total est sur la première ligne, puisqu'il est au moins aussi gros que chaque sous-dossier (-k2 départage les égalités).
  local t p mesures
  mesures=$(du -D -B1 -d1 -- "$HOME_REEL/.cache" 2>/dev/null | sort -t $'\t' -k1,1rn -k2,2)
  # shellcheck disable=SC2088
  info "~/.cache pèse $(humain "${mesures%%$'\t'*}"). Les 10 plus gros sous-dossiers :"
  while IFS=$'\t' read -r t p; do
    [[ -n "$p" ]] && ligne "$(humain "$t")" "$(court "$p")"
  done < <(sed 1d <<<"$mesures" | head -n 10)

  local e reste seuil chemin desc gpu_garde=0
  for e in "${CACHES_SURS[@]}"; do
    seuil=${e%%|*}; reste=${e#*|}; chemin=${reste%%|*}; desc=${reste#*|}
    [[ -d "$chemin" ]] || continue
    t=$(octets "$chemin")
    if (( t < seuil * 1048576 )); then                 # sous le seuil : on n'y touche pas
      (( seuil > 1 )) && gpu_garde=$(( gpu_garde + t ))
      continue
    fi
    compter "$t"
    info "$(humain "$t")  $(court "$chemin") — $desc"
    if demander "Vider $(court "$chemin") ?" sur; then
      if vider "$chemin"; then ok "Vidé"; else alerte "Certains éléments n'ont pas pu être supprimés (appli ouverte ?)"; fi
    fi
  done
  if (( gpu_garde >= 1048576 )); then
    ok "Caches de shaders GPU gardés ($(humain "$gpu_garde")) : ils évitent les saccades en jeu, et le pilote les plafonne lui-même (1 Gio pour Mesa)."
  fi
  local dir_uv=""
  existe uv && dir_uv=$(uv cache dir 2>/dev/null)
  if [[ -n "$dir_uv" && -d "$dir_uv" ]]; then
    astuce "uv (outil Python) garde ses paquets téléchargés dans $(court "$dir_uv") : 'uv cache prune' retire ceux qui ne servent plus, sans toucher à tes projets."
  fi
  astuce "Les autres dossiers de ~/.cache appartiennent à des applis précises : regarde le top 10 ci-dessus et supprime à la main ceux d'applis que tu n'utilises plus."
  if [[ -d "$HOME_REEL/.cache/huggingface" || -d "$HOME_REEL/.cache/llama.cpp" ]]; then
    astuce "Les modèles d'IA (~/.cache/huggingface, ~/.cache/llama.cpp) font souvent plusieurs Go à retélécharger : supprime-les depuis l'appli qui s'en sert."
  fi
}

# =============================================================================
# 7. Corbeilles (la tienne + celles des autres disques)
# =============================================================================
# Décode les chemins des fiches .trashinfo (« %20 » → espace, « %C3%A9 » → é...), un par ligne
# (un retour à la ligne dans un nom, « %0A », devient « ? » : il décalerait tous les chemins suivants).
# Sans python3, ils restent tels quels.
decoder_url() {
  if existe python3; then
    python3 -I -c 'import sys, urllib.parse
for l in sys.stdin: print(urllib.parse.unquote(l.rstrip("\n")).replace("\n", "?"))' 2>/dev/null
  else
    cat
  fi
}

# Ce que contient une corbeille, avant de proposer de la vider : les 8 plus gros éléments, avec la date de
# mise à la corbeille et l'emplacement d'origine (lus dans info/<nom>.trashinfo), et ce qui y est arrivé
# ces dernières 24 h.  Usage : apercu_corbeille <corbeille> <racine du disque, ou "" pour ta corbeille perso>
apercu_corbeille() {
  local c="$1" racine="$2" t f nom i l chemin quand q seuil n=0 n_rec=0 t_rec=0 k
  local -a elems=("$c"/files/* "$c"/files/.[!.]* "$c"/files/..?*) tailles=() dates=() chemins=() noms=() dec=()
  (( ${#elems[@]} )) || return 0
  seuil=$(date -d '1 day ago' +%Y%m%d%H%M%S 2>/dev/null)
  while IFS=$'\t' read -r -d '' t f; do
    nom=${f##*/}; i="$c/info/$nom.trashinfo"; chemin=""; quand=""
    # Fiche lue par bash lui-même : lancer sed pour chacune prenait 5 ms par élément (8 s pour 1 500)
    if [[ -f "$i" && -r "$i" ]]; then
      while IFS= read -r l || [[ -n "$l" ]]; do
        case "$l" in
          Path=*)         [[ -n "$chemin" ]] || chemin=${l#Path=} ;;
          DeletionDate=*) [[ -n "$quand" ]] || quand=${l#DeletionDate=} ;;
        esac
      done <"$i"
    fi
    n=$(( n + 1 ))
    q=${quand//[!0-9]/}                                   # 2026-11-28T04:28:46 → 20261128042846
    if [[ ${#q} -eq 14 && ${#seuil} -eq 14 ]] && (( 10#$q > 10#$seuil )); then
      n_rec=$(( n_rec + 1 )); t_rec=$(( t_rec + t ))
    fi
    (( n <= 8 )) || continue
    tailles+=("$t"); dates+=("$quand"); chemins+=("$chemin"); noms+=("$nom")
  done < <(printf '%s\0' "${elems[@]}" | du -s -0 -B1 --files0-from=- 2>/dev/null | sort -zrn)   # par stdin : des milliers d'éléments dépasseraient la longueur maximale d'une commande ; -0/-z : un nom peut contenir un retour à la ligne
  mapfile -t dec < <(printf '%s\n' "${chemins[@]}" | decoder_url)
  for k in "${!tailles[@]}"; do
    chemin=${dec[k]:-${chemins[k]}}
    if [[ -z "$chemin" ]]; then
      chemin="${noms[k]//$'\n'/?} (emplacement d'origine inconnu)"
    else
      [[ "$chemin" == /* || -z "$racine" ]] || chemin="$racine/$chemin"   # corbeille d'un disque : chemin relatif à sa racine
      chemin=$(court "$chemin")
    fi
    quand=${dates[k]:0:16}
    ligne "$(humain "${tailles[k]}")" "$chemin${quand:+  (le ${quand/T/ })}"
  done
  (( n > 8 )) && ligne "" "… et $(( n - 8 )) autre(s) élément(s)"
  if (( n_rec )); then
    alerte "$n_rec élément(s) ($(humain "$t_rec")) mis à la corbeille ces dernières 24 h : vérifie qu'il n'y a rien à récupérer avant de vider."
  fi
}

# Le dossier $1 répond-il ? Un disque USB en panne (ntfs-3g bloqué...) fige pour toujours tout programme qui
# le lit, y compris les tests [[ -d ]] de bash. On le sonde donc dans un processus à part, qu'on abandonne au
# bout de 5 s s'il est toujours bloqué (même « timeout » resterait coincé si ce processus ne peut pas être tué).
# 0 = répond (ou n'existe pas), 1 = ne répond pas.
repond() {
  local pid i
  stat -f -- "$1" >/dev/null 2>&1 &
  pid=$!
  disown "$pid" 2>/dev/null                 # pas de message « Processus arrêté » si on doit le tuer
  for (( i = 0; i < 250; i++ )); do          # 250 × 0,02 s = 5 s
    kill -0 "$pid" 2>/dev/null || return 0
    sleep 0.02
  done
  kill -KILL "$pid" 2>/dev/null
  return 1
}

section_corbeilles() {
  titre "7. Corbeilles"
  info "Supprimer un fichier depuis Dolphin ne libère rien : il part dans la corbeille."
  info "Chaque disque a sa propre corbeille (.Trash-<ton uid> ou .Trash/<ton uid>) à sa racine."
  info "Vider une corbeille est définitif : c'est toujours demandé, même en mode --auto."
  local uid m c t
  uid=$(id -u)
  local -a corb=()
  local -A racine=()      # corbeille → racine du disque (les fiches .trashinfo y sont relatives) ; vide pour la tienne
  # Une corbeille n'est retenue que si c'est un vrai dossier (pas un lien) : un lien piégé
  # (ex : sur une clé USB) pourrait sinon faire vider un tout autre dossier.
  c="$HOME_REEL/.local/share/Trash"
  if [[ -L "$c" ]]; then
    alerte "$(court "$c") est un lien symbolique : par prudence, cette corbeille n'est pas vidée (vide-la depuis Dolphin)."
  elif [[ -d "$c" ]]; then
    corb+=("$c"); racine["$c"]=""
  fi
  # Celles des disques doivent en plus t'appartenir.
  # /run/media/<toi> : disques montés depuis Dolphin. /run/media/system : SSD internes montés tout seuls
  # au démarrage par Bazzite (service ublue-os-media-automount : ext4/btrfs avec un nom, absents de fstab).
  local -A vus=()
  for m in /var/mnt/* /mnt/* /run/media/"${USER:-$(id -un)}"/* /run/media/system/*; do
    # /mnt est un lien vers /var/mnt sur Bazzite : sans ça, chaque disque serait sondé deux fois.
    # Seul le dossier PARENT est résolu : résoudre le disque lui-même le lirait, et bloquerait s'il est en panne.
    m="$(realpath -m -- "${m%/*}")/${m##*/}"
    [[ -n "${vus[$m]:-}" ]] && continue
    vus["$m"]=1
    if ! repond "$m"; then
      alerte "Le disque $m ne répond pas depuis 5 s (très occupé, ou en panne ?) : sa corbeille est ignorée pour cette fois."
      info "  S'il reste bloqué (Dolphin figé dessus...), enregistre ton travail, puis débranche-le et rebranche-le."
      continue
    fi
    c="$m/.Trash-$uid"
    if [[ -d "$c" && ! -L "$c" && -O "$c" ]]; then
      c=$(realpath -- "$c"); ajouter_unique corb "$c"; racine["$c"]=${c%/*}
    fi
    c="$m/.Trash/$uid"
    if [[ -d "$c" && ! -L "$c" && ! -L "$m/.Trash" && -O "$c" ]]; then
      c=$(realpath -- "$c"); ajouter_unique corb "$c"; racine["$c"]=${c%/*/*}
    fi
  done
  if (( ${#corb[@]} == 0 )); then ok "Aucune corbeille trouvée."; return; fi
  for c in "${corb[@]}"; do
    t=$(octets "$c")
    if (( t < 1048576 )); then ok "$(court "$c") : vide ou presque"; continue; fi
    compter "$t"
    autoriser_zone "$c"
    info "$(humain "$t")  $(court "$c") :"
    apercu_corbeille "$c" "${racine[$c]}"
    if demander "Vider cette corbeille ?"; then
      if vider_corbeille "$c"; then ok "Corbeille vidée"; else alerte "Corbeille partiellement vidée : ce qui reste (dossier protégé en écriture ?) peut toujours être restauré depuis Dolphin."; fi
    fi
  done
}

# =============================================================================
# 8. Steam
# =============================================================================
section_steam() {
  titre "8. Steam (shaders, préfixes Proton, téléchargements)"
  if (( ${#STEAM_BIBLIOS[@]} == 0 )); then info "Steam non trouvé : étape ignorée."; return; fi
  local b r f d id t
  info "Bibliothèques Steam trouvées :"
  for b in "${STEAM_BIBLIOS[@]}"; do info "  • $(court "$b")"; done
  info "Notions : chaque jeu a un numéro (appid). « shadercache » = shaders GPU précompilés pour ce jeu (recréables)."
  info "« compatdata » = le préfixe Proton du jeu, un faux disque C:\\ Windows qui peut contenir TES SAUVEGARDES."
  info "Jamais touchés par ce script : tes jeux (steamapps/common), userdata, la config Steam, les versions de Proton."

  local ouvert=0
  if steam_ouvert; then
    ouvert=1
    alerte "Steam est ouvert : aucune suppression Steam ne sera faite. Quitte Steam (menu Steam > Quitter) puis relance le script."
  fi

  # Les appids installés, toutes bibliothèques confondues (un fichier appmanifest_<appid>.acf par jeu/outil)
  local -A installes=()
  for b in "${STEAM_BIBLIOS[@]}"; do
    for f in "$b"/steamapps/appmanifest_*.acf; do
      id=${f##*appmanifest_}; id=${id%.acf}; installes["$id"]=1
    done
    autoriser_zone "$b/steamapps/shadercache"
    autoriser_zone "$b/steamapps/compatdata"
    autoriser_zone "$b/steamapps/downloading"
    autoriser_zone "$b/steamapps/temp"
  done
  for r in "${STEAM_RACINES[@]}"; do autoriser_zone "$r/appcache/httpcache"; done
  info "${#installes[@]} jeux/outils installés détectés."

  # Garde-fous : sans liste fiable des jeux installés, on ne devine pas ce qui est « orphelin »
  local detection=1
  if (( ${#installes[@]} == 0 )); then
    alerte "Aucun jeu installé détecté : par prudence, je ne cherche pas d'orphelins."
    detection=0
  fi
  if (( ${#STEAM_BLOQUEES[@]} )); then
    # Aucun test sur ces chemins (ni -e, ni mountpoint) : ils figeraient le script
    for b in "${STEAM_BLOQUEES[@]}"; do
      alerte "Bibliothèque Steam sur un disque qui ne répond pas depuis 5 s (très occupé, ou en panne ?) : $b"
      info "  Ignorée pour cette fois. S'il reste bloqué (Dolphin figé dessus...), enregistre ton travail, puis débranche-le et rebranche-le."
    done
    alerte "Par prudence, aucune recherche d'orphelins (shaders, préfixes Proton) tant qu'un disque de bibliothèque Steam ne répond pas."
    detection=0
  fi
  if (( ${#STEAM_MANQUANTES[@]} )); then
    local a src k n_jeux t_jeux
    local retirer="  Si elle ne doit pas revenir : retire-la dans Steam > Paramètres > Stockage (menu « ⋯ » de cette bibliothèque)."
    for b in "${STEAM_MANQUANTES[@]}"; do
      # On remonte au premier dossier existant : si c'est un point de montage, le disque est bien là
      a=$b; while [[ ! -e "$a" && "$a" == /*/* ]]; do a=$(dirname -- "$a"); done
      if [[ "$a" != "$b" ]] && disque_monte "$a"; then
        alerte "Bibliothèque Steam introuvable : $b"
        info "  Le disque $a est bien monté, mais ce dossier n'existe plus (supprimé ou déplacé)."
      elif ! mountpoint -q -- "$a" 2>/dev/null && src=$(source_fstab "$a"); then
        # Le dossier existe et /etc/fstab y prévoit un disque, mais aucun n'y est monté
        alerte "Bibliothèque Steam introuvable : $b"
        disque_branche "$src"
        case $? in
          0) info "  Le disque prévu sur $a ($src) est branché mais pas monté : monte-le (Dolphin, ou sudo mount $a) puis relance." ;;
          1) info "  Aucun disque n'est monté sur $a : celui prévu dans /etc/fstab ($src) n'est plus détecté (débranché, effacé ou reformaté ?)." ;;
          *) info "  Aucun disque n'est monté sur $a (prévu dans /etc/fstab : $src)." ;;
        esac
      else
        alerte "Bibliothèque Steam introuvable (disque non monté, ou dossier supprimé ?) : $b"
      fi
      # Les jeux que Steam croit encore installés là-bas (bloc "apps" de libraryfolders.vdf)
      n_jeux=0; t_jeux=0
      for k in "${!STEAM_APPS_VDF[@]}"; do
        [[ "${k%$'\t'*}" == "$b" ]] || continue
        n_jeux=$(( n_jeux + 1 )); t_jeux=$(( t_jeux + ${STEAM_APPS_VDF[$k]:-0} ))
      done
      if (( n_jeux )); then
        info "  Steam pense qu'il s'y trouve encore $n_jeux jeu(x), $(humain "$t_jeux") au total :"
        for k in "${!STEAM_APPS_VDF[@]}"; do
          [[ "${k%$'\t'*}" == "$b" ]] || continue
          ligne "$(humain "${STEAM_APPS_VDF[$k]:-0}")" "appid ${k##*$'\t'} → https://steamdb.info/app/${k##*$'\t'}/"
        done
      fi
      info "$retirer"
    done
    alerte "Par prudence, aucune recherche d'orphelins (shaders, préfixes Proton) tant qu'une bibliothèque déclarée dans Steam est introuvable."
    detection=0
  fi

  local -a sc_orph=() cd_orph=()
  local -A taille=() sauv=()
  local sc_total=0 sc_tout=0 cd_total=0 u
  local -a ds=()

  for b in "${STEAM_BIBLIOS[@]}"; do
    sc_tout=$(( sc_tout + $(octets "$b/steamapps/shadercache") ))
    (( detection )) || continue
    for d in "$b"/steamapps/shadercache/*/; do
      d=${d%/}; id=${d##*/}
      [[ "$id" =~ ^[0-9]+$ ]] || continue
      [[ -n "${installes[$id]:-}" ]] && continue
      jeu_non_steam "$id" && continue
      sc_orph+=("$d"); t=$(octets "$d"); taille["$d"]=$t; sc_total=$(( sc_total + t ))
    done
    for d in "$b"/steamapps/compatdata/*/; do
      d=${d%/}; id=${d##*/}
      [[ "$id" =~ ^[0-9]+$ ]] || continue
      if (( 10#$id == 0 )) || jeu_non_steam "$id"; then continue; fi
      [[ -n "${installes[$id]:-}" ]] && continue
      if contient_steam "$d"; then      # le garde-fou de supprimer() refuserait : on ne demande donc rien
        info "Gardé : préfixe de l'appid $id (jeu désinstallé, mais il contient d'autres jeux Steam ou des versions de Proton : à trier à la main)."
        continue
      fi
      cd_orph+=("$d"); t=$(octets "$d"); taille["$d"]=$t; cd_total=$(( cd_total + t ))
      # Dans les préfixes récents, « My Documents » et « Application Data » ne sont que des LIENS
      # vers Documents et AppData/Roaming, et du ne suit pas les liens : on mesure les vrais dossiers.
      u="$d/pfx/drive_c/users/steamuser"
      ds=("$u/Documents" "$u/Saved Games" "$u/AppData")
      [[ -L "$u/My Documents" ]] || ds+=("$u/My Documents")            # anciens préfixes : vrai dossier
      [[ -L "$u/Application Data" ]] || ds+=("$u/Application Data")
      sauv["$d"]=$(octets "${ds[@]}")
    done
  done

  # --- Caches de shaders de jeux désinstallés : sans risque
  info "Caches de shaders, tous jeux confondus : $(humain "$sc_tout") (normal : ça évite les saccades en jeu)."
  if (( detection )); then
    if (( ${#sc_orph[@]} )); then
      compter "$sc_total"
      info "Dont jeux DÉSINSTALLÉS : ${#sc_orph[@]} dossier(s), $(humain "$sc_total") — suppression sans risque."
      if (( ! ouvert )) && demander "Supprimer ces caches de shaders orphelins ?" sur; then
        local err=0
        for d in "${sc_orph[@]}"; do supprimer "$d" || err=1; done
        if (( err )); then alerte "Certains caches de shaders n'ont pas été supprimés (voir ci-dessus)"; else ok "Caches de shaders orphelins supprimés"; fi
      fi
    else
      ok "Aucun cache de shaders orphelin."
    fi

    # --- Préfixes Proton de jeux désinstallés : attention aux sauvegardes
    if (( ${#cd_orph[@]} )); then
      compter "$cd_total"
      info "Préfixes Proton de jeux DÉSINSTALLÉS : ${#cd_orph[@]} dossier(s), $(humain "$cd_total") :"
      for d in "${cd_orph[@]}"; do
        ligne "$(humain "${taille[$d]}")" "appid ${d##*/} — modifié le $(date_modif "$d") — sauvegardes probables : $(humain "${sauv[$d]}")"
        ligne "" "→ quel jeu ? https://steamdb.info/app/${d##*/}/"
      done
      alerte "Un préfixe peut contenir des sauvegardes NON synchronisées par Steam Cloud. Si tu comptes réinstaller le jeu, garde-le."
      if (( ! ouvert )) && demander "Passer en revue ces préfixes un par un ?"; then
        # Toujours demandé, même en --auto : même quelques Ko peuvent être une sauvegarde
        for d in "${cd_orph[@]}"; do
          if demander "Supprimer le préfixe de l'appid ${d##*/} ($(humain "${taille[$d]}"), dont sauvegardes probables : $(humain "${sauv[$d]}")) ?"; then
            supprimer "$d" && ok "Supprimé : appid ${d##*/}"
          fi
        done
      fi
    else
      ok "Aucun préfixe Proton orphelin."
    fi
  fi

  # --- Téléchargements interrompus et cache HTTP
  local -a temporaires=()
  local tmp_total=0
  for b in "${STEAM_BIBLIOS[@]}"; do
    for d in "$b/steamapps/downloading" "$b/steamapps/temp"; do
      [[ -d "$d" ]] || continue
      t=$(octets "$d"); (( t > 1048576 )) || continue
      temporaires+=("$d"); tmp_total=$(( tmp_total + t ))
    done
  done
  for r in "${STEAM_RACINES[@]}"; do
    d="$r/appcache/httpcache"
    [[ -d "$d" ]] || continue
    t=$(octets "$d"); (( t > 1048576 )) || continue
    temporaires+=("$d"); tmp_total=$(( tmp_total + t ))
  done
  if (( ${#temporaires[@]} )); then
    compter "$tmp_total"
    info "Téléchargements interrompus / cache web de Steam : $(humain "$tmp_total")"
    for d in "${temporaires[@]}"; do info "  • $(court "$d")"; done
    if (( ! ouvert )) && demander "Vider ces dossiers (un téléchargement en pause repartira de zéro) ?"; then
      local err=0
      for d in "${temporaires[@]}"; do vider "$d" || err=1; done
      if (( err )); then alerte "Certains dossiers temporaires Steam n'ont pas pu être vidés entièrement"; else ok "Dossiers temporaires Steam vidés"; fi
    fi
  fi

  # --- Versions de Proton : on liste seulement, la désinstallation se fait proprement ailleurs
  local -a protons=()
  for b in "${STEAM_BIBLIOS[@]}"; do for d in "$b"/steamapps/common/Proton*/; do protons+=("${d%/}"); done; done
  for r in "${STEAM_RACINES[@]}"; do for d in "$r"/compatibilitytools.d/*/; do protons+=("${d%/}"); done; done
  if (( ${#protons[@]} )); then
    info "Versions de Proton installées :"
    for d in "${protons[@]}"; do ligne "$(humain "$(octets "$d")")" "${d##*/}"; done
    astuce "Proton officiels : Bibliothèque Steam > filtre « Outils » > clic droit > Désinstaller."
    astuce "GE-Proton & co : ProtonUp-Qt (Flatpak net.davidotek.pupgui2) ou ProtonPlus (com.vysp3r.ProtonPlus), tous deux open source, montrent quels jeux utilisent chaque version."
  fi
}

# =============================================================================
# 9. À vérifier toi-même (rien n'est supprimé ici)
# =============================================================================
# Les plus gros sous-dossiers d'un dossier (≥ 100 Mio), pour le rapport.
# Usage : top_dossiers <dossier> <combien> [noms à ignorer...]
top_dossiers() {
  local dir="$1" n="$2" p b ignore t
  shift 2
  local -a cand=()
  for p in "$dir"/*/; do
    p=${p%/}; b=${p##*/}
    for ignore in "$@"; do [[ "$b" == "$ignore" ]] && continue 2; done
    cand+=("$p")
  done
  (( ${#cand[@]} )) || return 0
  du -s -B1 -- "${cand[@]}" 2>/dev/null | sort -rn | head -n "$n" | while IFS=$'\t' read -r t p; do
    (( t >= 104857600 )) || continue
    ligne "$(humain "$t")" "$(court "$p")"
  done
}

section_divers() {
  titre "9. À vérifier toi-même (rapport seulement, rien n'est supprimé)"
  local dl t n

  # Dossier Téléchargements (son nom dépend de la langue : xdg-user-dir le donne)
  dl=$(xdg-user-dir DOWNLOAD 2>/dev/null)
  [[ -d "$dl" && "$dl" != "$HOME_REEL" && "$dl" != "$HOME" ]] || dl="$HOME_REEL/Téléchargements"
  [[ -d "$dl" ]] || dl="$HOME_REEL/Downloads"
  if [[ -d "$dl" ]]; then
    dl=$(realpath -- "$dl")      # xdg-user-dir répond /home/... alors que le vrai chemin est /var/home/...
    t=$(octets "$dl")
    n=$(find "$dl" -type f -mtime +90 2>/dev/null | wc -l)
    info "$(court "$dl") : $(humain "$t"), dont $n fichier(s) de plus de 90 jours (vieux installeurs, ISO, archives...)."
  fi

  # Waydroid (Android) : image de plusieurs centaines de Mo si jamais initialisé
  if [[ -d /var/lib/waydroid ]]; then
    t=$(octets /var/lib/waydroid)
    (( t > 104857600 )) && info "Waydroid (Android) occupe au moins $(humain "$t") dans /var/lib/waydroid : utile seulement si tu t'en sers."
  fi

  # Gros fichiers (> 1 Go) hors Steam et conteneurs : souvent des ISO ou vidéos oubliées
  info "Fichiers de plus de 1 Go dans ton dossier perso (hors Steam, conteneurs, corbeille et ~/.cache) :"
  local trouves b
  # ~/.cache est exclu : la section 6 le mesure déjà, et ses gros fichiers ont des noms illisibles (blobs de modèles d'IA...)
  local -a exclus=(-path "$HOME_REEL/.local/share/Steam" -o -path "$HOME_REEL/.local/share/containers"
                   -o -path "$HOME_REEL/.var/app/com.valvesoftware.Steam" -o -path "$HOME_REEL/.local/share/Trash"
                   -o -path "$HOME_REEL/.cache")
  for b in "${STEAM_BIBLIOS[@]}"; do [[ "$b" == "$HOME_REEL"/* ]] && exclus+=(-o -path "$b"); done   # autres bibliothèques Steam dans ton dossier perso
  trouves=$(find "$HOME_REEL" -xdev \( "${exclus[@]}" \) -prune \
      -o -type f -size +1G -printf '%s\t%p\n' 2>/dev/null | sort -rn | head -n 15)
  if [[ -n "$trouves" ]]; then
    while IFS=$'\t' read -r t n; do ligne "$(humain "$t")" "$(court "$n")"; done <<<"$trouves"
  else
    ok "Aucun."
  fi

  # Données d'applis volumineuses : c'est là que se cachent les préfixes Wine de Heroic, Lutris, Bottles, les émulateurs...
  local a_var a_share
  a_var=$(top_dossiers "$HOME_REEL/.var/app" 8 com.valvesoftware.Steam)
  a_share=$(top_dossiers "$HOME_REEL/.local/share" 8 Steam Trash containers flatpak)
  if [[ -n "$a_var$a_share" ]]; then
    info "Données d'applis volumineuses (≥ 100 Mio ; préfixes Wine de Heroic/Lutris/Bottles, émulateurs...) :"
    [[ -n "$a_var" ]] && { info "  dans ~/.var/app (applis Flatpak) :"; printf '%s\n' "$a_var"; }
    [[ -n "$a_share" ]] && { info "  dans ~/.local/share :"; printf '%s\n' "$a_share"; }
    info "À supprimer depuis l'appli concernée (désinstaller le jeu / le préfixe), pas à la main."
  fi

  astuce "Pour explorer visuellement où part la place : Filelight (KDE, Flatpak org.kde.filelight) ou, en terminal, gdu (brew install gdu, puis : gdu ~)."
}

# =============================================================================
# Programme principal
# =============================================================================
# Valeur d'un champ de /etc/os-release (guillemets retirés)
os_release() { sed -n "s/^$1=\"\{0,1\}\([^\"]*\)\"\{0,1\}\$/\1/p" /etc/os-release 2>/dev/null | head -n1; }

# Ce que le mode choisi va faire, sous le titre
annoncer_mode() {
  case "$MODE" in
    analyse)
      info "Mode ANALYSE : rien ne sera supprimé. Relance avec --nettoyer (ou --auto) pour agir." ;;
    nettoyer)
      info "Mode NETTOYAGE : chaque action te sera demandée. Entrée seule = NON."
      info "Le mot de passe (sudo) sera demandé pour les étapes système."
      info "Ferme tes jeux et tes applis avant de continuer." ;;
    auto)
      info "Mode AUTO : les nettoyages sans risque (caches, runtimes inutiles, logs...) sont faits sans question."
      info "Tout ce qui peut contenir tes données (sauvegardes, corbeille, mises à jour...) reste soumis à ta confirmation."
      info "Le mot de passe (sudo) sera demandé pour les étapes système."
      info "Ferme tes jeux et tes applis avant de continuer." ;;
  esac
}

# Ctrl+C arrête tout. Sans ce piège, bash passe à l'étape suivante quand la commande interrompue finit d'elle-même
# (ujust et brew rendent 130) au lieu d'être tuée par le signal.
interrompre() {
  printf '\n'
  alerte "Interrompu (Ctrl+C) : le script s'arrête ici."
  if [[ "$(etat_service uupd-manual.service)$(etat_service uupd.service)" == *activating* ]]; then
    info "La mise à jour du système, elle, continue toute seule en arrière-plan."
  fi
  journaliser "INTERROMPU (Ctrl+C)"
  [[ -n "$LOG" && -s "$LOG" ]] && info "Ce qui a été fait avant : $(court "$LOG")"
  exit 130
}

principal() {
  trap interrompre INT
  local _os _ver _p _m _apres _gain _e
  local -a MONTAGES=()
  decouvrir_steam

  titre "Nettoyage Bazzite $VERSION_SCRIPT — mode ${MODE^^}"
  if grep -qi bazzite /etc/os-release 2>/dev/null; then
    _os=$(os_release PRETTY_NAME); _ver=$(os_release VERSION)
    [[ "$_os" != *[0-9]* && -n "$_ver" ]] && _os="$_os $_ver"     # Bazzite : PRETTY_NAME ne donne pas la version
    info "Système : $_os"
  else
    alerte "Ce système ne semble pas être Bazzite : les étapes absentes seront simplement ignorées."
  fi
  annoncer_mode

  # Disques concernés et espace libre au départ
  info "Espace disque :"
  for _p in "$HOME_REEL" "${STEAM_BIBLIOS[@]}"; do
    _m=$(montage "$_p"); [[ -n "$_m" ]] || continue
    ajouter_unique MONTAGES "$_m"
  done
  for _m in "${MONTAGES[@]}"; do
    LIBRE_AVANT["$_m"]=$(libre "$_m")
    df -h --output=target,size,used,avail,pcent -- "$_m" 2>/dev/null | tail -n1 | sed 's/^/    /'
  done

  section_maj
  section_systeme
  section_flatpak
  section_conteneurs
  section_brew
  section_journaux
  section_caches
  section_corbeilles
  section_steam
  section_divers

  titre "Bilan"
  if [[ "$MODE" == "analyse" ]]; then
    info "Espace récupérable mesuré (caches, orphelins, corbeilles, core dumps, temporaires Steam) : $(humain "$POTENTIEL")"
    info "+ ce que libéreront Flatpak, Podman, Homebrew et les journaux (impossible à mesurer d'avance)."
    astuce "Relance avec --nettoyer (ou --auto) pour agir."
  else
    for _m in "${MONTAGES[@]}"; do
      _apres=$(libre "$_m")
      _gain=$(( ${_apres:-0} - ${LIBRE_AVANT[$_m]:-0} ))
      (( _gain < 0 )) && _gain=0
      ok "$_m : $(humain "$_gain") libérés (libre maintenant : $(humain "${_apres:-0}"))"
    done
    if (( MAJ_LANCEE )); then
      info "La mise à jour (étape 0) a téléchargé un nouveau système et de nouvelles versions d'applis : elles prennent de la place,"
      info "donc le gain affiché ci-dessus est plus petit que ce que le nettoyage a réellement libéré (il peut même afficher 0)."
    fi
    if (( ${#ECHECS[@]} )); then
      alerte "${#ECHECS[@]} étape(s) n'ont pas abouti :"
      for _e in "${ECHECS[@]:0:10}"; do info "  • $_e"; done
      (( ${#ECHECS[@]} > 10 )) && info "  … et $(( ${#ECHECS[@]} - 10 )) autre(s), voir le journal."
    fi
    [[ -n "$LOG" && -s "$LOG" ]] && info "Journal de cette séance (actions acceptées, suppressions, échecs) : $(court "$LOG")"
    astuce "Sur btrfs (le système de fichiers de Bazzite), l'espace libéré peut mettre quelques secondes à apparaître."
  fi
  (( ${#ECHECS[@]} == 0 )) || return 2
}

# Lancé normalement : on y va. Chargé par un autre script (source nettoyage-bazzite.sh --nettoyer) :
# les fonctions sont définies et rien ne démarre avant qu'il appelle « principal ».
if [[ "${BASH_SOURCE[0]:-$0}" == "$0" ]]; then principal; fi
