# Fleetman

partie 1
# Packaging avec Helm

## 1.1 - library chart Helm

`fleetman-lib` est un chart Helm de type library (nom du chart : `library-chart`).
Il ne génère aucune ressource à lui seul : il fournit uniquement des templates nommés, partagés par tous les charts des composants, afin que la logique commune ne soit écrite qu'une seule fois.

Tout ce qui diffère d'un composant à l'autre est lu dans `values.yaml`(image, tag, replicas, port, volumes, contexte de sécurité ...). Les templates ne contiennent donc aucune valeur propre à un composant.

La library est utilisée comme dépendance locale et empaquetée dans le dossier `charts` de chaque chart avec `helm dependency update`.

```sh
# vérifier la library
helm lint ./fleetman-lib

# l'empaqueter dans un chart de composant (crée charts/library-chart-<version>.tgz)
helm dependency update ./fleetman-mongodb
ls ./fleetman-mongodb/charts
```

## 1.2 - Charts des composants

Il y a un chart par composant : `fleetman-mongodb`, `fleetman-queue`, `fleetman-position-tracker`,`fleetman-position-simulator`, `fleetman-api-gateway` et `fleetman-web-app`.

Chaque chart est léger. Son `templates/deployment.yaml` tient en une seule ligne, `{{- include "fleetman-lib.deployment" . }}`, et `service.yaml` ainsi que `pdb.yaml` fonctionnent de la même façon. Seules les ressources vraiment spécifiques restent dans le chart : les PVC (MongoDB, queue) et la ConfigMap nginx (web app).

Tout ce qui est configurable se trouve dans `values.yaml`:
- dépôt de l'image et tag figé;
- `replicaCount` (2 pour les composants sans état, 1 pour MongoDB et la queue) ;
- `resources` avec `requests` et `limits` ;
- `ports`, `env`, `springProfile` et `secretEnv` ;
- `podSecurityContext`, `securityContext`, `volumes` et `volumeMounts`.

Vérification de tous les charts :

```sh
for component in mongodb queue position-tracker api-gateway position-simulator web-app; do
  helm dependency update "./fleetman-$component"
  helm lint "./fleetman-$component"
done

# inspecter le rendu d'un chart sans l'installer
helm template fleetman-mongodb ./fleetman-mongodb -n fleetman
```


## 1.3 - ClusterIP

Chaque composant appelé par un autre dispose d'un Service `ClusterIP` généré par `fleetman-lib.service`.

Le Position Simulator n'a pas de Service, car personne ne s'y connecte (il ne fait que produire des messages). 

```sh
# vérifier les Services et leur type
kubectl get svc -n fleetman
```

## 1.4 - MongoDB

Create the namespace and a Secret before installing the charts.
Use the same Secret for MongoDB and the position tracker.

```sh
kubectl apply -f namespace.yaml
read -r -p "MongoDB username: " MONGO_USER
read -r -s -p "MongoDB password: " MONGO_PASSWORD
echo
kubectl -n fleetman create secret generic fleetman-mongodb-auth \
  --from-literal=username="$MONGO_USER" \
  --from-literal=password="$MONGO_PASSWORD"
unset MONGO_USER MONGO_PASSWORD
```

MongoDB initializes its admin account on an empty data volume.
Changing the Secret alone does not rotate an existing database password.
The tracker uses the same credentials and the admin authentication database.

## 1.5 - Worker failure

Prerequisites: at least two eligible workers with enough capacity, a surviving
control plane, and a working Longhorn installation with replica scheduling
across distinct workers. Longhorn runs outside the fleetman namespace.
Apply storage/storageclass.yaml before installing the charts. Configure Longhorn
with `defaultSettings.nodeDownPodDeletionPolicy=delete-deployment-pod` at
installation, or update the existing Longhorn setting:

```sh
kubectl -n longhorn-system patch settings.longhorn.io node-down-pod-deletion-policy --type=merge -p '{"value":"delete-deployment-pod"}'
```

```sh
kubectl apply -f storage/storageclass.yaml
for component in mongodb queue position-tracker api-gateway position-simulator web-app; do
  helm upgrade --install "fleetman-$component" "./fleetman-$component" -n fleetman
done
kubectl apply -f NetworkPolicies/
```

Stateless components have two replicas spread across worker hostnames.
The spread constraint honors node taints and separates rollout revisions,
allowing replacement replicas on the surviving eligible worker.
MongoDB and ActiveMQ each have one instance and a dedicated ReadWriteOnce
PVC. Longhorn stores two copies of each volume on separate workers.
The Retain reclaim policy protects the backing volume from automatic deletion
when its claim is deleted, but does not replace backups.

If a worker fails, surviving stateless replicas continue serving traffic.
MongoDB and ActiveMQ may be temporarily unavailable while Kubernetes detects
the failure, safely detaches the old volume and starts a replacement pod.
The surviving storage replica preserves committed MongoDB data and persistent
queue messages. Nonpersistent or unacknowledged messages may be lost or
redelivered. This is recovery, not zero-downtime database or broker HA.
Never force detach a volume until the old writer is fenced.

