# SysPulse — widget macOS de supervision d'un serveur Linux distant

Panneau natif sans bordure, façon `nvtop` : des courbes qui défilent, au choix
**CPU %, RAM %, GPU %, mémoire GPU, températures, puissance**, relevées en continu
sur un serveur Linux via SSH. Ce qui est affiché se choisit **en cochant une liste**
(clic droit → Mesures).

Aucun agent à installer côté serveur (`/proc`, `/sys`, `awk`, `sed`, `tr`, `sleep`),
aucune dépendance côté Mac (`swiftc` des Command Line Tools, pas de Xcode, pas de
signature Apple).

## Installer / compiler

```bash
cd ~/SysPulse && ./build.sh
```

L'app est produite dans `~/Applications/SysPulse.app` et lancée. Le pied du panneau
affiche la version (`v1.4`) : c'est le repère pour vérifier que c'est bien le binaire
fraîchement compilé qui tourne (`build.sh` quitte l'ancienne instance avant d'ouvrir).

Premier lancement d'un `.app` copié/AirDropé :  → **Réglages Système → Confidentialité
et sécurité → Ouvrir quand même** (https://support.apple.com/fr-fr/102445). En
recompilant sur place, ce message n'apparaît pas.

## Ce que chaque mesure va chercher

| Mesure | Source côté serveur | Échelle |
|---|---|---|
| CPU (%) | delta des 8 compteurs cumulés de `/proc/stat` (idle+iowait) | 0–100 fixe |
| RAM (%) | `MemTotal − MemAvailable` de `/proc/meminfo` | 0–100 fixe |
| GPU (%) | `gpu_busy_percent` du premier `/sys/class/drm/card*/device` qui l'expose (AMD ; le détecteur ignore les connecteurs `card0-DP-*`) | 0–100 fixe |
| Mémoire GPU (Go) | `mem_info_vram_used + mem_info_gtt_used` (le GTT est la mémoire système prêtée au GPU — ce qui compte sur un iGPU/RDNA partagé) | auto, arrondie |
| Températures (°C) | tous les `/sys/class/hwmon/hwmon*/temp*_input`, étiquetés `nom:label` | 0–100 fixe |
| Puissance (W) | `power1_average` du hwmon du GPU (µW → W) | auto, arrondie |

Le bandeau affiche aussi `nproc` et `/proc/loadavg`. Les sondes **détectées sur le
serveur courant** remplissent dynamiquement le sous-menu « Sondes de température » :
les noms bruts (`k10temp:Tctl`, `amdgpu:edge`, `nvme:Composite`, `acpitz:temp`,
`r8169…`, `mt7925…`) sont rebaptisés CPU / GPU / SSD / SoC / Réseau / Wi-Fi.

Sur une machine sans GPU exposé, la case GPU reste décochable mais le panneau indique
« GPU non exposé par ce serveur » — rien ne casse.

## Configuration — `~/.syspulse/config.json`

```json
{
  "targets": [
    { "name": "serveur1", "host": "mon-alias-ssh" },
    { "name": "labo",      "host": "10.0.0.5", "user": "root", "port": "2222",
      "key": "~/.ssh/id_ed25519" }
  ],
  "active": 0,
  "interval": 2,
  "pin": "floating",
  "size": 1,
  "panels": ["cpu", "ram", "gpu", "vram", "power", "temp"],
  "temps": ["k10temp:Tctl", "amdgpu:edge", "nvme:Composite"]
}
```

| Champ | Rôle |
|---|---|
| `name` | libellé affiché dans le bandeau et le menu |
| `host` | alias `~/.ssh/config`, nom, ou IP |
| `user` / `port` / `key` | optionnels (`key` = `-i <clé>` ; sinon agent SSH ou `~/.ssh/config`) |
| `active` | index de la cible affichée |
| `interval` | secondes entre deux relevés (1, 2, 5, 10, 30, 60 dans le menu) |
| `pin` | `floating` (au-dessus) ou `desktop` (derrière les icônes) |
| `size` | 0 petite · 1 moyenne · 2 grande (largeur **et** hauteur des panneaux) |
| `panels` | mesures cochées, dans l'ordre d'affichage : `cpu`, `ram`, `gpu`, `vram`, `power`, `temp` |
| `temps` | identifiants `hwmon:label` des sondes à tracer |

La hauteur du widget s'ajuste **toute seule** au nombre de mesures cochées
(≈ 96 px par panneau à la taille moyenne) ; le coin haut-gauche reste fixe.
La connexion SSH doit être **sans mot de passe** (clé ou agent) : l'app lance
`ssh -o BatchMode=yes`, un hôte qui réclame un mot de passe reste « déconnecté ».

## Échelle de temps et défilement

Chaque relevé occupe **1 pixel de large** (2 pixels quand l'intervalle est d'au
moins 5 s), et **le dernier point est toujours collé au bord droit** du panneau,
repère `maintenant`. Le bord gauche porte l'étiquette du passé réellement visible
(`−12 min`). Une fenêtre de 446 px à 2 s couvre donc ~15 minutes : au-delà,
l'histoire défile vers la gauche et sort du graphique, au lieu de s'étaler quand
elle est courte ou de s'écraser quand elle est longue. Le pied résume
`fenêtre N min · historique M min` (l'historique conservé en mémoire reste
3600 points, soit ~2 h à 2 s).

## Utilisation

- **Icône dans la barre des menus** (symbole pouls) : le clic gauche ouvre le menu
  complet — pratique quand le widget est masqué ou calé sur le bureau. Le menu
  contient aussi « Afficher / masquer le widget ».
- **Clic droit** sur le panneau : `Serveur` (cibles, ajout/retrait, rechargement du
  JSON), `Mesures` (liste à cocher), `Sondes de température` (liste à cocher,
  remplie selon le serveur, + Tout / Tout décocher), `Intervalle`, `Position`,
  `Taille` (Mini · Petite · Moyenne · Grande · **Aiguille** — cadrans à aiguille
  avec la valeur au centre), `Effacer l'historique`, `Lancer au démarrage de session`, `Quitter`.
- **Glisser** n'importe où sur le panneau pour le déplacer ; position mémorisée.
- **Lancer au démarrage de session** écrit `~/Library/LaunchAgents/fr.syspulse.widget.plist`.

## Diagnostic

Journal dans **`/tmp/syspulse.log`** : lignes de démarrage, `sonde détectée: …` pour
chaque capteur découvert, puis un récap toutes les 30 s environ :

```
21:49:56 n=1 cpu=2% ram=25% gpu=2% tempCPU=64° puissance=16 W
```

`tail -20 /tmp/syspulse.log` répond immédiatement à « est-ce que la sonde reçoit
des données ? ». Historique conservé : 3600 points (≈ 2 h à 2 s d'écart) ; la
fenêtre **affichée** est de 60 s au plus (v1.4), la courbe défile vers la gauche.

## Nouveautés v1.4

- **Clic droit fiable** : le panneau active l'app avant d'afficher le menu (le
  popup échouait en silence sur un panneau borderless non-activant une fois
  qu'une autre app était active) ; les alertes d'ajout/retrait de serveur
  s'activent aussi avant leur `runModal()` (une alerte passée derrière les
  autres fenêtres bloquait tous les menus).
- **Instance unique** : un second lancement s'active lui-même et quitte le
  doublon ; `build.sh` décharge le launch agent avant de tuer l'ancien
  processus (KeepAlive relançait une instance et `open` en créait une
  deuxième, les deux panneaux superposés rendaient le clic droit aléatoire).
- **Tailles** : ajout de **Mini** (260 px) et du mode **Aiguille** — chaque
  mesure devient un cadran à aiguille (arc 240°, piste grise, valeur au
  centre), cadrans alignés horizontalement. Les anciennes tailles restent
  (migration automatique de l'indice sauvegardé).
- **Échelle de temps** : la fenêtre visible est plafonnée à **60 s** quelle
  que la taille (les px par relevé s'ajustent pour remplir la largeur).

## Protocole émis par le serveur

```
HOST serveur1
NPROC 32
CPU 5032576 2017 3373653 659619047 598829 0 77650 0
MEM 128785820 32637972
LD 1.70
GPU 72 327053312 536870912 26700685312 85926000 2219000000
TMP k10temp:Tctl 77
TMP amdgpu:edge 61
TICK
```

`busy vramUsed vramTotal gttUsed power_µW freq_Hz` pour `GPU`. `TICK` clôture un
relevé : le client ne valide un point que lorsqu'il a reçu le marqueur, donc une
ligne coupée au milieu ne fausse jamais la courbe.

## Limites connues

- Serveur **Linux** uniquement (`/proc`, `/sys`). NVIDIA non testé : `gpu_busy_percent`
  est le chemin AMD ; sur une machine NVIDIA il faudra passer par `nvidia-smi`.
- Pas de ventilation par cœur ni de courbe par processus (le « qui consomme » d'`nvtop`).
- `acpitz` est parfois bruité (sauts de plusieurs degrés entre deux relevés) : la
  sonde est disponible mais décochée par défaut.
- Reconnexion automatique avec backoff exponentiel (2 → 30 s) quand le SSH meurt :
  code en place, pas testé en conditions réelles de coupure.
- Pas un widget WidgetKit (Centre de notifications) : ceux-ci exigent Xcode et une
  identité de signature.