#!/usr/bin/env bats
# shellcheck disable=SC2016   # les $ entre apostrophes sont lus dans le bac, pas ici
# Disque en panne ou débranché : signalé, jamais bloquant, et aucun orphelin deviné.
load bac-a-sable

@test "disque bloqué et bibliothèque absente : signalés, aucun orphelin supprimé" {
  mkdir "$R/mnt/bloque"
  # « stat -f » sur ce disque ne répond jamais, comme avec un ntfs-3g coincé
  printf '#!/bin/bash\n[[ "$1" == -f && "$3" == *bloque* ]] && exec sleep 100\nexec /usr/bin/stat "$@"\n' >"$R/faux/stat"; chmod 755 "$R/faux/stat"
  v="$R/home/.local/share/Steam/steamapps/libraryfolders.vdf"; sed -i '$d' "$v"
  printf '\t"1"\n\t{\n\t\t"path"\t\t"/mnt/bloque/SteamLibrary"\n\t}\n\t"2"\n\t{\n\t\t"path"\t\t"/mnt/absent/SteamLibrary"\n\t\t"apps"\n\t\t{\n\t\t\t"777"\t\t"1048576"\n\t\t}\n\t}\n}\n' >>"$v"
  run bac oui -- 'bash $S --nettoyer'
  egal "$status" 0
  contient "Le disque /var/mnt/bloque ne répond pas"
  contient "Bibliothèque Steam sur un disque qui ne répond pas depuis 5 s (très occupé, ou en panne ?) : /mnt/bloque/SteamLibrary"
  contient "/mnt/absent/SteamLibrary"; contient "appid 777"
  egal "$(disparus | grep -E 'compatdata|shadercache' || true)" ""
}