Stateless Deployments use a PodDisruptionBudget with `minAvailable: 1`.
Their rolling update strategy allows one unavailable replica and no surge Pod,
so the hard hostname spread constraint does not deadlock an update. The API
Gateway and Position Tracker also use a startup probe to protect their slower
Spring Boot startup from premature liveness restarts.

### Validation on Stella (10 Dec 2026)

The three-node K3s test cluster was used with two workers. The two Longhorn
replicas for MongoDB and ActiveMQ were placed on different workers.

- Stopping `4kube-node3` made it `NotReady`; the workloads on `4kube-node2`
  remained available. A request from the Web App to the API Gateway returned
  HTTP 200 while the worker was down.
- MongoDB continued accepting writes: the Fleetman document count increased
  from 15,507 to 16,227 during the outage window.
- Both stateful volumes became `degraded` while one replica was unavailable.
  After the worker returned, the failed replica resources were removed so
  Longhorn could rebuild them. Both volumes returned to `healthy` with two
  running replicas, one on each worker.
- The worker was restored before the default 300-second Pod eviction
  toleration expired. Automatic rescheduling after that timeout was therefore
  not measured. No precise recovery-time objective was recorded.

This validates continued service from the surviving worker and storage
recovery after the worker returns. It does not demonstrate zero downtime or
automatic replacement while the failed worker remains offline.

A second test stopped the worker hosting both stateful workloads. Kubernetes
evicted the six affected Pods after 300 seconds. After correcting the spread
constraint and Longhorn deletion policy during the outage, both volumes
attached to the surviving worker and MongoDB and ActiveMQ became Ready.
Nine of ten application Pods were Ready; the remaining gateway replica
restarted under severe resource pressure on the 2 GiB, 2 vCPU worker.
A clean repeat of the automatic failover and post-failover data integrity
verification were not performed.

## 1.6 - Moindre Privilège 

Namespace : `namespace.yaml` applique le profil Pod Security Standards `restricted` (labels `enforce`, `audit` et `warn`). Tout Pod non conforme est refusé à l'admission.

Pods et conteneurs : chaque chart définit, via `values.yaml`:
- `runAsNonRoot: true` avec un UID/GID fixe non nul (999 pour MongoDB, 65534 pour les autres composants) et `fsGroup` pour que les volumes montés soient accessibles en écriture ;
- `seccompProfile: RuntimeDefault` ;
- `allowPrivilegeEscalation: false` ;
- `capabilities.drop: [ALL]` ;
- `readOnlyRootFilesystem: true`.


## 1.7 - Network policies

Apply `NetworkPolicies/` after creating the namespace and deploying the charts.
The namespace uses default-deny ingress and egress, with explicit rules for
DNS, simulator-to-queue, tracker-to-queue and MongoDB, Web-App-to-API-Gateway,
and API-Gateway-to-Position-Tracker traffic. The Envoy ingress rule belongs
to the separate Gateway API part.

partie 2
# Exposer `fleetman-web-app` avec Envoy Gateway

Objectif : faire de la Gateway le seul point d'entrée HTTP externe de l'application, via la Gateway API.

## 1. Vérifier le cluster

```bash
kubectl get nodes -o wide
kubectl get pods -n fleetman
kubectl get svc fleetman-web-app -n fleetman -o yaml
```

Noter le nom du Service, son namespace, son `port` et son `targetPort`. Les exemples ci-dessous supposent le port 80.

## 2. Installer Envoy Gateway (v1.10.0)

```bash
helm install eg oci://docker.io/envoyproxy/gateway-helm \
  --version v1.10.0 -n envoy-gateway-system --create-namespace

kubectl wait --timeout=5m -n envoy-gateway-system \
  deployment/envoy-gateway --for=condition=Available

kubectl get crd | grep gateway
```

## 3. GatewayClass

`gateway/gatewayclass.yaml` :

## 4. Gateway

`gateway/gateway.yaml` :

## 5. HTTPRoute

`gateway/httproute.yaml` :

## 6. Appliquer et vérifier

```bash
kubectl apply -f gateway/
kubectl get gatewayclass
kubectl describe gateway fleetman-gateway -n fleetman
kubectl describe httproute fleetman-web-route -n fleetman
```

La route doit afficher `Accepted=True` et `ResolvedRefs=True`.

## 7. Vérifier le backend

```bash
kubectl get endpoints fleetman-web-app -n fleetman
kubectl get svc fleetman-web-app -n fleetman -o jsonpath='{.spec.type}{"\n"}'
```

Le Service doit avoir des endpoints et être de type `ClusterIP`.

## 8. NetworkPolicy

Si le namespace `fleetman` refuse le trafic par défaut, conserver cette politique et autoriser seulement le flux d'Envoy.

`gateway/networkpolicy.yaml` :

```bash
kubectl apply -f gateway/networkpolicy.yaml
```

## 9. Tester (cluster local)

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
