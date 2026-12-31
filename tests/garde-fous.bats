#!/usr/bin/env bats
# shellcheck disable=SC2016   # les $ entre apostrophes sont lus dans le bac, pas ici
# Les fonctions qui suppriment, appelées une par une.
load bac-a-sable

@test "supprimer : refuse les chemins dangereux et tout ce qui est hors zone" {
  run bac rien -- 'source $S --nettoyer
    for c in / "$HOME" "$HOME/.cache/.." "$HOME/.cache/." "$HOME/Documents" "$HOME/.cache/../Documents/precieux" \
             "$HOME/.cache/go-build/these.odt" /etc/passwd; do
      supprimer "$c" && echo "ACCEPTÉ : $c"; done; true'
  egal "$status" 0; sans ACCEPTÉ; egal "$(disparus)" ""
}

@test "supprimer : jeux, userdata, config Steam et versions de Proton refusés même si leur zone est ouverte" {
  run bac rien -- 'source $S --nettoyer; s="$HOME/.local/share/Steam"; autoriser_zone "$s"
    for c in steamapps/common steamapps/common/JeuInstalle steamapps/compatdata userdata userdata/1 config compatibilitytools.d/GE-Proton; do
      supprimer "$s/$c" && echo "ACCEPTÉ : $c"; done; true'
  egal "$status" 0; sans ACCEPTÉ; egal "$(disparus)" ""
}

@test "supprimer : efface dans une zone prévue et l'inscrit au journal" {
  run bac rien -- 'source $S --nettoyer; supprimer "$HOME/.cache/pip" && cat "$LOG"'
  egal "$status" 0; contient "SUPPRIMÉ : /var/home/testeur/.cache/pip"; egal "$(disparus)" "home/.cache/pip/b"
}

@test "lien symbolique : supprimer retire le lien, vider n'y touche pas, la cible reste" {
  run bac rien -- 'source $S --nettoyer; vider "$HOME/.cache/go-build" && echo VIDÉ; echo "échecs : ${#ECHECS[@]}"; supprimer "$HOME/.cache/go-build"'
  egal "$status" 0; sans VIDÉ; contient "échecs : 1"; egal "$(disparus)" "home/.cache/go-build"
}

@test "Steam ouvert pendant une question : la suppression est refusée" {
  run bac rien -- 'source $S --nettoyer; autoriser_zone "$HOME/.local/share/Steam/steamapps/compatdata"
    cp /usr/bin/sleep /tmp/steam; /tmp/steam 20 & sleep 0.3
    supprimer "$HOME/.local/share/Steam/steamapps/compatdata/200"; r=$?; kill %1; exit $r'
  egal "$status" 1; contient "Steam vient d'être ouvert"; egal "$(disparus)" ""
}

@test "préfixe Proton : supprimable avec un steamapps sans jeu, gardé avec un jeu" {
  run bac rien -- 'source $S --nettoyer; c="$HOME/.local/share/Steam/steamapps/compatdata"; autoriser_zone "$c"
    v="$c/200/pfx/drive_c/Program Files (x86)/Steam/steamapps"; mkdir -p "$v"; echo x >"$v/libraryfolders.vdf"
    supprimer "$c/200" || echo "REFUSÉ À TORT"; supprimer "$c/400" && echo "ACCEPTÉ À TORT"; true'
  egal "$status" 0; sans "À TORT"
  egal "$(disparus)" "home/.local/share/Steam/steamapps/compatdata/200/pfx/drive_c/users/steamuser/Documents/save"
}

@test "humain : octets lisibles" {
  run bac rien -- 'source $S; humain 0; humain 512; humain 1048576; humain 1610612736; humain abc'
  egal "$output" $'0 o\n512 o\n1.0Mo\n1.5Go\n0 o'
}

@test "préfixe Proton : un jeu dans « SteamApps » (avec des majuscules) est reconnu" {
  mv "$R/home/.local/share/Steam/steamapps/compatdata/400/pfx/drive_c/Program Files (x86)/Steam/"{steamapps,SteamApps}
  run bac oui -- 'bash $S --nettoyer'
  egal "$status" 0; contient "Gardé : préfixe de l'appid 400"
  [[ -f "$R/home/.local/share/Steam/steamapps/compatdata/400/pfx/drive_c/Program Files (x86)/Steam/SteamApps/common/JeuWin/j.exe" ]]
}

