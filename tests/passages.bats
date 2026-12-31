#!/usr/bin/env bats
# shellcheck disable=SC2016   # les $ entre apostrophes sont lus dans le bac, pas ici
# Le script entier, dans chaque mode : ce qui disparaît est comparé à une liste exacte.
load bac-a-sable

SUR="core/core.jeu.zst
home/.cache/pip/b
home/.cache/thumbnails/x/a.png
home/.local/share/Steam/steamapps/shadercache/200/s
home/.var/app/org.app.Installee/cache/a"

TOUT="core/core.jeu.zst
home/.cache/pip/b
home/.cache/thumbnails/x/a.png
home/.local/share/Steam/appcache/httpcache/h
home/.local/share/Steam/steamapps/compatdata/200/pfx/drive_c/users/steamuser/Documents/save
home/.local/share/Steam/steamapps/downloading/200/part
home/.local/share/Steam/steamapps/shadercache/200/s
home/.local/share/Trash/files/film.mkv
home/.local/share/Trash/info/film.mkv.trashinfo
home/.var/app/org.app.Installee/cache/a
home/.var/app/org.vieille.Appli/data/sauvegarde
mnt/disque/.Trash-1000/files/vieux.iso
mnt/disque/.Trash-1000/info/vieux.iso.trashinfo"

@test "analyse : ne supprime rien et ne lance aucune commande qui agit" {
  run bac oui -- 'bash $S'
  egal "$status" 0; contient "mode ANALYSE"; contient "Bilan"; egal "$(disparus)" ""
  run grep -E '^(sudo|ujust)|uninstall|prune -|repair|volume rm|cleanup -bm|--vacuum' "$R/home/appels.log"
  egal "$output" ""
}

@test "--nettoyer, Entrée partout : ne supprime rien" {
  run bac entree -- 'bash $S --nettoyer'
  egal "$status" 0; egal "$(disparus)" ""
}

@test "--auto sans réponse : seulement ce qui est sans risque" {
  run bac rien -- 'bash $S --auto'
  egal "$status" 0; egal "$(disparus)" "$SUR"
  run grep -E '^ujust|repair|volume rm|^brew autoremove$' "$R/home/appels.log"; egal "$output" ""
}

@test "--nettoyer, oui à tout : la liste prévue et rien d'autre" {
  run bac oui -- 'bash $S --nettoyer; r=$?; cat /etc/systemd/journald.conf.d/50-limite-taille.conf; exit $r'
  egal "$status" 0; egal "$(disparus)" "$TOUT"; contient "Journal de cette séance"
  contient "Limite de 500 Mo appliquée"; contient $'[Journal]\nSystemMaxUse=500M'
}

@test "Steam ouvert : rien de Steam n'est supprimé" {
  run bac oui -- 'cp /usr/bin/sleep /tmp/steam; /tmp/steam 50 & bash $S --nettoyer; r=$?; kill %1; exit $r'
  egal "$status" 0; contient "Steam est ouvert"; egal "$(disparus | grep Steam || true)" ""
}

@test "outils absents : leurs étapes sont ignorées" {
  run bac oui -- 'mkdir /tmp/f; for c in /usr/bin/*; do case "${c##*/}" in rpm-ostree|flatpak|podman|brew|ujust|journalctl|distrobox|docker|uv) ;; *) ln -s "$c" /tmp/f/ ;; esac; done
    rm /tmp/f/sudo; ln -s /faux/sudo /tmp/f/sudo; PATH=/tmp/f bash $S --nettoyer'
  egal "$status" 0
  for o in rpm-ostree flatpak podman brew ujust; do contient "$o absent : étape ignorée."; done
}

@test "options : aide, option inconnue, deux options" {
  run bac rien -- 'bash $S --aide'; egal "$status" 0; contient "Usage :"
  run bac rien -- 'bash $S --bidon'; egal "$status" 1; contient "Option inconnue : --bidon"
  run bac rien -- 'bash $S --auto --nettoyer'; egal "$status" 1; contient "Une seule option"
}

@test "chargé par un autre script : rien ne démarre" {
  run bac oui -- 'source $S --nettoyer; declare -F principal demander annoncer_mode info'
  egal "$status" 0; egal "$output" $'principal\ndemander\nannoncer_mode\ninfo'; egal "$(disparus)" ""
}

@test "version : la même dans l'en-tête, VERSION_SCRIPT et le README" {
  v=$(sed -n 's/^VERSION_SCRIPT="\(.*\)"$/\1/p' "$PROJET/nettoyage-bazzite.sh")
  [[ -n "$v" ]]
  d=$(sed -n "s/^#  Version $v — //p" "$PROJET/nettoyage-bazzite.sh"); [[ -n "$d" ]]
  grep -qF "| **$v** | $d |" "$PROJET/README.md"
}

