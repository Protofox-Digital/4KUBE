# Fleetman

## Partie 1 - Empaquetage avec Helm

### 1.1 - Chart de bibliothèque Helm

`fleetman-lib` est un chart Helm de type `library` (nom du chart : `library-chart`).
Il ne génère aucune ressource à lui seul : il fournit uniquement des modèles nommés, partagés par tous les charts des composants, afin que la logique commune ne soit écrite qu'une seule fois.

Tout ce qui diffère d'un composant à l'autre est lu dans `values.yaml` (image, tag, répliques, port, volumes, contexte de sécurité ...). Les modèles ne contiennent donc aucune valeur propre à un composant.

La bibliothèque est utilisée comme dépendance locale et empaquetée dans le dossier `charts` de chaque chart avec `helm dependency update`.

```bash
# vérifier la bibliothèque
helm lint ./fleetman-lib

# l'empaqueter dans un chart de composant (crée charts/library-chart-<version>.tgz)
helm dependency update ./fleetman-mongodb
ls ./fleetman-mongodb/charts
```

### 1.2 - Charts des composants

Il y a un chart par composant : `fleetman-mongodb`, `fleetman-queue`, `fleetman-position-tracker`, `fleetman-position-simulator`, `fleetman-api-gateway` et `fleetman-web-app`.

Chaque chart est léger. Son `templates/deployment.yaml` tient en une seule ligne, `{{- include "fleetman-lib.deployment" . }}`, et `service.yaml` ainsi que `pdb.yaml` fonctionnent de la même façon. Seules les ressources vraiment spécifiques restent dans le chart : les PVC (MongoDB, queue) et la ConfigMap Nginx (web app).

Tout ce qui est configurable se trouve dans `values.yaml` :
- dépôt de l'image et tag figé ;
- `replicaCount` (2 pour les composants sans état, 1 pour MongoDB et la queue) ;
- `resources` avec `requests` et `limits` ;
- `ports`, `env`, `springProfile` et `secretEnv` ;
- `podSecurityContext`, `securityContext`, `volumes` et `volumeMounts`.

Vérification de tous les charts :

```bash
for component in mongodb queue position-tracker api-gateway position-simulator web-app; do
  helm dependency update "./fleetman-$component"
  helm lint "./fleetman-$component"
done

# inspecter le rendu d'un chart sans l'installer
helm template fleetman-mongodb ./fleetman-mongodb -n fleetman
```

### 1.3 - Services ClusterIP

Chaque composant appelé par un autre dispose d'un Service `ClusterIP` généré par `fleetman-lib.service`.

Le Position Simulator n'a pas de Service, car personne ne s'y connecte (il ne fait que produire des messages).

```bash
# vérifier les Services et leur type
kubectl get svc -n fleetman
```

### 1.4 - MongoDB

Créer le namespace et un Secret avant d'installer les charts. Utiliser le même Secret pour MongoDB et le Position Tracker.

```bash
kubectl apply -f namespace.yaml
read -r -p "Identifiant MongoDB : " MONGO_USER
read -r -s -p "Mot de passe MongoDB : " MONGO_PASSWORD
echo
kubectl -n fleetman create secret generic fleetman-mongodb-auth \
  --from-literal=username="$MONGO_USER" \
  --from-literal=password="$MONGO_PASSWORD"
unset MONGO_USER MONGO_PASSWORD
```

MongoDB initialise son compte administrateur sur un volume de données vide. Modifier uniquement le Secret ne change pas le mot de passe d'une base existante. Le Position Tracker utilise les mêmes identifiants et la base d'authentification `admin`.

### 1.5 - Défaillance d'un nœud worker

Prérequis : au moins deux workers éligibles disposant de ressources suffisantes, un plan de contrôle restant opérationnel et une installation fonctionnelle de Longhorn permettant de répartir les répliques sur des workers distincts. Longhorn fonctionne en dehors du namespace `fleetman`.

Appliquer `storage/storageclass.yaml` avant d'installer les charts. Configurer Longhorn avec `defaultSettings.nodeDownPodDeletionPolicy=delete-deployment-pod` lors de son installation, ou modifier le paramètre existant :

