# nettoyage-bazzite

Un script Bash qui mesure ce qui prend de la place sur un PC sous **Bazzite**,
puis propose de le nettoyer, prudemment. Sans option, il ne supprime rien.

Bazzite est une distribution « atomique » : le système est une image en
lecture seule, qui ne se nettoie pas comme une distribution classique. Ce qui
grossit avec le temps, ce sont les runtimes Flatpak, les images Podman,
Homebrew, les journaux, les caches et Steam.

![Le mode analyse : chaque section mesure, explique et dit ce que --nettoyer proposerait](docs/analyse.png)

## Utiliser

```sh
git clone https://github.com/totorock-91/nettoyage-bazzite.git
cd nettoyage-bazzite
./nettoyage-bazzite.sh              # ANALYSE : mesure tout, ne supprime rien
./nettoyage-bazzite.sh --nettoyer   # demande [o/N] avant chaque action
./nettoyage-bazzite.sh --auto       # accepte tout seul les nettoyages sans risque, demande le reste
./nettoyage-bazzite.sh --aide
```

Il n'y a rien à installer : un seul fichier, qui se lance depuis son dossier
(il est aussi dans la dernière
[release](https://github.com/totorock-91/nettoyage-bazzite/releases/latest)).
Ferme tes jeux et tes applis avant de nettoyer, et lance-le **sans** `sudo` :
le mot de passe n'est demandé que pour les étapes système. Si un outil manque
(`podman`, `brew`, Steam…), son étape est ignorée.

Avec `--nettoyer`, chaque action attend sa réponse, et Entrée seule veut dire
non :

![Le mode nettoyage : les questions [o/N], et ce qui peut contenir des sauvegardes demandé dossier par dossier](docs/questions.png)

À la fin, le bilan dit ce qui a été libéré et où se trouve le journal :

![La fin du nettoyage : Steam, le rapport des gros fichiers et le bilan](docs/bilan.png)

Ces captures viennent du vrai script, lancé dans un bac à sable : l'ordinateur,
les fichiers et les tailles sont inventés.

## Ce qu'il fait

« Sans risque » : accepté tout seul avec `--auto`. « Toujours demandé » : même
avec `--auto`, parce que des données peuvent s'y trouver ou que l'effet dure.

| section | sans risque | toujours demandé |
|---|---|---|
| 0. Mises à jour | | `ujust update` |
| 1. Système | fichiers temporaires et métadonnées (`rpm-ostree cleanup -bm`) | |
| 2. Flatpak | runtimes inutilisés, caches des applis | réparation ; données des applis désinstallées, une par une |
| 3. Podman, Distrobox | images qu'aucun conteneur n'utilise | ces images, si l'une a été construite sur ce PC ; volumes inutilisés, un par un |
| 4. Homebrew | anciennes versions et cache | dépendances devenues inutiles (`brew autoremove`) |
| 5. Journaux | ce qui a plus de deux semaines, core dumps | plafond durable à 500 Mo |
| 6. Caches du dossier perso | une liste fixe de caches qui se recréent tout seuls | |
| 7. Corbeilles | | la tienne et celles des disques montés, une par une |
| 8. Steam | caches de shaders des jeux désinstallés | préfixes Proton des jeux désinstallés, un par un ; téléchargements en pause |
| 9. À vérifier toi-même | rapport seulement : gros fichiers, vieux téléchargements, données d'applis | |

## Garde-fous

- Jamais touchés : le déploiement de secours, les jeux Steam, `userdata`, la
  configuration de Steam, les versions de Proton, tes documents.
- Une suppression n'est possible que dans des zones connues d'avance. Un
  chemin en `..` est refusé, comme un dossier qui contient une bibliothèque
  Steam ; un lien symbolique n'est jamais suivi.
- Steam ouvert : aucune suppression de son côté, même s'il a été ouvert pendant
  qu'une question attendait sa réponse.
- Un disque qui ne répond plus est signalé et ignoré, il ne fige pas le script.
- Chaque action acceptée, chaque suppression et chaque échec s'inscrit dans
  `~/.local/state/nettoyage-bazzite/<date>.log`.

## Après une modification

- `shellcheck nettoyage-bazzite.sh` ne doit rien signaler.
- Le mode analyse s'essaie sur la vraie machine. `--nettoyer` et `--auto`, qui
  suppriment, seulement dans un bac à sable : un faux dossier personnel et des
  commandes factices (`sudo`, `flatpak`, `podman`, `brew`, `rpm-ostree`,
  `journalctl`, `ujust`) en tête du `PATH`. Vérifier avec `command -v` que
  chacune est bien la factice **avant** de lancer.
- La version est à deux endroits, l'en-tête du script et `VERSION_SCRIPT` ; elle
  prend sa ligne ci-dessous, son étiquette git (`v1.3.4`…) et sa release GitHub.

## Versions

| version | date | ce qui a changé |
|---|---|---|
| **1.3.5** | 2026-12-25 | Une mise à jour (`ujust update`) qui échoue est signalée : elle était annoncée comme réussie. Les préfixes Proton de jeux désinstallés qui contiennent un `steamapps` sans aucun jeu peuvent enfin être supprimés : la question était posée, puis la suppression refusée. Steam est revérifié juste avant chaque suppression de son côté. Un échec de la réparation Flatpak des applis de ton compte est affiché et inscrit au journal. Le script peut être chargé par un autre (`source`) sans rien lancer. |
| 1.3.4 | 2026-12-23 | Aperçu d'une corbeille bien remplie quatre fois plus rapide (1 500 éléments : 8 s → 2 s). Un nom qui contient un retour à la ligne n'est compté qu'une fois, et un « %0A » dans un chemin d'origine ne décale plus les noms affichés en face des tailles. Script en droits 755 au lieu de 777. |
| 1.3.3 | 2026-11-29 | La corbeille d'un second SSD interne est trouvée (Bazzite le monte dans `/run/media/system/<nom>`). Steam ouvert est reconnu aussi quand il lance son client 64 bits. Le bilan explique un « 0 o libérés » après une mise à jour ; libellé du journal corrigé. |
| 1.3.2 | 2026-11-28 | Un disque bloqué ne fige plus le script au démarrage. « Disque branché mais pas monté » reconnu aussi quand Steam et `/etc/fstab` l'écrivent en `/mnt/…`. Chaque disque n'est sondé qu'une fois. L'aperçu d'une corbeille de plusieurs milliers d'éléments n'est plus vide. Plus d'en-tête de tableau sans conteneur Distrobox. |

Avant la 1.3.2, l'historique n'a pas été gardé.

## Licence

MIT, voir `LICENSE`.