@test "raccourci non-Steam : reconnu aussi avec un numéro de 64 bits, ses sauvegardes restent" {
  for d in compatdata shadercache; do
    gros "$R/home/.local/share/Steam/steamapps/$d/13835058055282163712/pfx/drive_c/users/steamuser/Documents/save"
  done
  run bac oui -- 'bash $S --nettoyer'
  egal "$status" 0
  [[ -d "$R/home/.local/share/Steam/steamapps/compatdata/13835058055282163712" ]]
  [[ -d "$R/home/.local/share/Steam/steamapps/shadercache/13835058055282163712" ]]
  [[ ! -e "$R/home/.local/share/Steam/steamapps/compatdata/200" ]]      # un vrai orphelin part toujours
}

@test "corbeille : la fiche d'un élément impossible à supprimer est gardée, les autres partent" {
  t="$R/home/.local/share/Trash"; gros "$t/files/verrou/dedans.bin"; chmod 555 "$t/files/verrou"
  printf '[Trash Info]\nPath=/x/verrou\n' >"$t/info/verrou.trashinfo"; printf '[Trash Info]\nPath=/x/.cache\n' >"$t/info/.cache.trashinfo"
  run bac oui -- 'bash $S --nettoyer'
  contient "Corbeille partiellement vidée"
  [[ -f "$t/files/verrou/dedans.bin" && -f "$t/info/verrou.trashinfo" ]]
  [[ ! -e "$t/files/film.mkv" && ! -e "$t/info/film.mkv.trashinfo" && ! -e "$t/info/.cache.trashinfo" ]]
}

@test "jeu Steam au fond d'une bouteille de Bottles : gardé ; un steamapps sans jeu, à la même profondeur, ne bloque rien" {
  b="$R/home/.var/app/com.usebottles.bottles/data/bottles/bottles/Jeux/drive_c/Program Files (x86)/Steam/steamapps/common/JeuWin/j.exe"; gros "$b"
  v="$R/home/.var/app/org.autre.Wine/data/prefixes/x/un/drive_c/Program Files (x86)/Steam/steamapps"; mkdir -p "$v"; echo x >"$v/libraryfolders.vdf"
  run bac oui -- 'bash $S --nettoyer'
  egal "$status" 0; contient "Gardé : ~/.var/app/com.usebottles.bottles"
  [[ -f "$b" && ! -e "$R/home/.var/app/org.autre.Wine" ]]
}

@test "zone au chemin illisible (realpath en échec) : n'autorise rien de plus" {
  run bac rien -- 'source $S --nettoyer; realpath() { return 1; }; autoriser_zone /x; unset -f realpath
    supprimer "$HOME/Documents/precieux" && echo ACCEPTÉ; supprimer "$HOME/.cache/pip" && echo "zone connue : toujours permise"'
  egal "$status" 0; sans ACCEPTÉ; contient "toujours permise"; egal "$(disparus)" "home/.cache/pip/b"
}

@test "appli Flatpak renommée par une mise à jour, ou abîmée : ses données restent ; une vraie désinstallée part" {
  a="$R/home/.local/share/flatpak/app"; mkdir -p "$a/org.app.Installee/x86_64/stable/active" "$a/org.app.Abimee"
  printf 'previous-ids\0\0\0\0org.app.Ancienne\0\021\0as' >"$a/org.app.Installee/x86_64/stable/active/deploy"      # extrait d'un vrai fichier
  for i in Ancienne Ancien Abimee; do gros "$R/home/.var/app/org.app.$i/data/sauvegarde"; done
  run bac oui -- 'bash $S --nettoyer'
  egal "$status" 0; contient "Gardé : ~/.var/app/org.app.Abimee (appli installée mais abîmée"
  contient "Gardé : ~/.var/app/org.app.Ancienne (une mise à jour a renommé cette appli en org.app.Installee"
  [[ -f "$R/home/.var/app/org.app.Ancienne/data/sauvegarde" && -f "$R/home/.var/app/org.app.Abimee/data/sauvegarde" ]]
  [[ ! -e "$R/home/.var/app/org.app.Ancien" && ! -e "$R/home/.var/app/org.vieille.Appli" ]]      # « Ancien » : un nom seulement ressemblant
}

@test "un json.py ou un urllib.py dans le dossier courant n'est pas exécuté" {
  mkdir "$R/home/clic"; for m in json urllib; do echo 'open("/home/testeur/EXECUTE", "w")' >"$R/home/clic/$m.py"; done
  run bac oui -- 'cd ~/clic && bash $S --nettoyer'
  egal "$status" 0; [[ ! -e "$R/home/EXECUTE" ]]; contient "● actuel (celui qui tourne)"; contient "iso/vieux disque.iso"
}