```bash
kubectl -n longhorn-system patch settings.longhorn.io node-down-pod-deletion-policy --type=merge -p '{"value":"delete-deployment-pod"}'
```

```bash
kubectl apply -f storage/storageclass.yaml
for component in mongodb queue position-tracker api-gateway position-simulator web-app; do
  helm upgrade --install "fleetman-$component" "./fleetman-$component" -n fleetman
done
kubectl apply -f NetworkPolicies/
```

Les composants sans état disposent de deux répliques réparties selon les noms d'hôte des workers. La contrainte de répartition tient compte des taints des nœuds et distingue les révisions des déploiements, ce qui permet de recréer les répliques sur le worker éligible restant.

MongoDB et ActiveMQ disposent chacun d'une instance et d'un PVC dédié de type `ReadWriteOnce`. Longhorn conserve deux copies de chaque volume sur des workers distincts. La politique de récupération `Retain` protège le volume contre sa suppression automatique lors de la suppression du PVC, mais ne remplace pas les sauvegardes.

En cas de panne d'un worker, les répliques sans état restantes continuent de traiter le trafic. MongoDB et ActiveMQ peuvent être temporairement indisponibles pendant que Kubernetes détecte la panne, détache le volume de manière sûre et démarre un Pod de remplacement.

La réplique de stockage restante conserve les données MongoDB validées et les messages persistants de la file d'attente. Les messages non persistants ou non acquittés peuvent être perdus ou redistribués. Il s'agit d'une reprise après panne, et non d'une haute disponibilité sans interruption de la base de données ou du broker. Ne jamais forcer le détachement d'un volume tant que l'ancien processus d'écriture n'a pas été isolé.

Les Deployments sans état utilisent un PodDisruptionBudget avec `minAvailable: 1`. Leur stratégie de mise à jour progressive autorise une réplique indisponible et aucun Pod supplémentaire, afin que la contrainte stricte de répartition par nom d'hôte ne bloque pas la mise à jour. L'API Gateway et le Position Tracker utilisent également une sonde de démarrage pour éviter les redémarrages prématurés pendant l'initialisation de Spring Boot.

#### Validation sur Stella (10 décembre 2026)

Les tests ont été réalisés sur un cluster K3s de trois nœuds, dont deux workers. Les deux répliques Longhorn de MongoDB et d'ActiveMQ étaient réparties sur des workers distincts.

- L'arrêt de `4kube-node3` a fait passer ce nœud à l'état `NotReady`. Les charges de travail sur `4kube-node2` sont restées disponibles. Une requête de la Web App vers l'API Gateway a retourné un code HTTP 200 pendant la panne.
- MongoDB a continué d'accepter les écritures : le nombre de documents Fleetman est passé de 15 507 à 16 227 pendant la panne.
- Les deux volumes sont passés à l'état `degraded` lorsqu'une réplique est devenue indisponible. Après le retour du worker, les ressources des répliques défaillantes ont été supprimées pour permettre leur reconstruction par Longhorn. Les deux volumes sont revenus à l'état `healthy`, avec deux répliques actives, une sur chaque worker.
- Le worker a été rétabli avant l'expiration du délai de tolérance par défaut de 300 secondes précédant l'éviction des Pods. La replanification automatique après ce délai n'a donc pas été mesurée. Aucun objectif précis de temps de reprise n'a été relevé.

Ce test valide la continuité du service sur le worker restant et la récupération du stockage après le retour du worker. Il ne démontre ni une absence d'interruption ni un remplacement automatique lorsque le worker défaillant reste hors ligne.

Un second test a consisté à arrêter le worker hébergeant les deux composants avec état. Kubernetes a évincé les six Pods concernés après 300 secondes. Après correction de la contrainte de répartition et de la politique de suppression Longhorn pendant la panne, les deux volumes ont été attachés au worker restant et MongoDB et ActiveMQ sont passés à l'état `Ready`.

