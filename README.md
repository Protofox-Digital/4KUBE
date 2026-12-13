# Fleetman

## Présentation

Fleetman est une application composée de plusieurs services permettant de simuler et de suivre des véhicules.

Ce projet a pour objectif de déployer l'application sur un cluster Kubernetes à l'aide de Helm. Il met en œuvre plusieurs mécanismes permettant de faciliter le déploiement, de sécuriser les composants et d'assurer la continuité du service en cas de panne d'un nœud worker.

Dépôt distant : https://github.com/Protofox-Digital/4KUBE

### Architecture

L'application Fleetman est composée de six composants qui communiquent entre eux pour assurer la simulation, le suivi et l'affichage des véhicules.

Chaque composant possède un rôle précis :
- Position Simulator : simule les déplacements des véhicules et envoie les informations à la file d'attente.
- Queue (ActiveMQ) : reçoit et transmet les messages produits par le simulateur.
- Position Tracker : récupère les messages de la file d'attente, traite les positions des véhicules et les enregistre dans MongoDB.
- MongoDB : stocke les informations relatives aux véhicules et à leurs positions.
- API Gateway : permet à l'interface web d'accéder aux données fournies par les services backend.
- Web App : fournit l'interface graphique permettant de visualiser les informations de suivi des véhicules.

### Prérequis

Pour déployer Fleetman, les éléments suivants sont nécessaires :
- Au moins 8 Gio de mémoire disponibles pour l'environnement du cluster
- Au moins trois nœuds : un nœud de contrôle et deux workers
- Helm 3 pour installer et gérer les charts
- `kubectl` configuré pour accéder au cluster
- Longhorn installé et opérationnel sur les deux workers pour le stockage persistant
- Un accès aux registres d'images et au registre OCI d'Envoy Gateway

### Communication entre les composants

Le fonctionnement de l'application repose sur deux principaux flux :

- Flux de simulation : le Position Simulator génère les positions des véhicules et les transmet à Queue (ActiveMQ). Le Position Tracker récupère ensuite ces messages et enregistre les informations dans MongoDB.
- Flux d'affichage : l'utilisateur accède à la Web App, qui communique avec l'API Gateway. Celle-ci transmet les requêtes au Position Tracker afin de récupérer les informations nécessaires à l'affichage.

Les communications internes entre les composants sont assurées par des Services Kubernetes de type `ClusterIP`. L'accès externe à l'application est géré par Envoy Gateway et la Gateway API.

```mermaid
flowchart TD
    U[Utilisateur] -->|HTTP 80| E[Envoy Gateway]
    E -->|HTTP 80| W[Web App]
    W -->|HTTP 8080| A[API Gateway]
    A -->|HTTP 8080| T[Position Tracker]
    S[Position Simulator] -->|JMS 61616| Q[ActiveMQ]
    T -->|JMS 61616| Q
    T -->|TCP 27017| M[MongoDB]
    Q --- V1[PVC Longhorn]
    M --- V2[PVC Longhorn]
```

| Composant | Répliques | Ports du Service | Stockage persistant |
| --- | ---: | --- | --- |
| Position Simulator | 2 | Aucun | Non |
| ActiveMQ | 1 | 8161, 61616 | Oui |
| Position Tracker | 2 | 8080 | Non |
| MongoDB | 1 | 27017 | Oui |
| API Gateway | 2 | 8080 | Non |
| Web App | 2 | 80 (conteneur : 8080) | Non |

Les valeurs correspondent à la configuration par défaut des charts. Les volumes persistants utilisent la StorageClass `fleetman-replicated`, avec deux répliques Longhorn par volume.

### Organisation du dépôt

Le dépôt est organisé autour des charts Helm des différents composants de Fleetman, d'un chart de bibliothèque et de plusieurs dossiers contenant les configurations Kubernetes.

Les principaux éléments du dépôt sont les suivants :
- fleetman-lib/ : contient le chart de bibliothèque Helm. Il regroupe les modèles communs utilisés par les charts des composants.
- fleetman-mongodb/ : chart Helm permettant de déployer la base de données MongoDB.
- fleetman-queue/ : chart Helm permettant de déployer ActiveMQ.
- fleetman-position-tracker/ : chart Helm du service chargé de traiter et d'enregistrer les positions des véhicules.
- fleetman-position-simulator/ : chart Helm du service qui simule les déplacements des véhicules.
- fleetman-api-gateway/ : chart Helm du service qui expose les fonctionnalités backend à la Web App.
- fleetman-web-app/ : chart Helm de l'interface web.
- NetworkPolicies/ : contient les règles qui contrôlent les communications réseau entre les composants.
- gateway/ : contient les ressources de configuration d'Envoy Gateway et de la Gateway API.
- storage/ : contient la configuration du StorageClass utilisé pour le stockage persistant avec Longhorn.