@test "échecs : rappelés au bilan, inscrits au journal, code de sortie 2" {
  run bac oui ECHEC=1 -- 'bash $S --nettoyer; r=$?; cat "$HOME"/.local/state/nettoyage-bazzite/*.log; exit $r'
  egal "$status" 2; contient "étape(s) n'ont pas abouti :"
  contient "  • sudo rpm-ostree cleanup -bm (code 1)"; contient "ÉCHEC : podman volume rm mesdonnees (code 1)"
}

@test "mise à jour : réussie, échouée ou jamais démarrée" {
  run bac oui -- 'source $S --nettoyer; section_maj; echo "échecs : $(grep -c ÉCHEC "$LOG"; rm "$LOG")"'
  contient "Mises à jour terminées"; contient "échecs : 0"
  run bac oui ETAT=failed -- 'source $S --nettoyer; section_maj; echo "échecs : $(grep -c ÉCHEC "$LOG"; rm "$LOG")"'
  sans "Mises à jour terminées"; contient "La mise à jour a échoué"; contient "échecs : 1"
  run bac oui MAJ_TRACE=0 -- 'source $S --nettoyer; section_maj; echo "échecs : $(grep -c ÉCHEC "$LOG"; rm "$LOG")"'
  sans "Mises à jour terminées"; contient "ne semble pas avoir démarré"; contient "échecs : 1"
}

@test "podman system df en échec : dit clairement, et l'étape continue" {
  run bac rien PODMAN_DF_ECHEC=1 -- 'bash $S'
  egal "$status" 0; contient "Podman n'arrive pas à mesurer"; contient "Error: permission denied"; contient "docker.io/library/vieille:1"
}

@test "appli Flatpak déplacée par un lien : son cache est laissé de côté, sans fausse alerte" {
  gros "$R/home/ailleurs/org.app.Deplacee/cache/a"; ln -s /var/home/testeur/ailleurs/org.app.Deplacee "$R/home/.var/app/org.app.Deplacee"
  run bac oui -- 'bash $S --nettoyer'
  egal "$status" 0; contient "a été déplacé (lien symbolique) : org.app.Deplacee"; sans "Refusé"; contient "Caches Flatpak vidés"
  [[ -f "$R/home/ailleurs/org.app.Deplacee/cache/a" ]]
}

@test "~/.cache : total et sous-dossiers mesurés en une seule lecture" {
  printf '#!/bin/bash\n[[ "${@: -1}" == */.cache || "$*" == */.cache/appli* ]] && echo "du $*" >>"$HOME/appels.log"\nexec /usr/bin/du "$@"\n' >"$R/faux/du"; chmod 755 "$R/faux/du"
  run bac rien -- 'source $S; section_caches; grep -c "^du" "$HOME/appels.log"'
  # tailles à 0,1 près : selon le système de fichiers, un dossier compte pour 0 ou 4 Kio
  [[ "$output" =~ /.cache\ pèse\ 4\.[56]Mo ]]; [[ "$output" =~ 1\.[56]Mo\ +\~/.cache/appli ]]; egal "${lines[-1]}" 1
}

@test "journaux : taille annoncée en français ; erreurs d'option sur la sortie d'erreur" {
  run bac rien -- 'source $S; section_journaux'
  contient "Les journaux occupent 504.3M."; sans "Archived"
  run bac rien -- 'bash $S --bidon 2>/dev/null'
  egal "$status" 1; egal "$output" ""
}

@test "Ctrl+C pendant la mise à jour : tout s'arrête là, code de sortie 130" {
  factice ujust 'trap "exit 130" INT; kill -INT 0; sleep 5'      # comme le vrai : il finit de lui-même au lieu d'être tué par le signal
  # setsid : le signal touche le script et ses commandes, comme au clavier ; env : un test lancé en fond ignorerait Ctrl+C
  run bac oui ETAT=activating -- 'setsid -w env --default-signal=INT bash $S --nettoyer; r=$?; cat "$HOME"/.local/state/nettoyage-bazzite/*.log; exit $r'
  egal "$status" 130; contient "Interrompu (Ctrl+C)"; contient "continue toute seule"; contient "INTERROMPU"; egal "$(disparus)" ""
}

@test "cache de shaders Mesa simplement plein : gardé ; bien au-dessus de son plafond : vidé" {
  gros "$R/home/.cache/mesa_shader_cache/00/s"
  printf '#!/bin/bash\n[[ "${@: -1}" == */mesa_shader_cache ]] && { printf "%%s\\tx\\n" "$TAILLE"; exit; }\nexec /usr/bin/du "$@"\n' >"$R/faux/du"; chmod 755 "$R/faux/du"
  run bac rien TAILLE=1075838976 -- 'bash $S --auto'      # 1 Gio de shaders, et 2 Mio d'index que Mesa ne compte pas
  contient "Caches de shaders GPU gardés"; [[ -f "$R/home/.cache/mesa_shader_cache/00/s" ]]
  run bac rien TAILLE=1700000000 -- 'bash $S --auto'; [[ ! -e "$R/home/.cache/mesa_shader_cache/00/s" ]]
}