Neuf des dix Pods applicatifs étaient prêts. La dernière réplique de l'API Gateway a redémarré en raison d'une forte pression sur les ressources du worker (2 Gio de RAM et 2 vCPU). Aucun nouveau test complet du basculement automatique ni aucune vérification de l'intégrité des données après basculement n'ont été réalisés.

### 1.6 - Principe du moindre privilège

Namespace : `namespace.yaml` applique le profil Pod Security Standards `restricted` (étiquettes `enforce`, `audit` et `warn`). Tout Pod non conforme est refusé à l'admission.

Pods et conteneurs : chaque chart définit, via `values.yaml` :
- `runAsNonRoot: true` avec un UID/GID fixe non nul (999 pour MongoDB, 65534 pour les autres composants) et `fsGroup` pour que les volumes montés soient accessibles en écriture ;
- `seccompProfile: RuntimeDefault` ;
- `allowPrivilegeEscalation: false` ;
- `capabilities.drop: [ALL]` ;
- `readOnlyRootFilesystem: true`.

### 1.7 - Politiques réseau

Appliquer `NetworkPolicies/` après avoir créé le namespace et déployé les charts.

Le namespace refuse par défaut les flux entrants et sortants. Des règles explicites autorisent le DNS, les communications du Position Simulator vers la file d'attente, du Position Tracker vers la file d'attente et MongoDB, de la Web App vers l'API Gateway et de l'API Gateway vers le Position Tracker.

La règle autorisant le trafic entrant depuis Envoy est traitée dans la partie consacrée à la Gateway API.

## Partie 2 - Exposer `fleetman-web-app` avec Envoy Gateway

Objectif : faire de la Gateway le seul point d'entrée HTTP externe de l'application, via la Gateway API.

### 2.1 - Vérifier le cluster

```bash
kubectl get nodes -o wide
kubectl get pods -n fleetman
kubectl get svc fleetman-web-app -n fleetman -o yaml
```

Noter le nom du Service, son namespace, son `port` et son `targetPort`. Les exemples ci-dessous supposent le port 80.

### 2.2 - Installer Envoy Gateway (v1.10.0)

```bash
helm install eg oci://docker.io/envoyproxy/gateway-helm \
  --version v1.10.0 -n envoy-gateway-system --create-namespace

kubectl wait --timeout=5m -n envoy-gateway-system \
  deployment/envoy-gateway --for=condition=Available

kubectl get crd | grep gateway
```

### 2.3 - GatewayClass

`gateway/gatewayclass.yaml` :

### 2.4 - Gateway

`gateway/gateway.yaml` :

### 2.5 - HTTPRoute

`gateway/httproute.yaml` :

### 2.6 - Appliquer et vérifier

```bash
kubectl apply -f gateway/
kubectl get gatewayclass
kubectl describe gateway fleetman-gateway -n fleetman
kubectl describe httproute fleetman-web-route -n fleetman
```

La route doit afficher `Accepted=True` et `ResolvedRefs=True`.

### 2.7 - Vérifier le backend

```bash
kubectl get endpoints fleetman-web-app -n fleetman
kubectl get svc fleetman-web-app -n fleetman -o jsonpath='{.spec.type}{"\n"}'
```

Le Service doit avoir des points de terminaison et être de type `ClusterIP`.

### 2.8 - Politique réseau

Si le namespace `fleetman` refuse le trafic par défaut, conserver cette politique et autoriser seulement le flux d'Envoy.

`gateway/networkpolicy.yaml` :

```bash
kubectl apply -f gateway/networkpolicy.yaml
```

### 2.9 - Tester (cluster local)

Par défaut, Envoy Gateway crée le proxy dans `envoy-gateway-system`.

```bash
kubectl get svc -n envoy-gateway-system
kubectl port-forward -n envoy-gateway-system svc/NOM_DU_SERVICE 8080:80
```

Dans un autre terminal :

```bash
curl -i http://localhost:8080/
```

Sans LoadBalancer (kind par exemple), la Gateway peut rester sans adresse et afficher `Programmed=False`. Le test par port-forward reste possible si le proxy tourne.