Le dépôt contient également le fichier namespace.yaml, qui définit le namespace Kubernetes fleetman et ses paramètres de sécurité, ainsi que ce fichier README.md, qui documente l'installation et le fonctionnement du projet.

Chaque chart de composant possède sa propre structure, organisée autour de trois éléments principaux :
- Chart.yaml : décrit le chart et ses dépendances.
- values.yaml : regroupe les paramètres configurables du composant.
- templates/ : contient les modèles Helm utilisés pour générer les ressources Kubernetes.

Les dépendances du chart de bibliothèque sont empaquetées dans le dossier charts/ de chaque composant.

### Ordre de déploiement

Depuis la racine du dépôt, sur un cluster disposant des prérequis :

1. Vérifier les nœuds avec `kubectl get nodes` et la disponibilité de Longhorn avec `kubectl -n longhorn-system get pods`.
2. Créer le namespace et le Secret MongoDB en suivant la section 1.4.
3. Vérifier les dépendances Helm et les charts en suivant la section 1.2.
4. Configurer Longhorn, appliquer la StorageClass et déployer les six composants puis les politiques réseau en suivant la section 1.5.
5. Installer Envoy Gateway et appliquer les ressources Gateway API en suivant la partie 2. La politique réseau d'accès depuis Envoy reste à compléter (voir section 2.8).

Vérifier ensuite les ressources applicatives :

```bash
helm list -n fleetman
kubectl get pods,svc,pvc -n fleetman
kubectl get pdb,networkpolicy -n fleetman
kubectl get storageclass fleetman-replicated
```

Les Pods doivent être prêts et les PVC à l'état `Bound`. En cas de problème, consulter les événements du namespace et les journaux du composant concerné.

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

Le fichier `gateway/gatewayclass.yaml` définit la classe `envoy-gateway-class` et désigne le contrôleur Envoy Gateway.

### 2.4 - Gateway

Le fichier `gateway/gateway.yaml` définit la Gateway `fleetman-gateway` dans le namespace `fleetman`. Elle utilise la classe précédente, écoute en HTTP sur le port 80 et accepte uniquement les routes du même namespace.

### 2.5 - HTTPRoute

Le fichier `gateway/httproute.yaml` rattache la route `fleetman-web-route` à cette Gateway et transmet les requêtes dont le chemin commence par `/` au Service `fleetman-web-app` sur le port 80.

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

Les politiques réseau de la partie 1 refusent par défaut le trafic entrant et sortant. Il faut conserver cette protection et ajouter une règle autorisant uniquement les Pods du proxy Envoy à joindre les Pods de la Web App sur leur port HTTP (8080).

Le fichier `gateway/networkpolicy.yaml` n'est pas encore présent dans le dépôt. Cette règle reste donc à implémenter et à vérifier avant de considérer l'accès externe comme fonctionnel.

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

## Partie 3 - GitOps et ArgoCD

### 3.1 - Installation d'ArgoCD

```bash
helm upgrade --install argocd argo/argo-cd -n argocd --create-namespace --version 10.20.9 -f argocd/values.yaml --wait
```

### 3.2 - Configuration initiale

```bash
kubectl -n argocd port-forward svc/argocd-server 8080:443 # Port forward pour accéder au serveur ArgoCD
argocd -n argocd admin initial-password # Voir le mot de passe du compte admin
```

Une fois connecté à ArgoCD, modifier le mot de passe administrateur par défaut, puis se connecter via le CLI ArgoCD :

```bash
argocd login localhost:8080 --username admin --insecure --grpc-web
```

### 3.3 - Accès au depôt Git

Le dépôt étant privé, il faut fournir des identifiants pour qu'ArgoCD puisse y accéder.

Générer un token dans les paramètres d'un compte Github ayant accès au dépôt (Credentials => Fine grained personal access tokens => Generate new token).

Le token doit avoir la permission "Contents" sur le repository (Read Only) et la permission Metadata (ajoutée automatiquement en Read Only).

Utiliser ce token pour connecter ArgoCD au dépôt :
```bash
argocd repo add https://github.com/Protofox-Digital/4KUBE.git --username <username> --password <token>
```

### 3.4 - ApplicationSet

Le fichier "fleetman-applicationset.yaml" est un ApplicationSet qui déploie les 6 composants en cherchant les répertoires avec le préfixe `fleetman-`, utilisé par les charts Helm des composants.

Le répertoire "fleetman-lib", contenant la library chart, est exclue de l'ApplicationSet (exclude = true).

Chaque application est configurée pour être déployée dans le namespace "fleetman", avec les options `prune` et `selfHeal` activées (suppression des ressources du cluster si l'application est supprimée dans Git + auto-réparation).

L'application entière peut être démarrée avec la commande :
```bash
kubectl apply -f fleetman-applicationset.yaml
```