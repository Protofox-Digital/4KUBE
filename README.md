# Fleetman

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
Apply storage/storageclass.yaml before installing the charts.

```sh
kubectl apply -f storage/storageclass.yaml
for component in mongodb queue position-tracker api-gateway position-simulator web-app; do
  helm upgrade --install "fleetman-$component" "./fleetman-$component" -n fleetman
done
```

Stateless components have two replicas spread across worker hostnames.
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

Validate on a real cluster: check pod placement and healthy Longhorn replicas,
write test data, stop one worker, monitor pod recovery and verify the data
and queue after recovery. Record the observed outage and recovery time.
Do not claim a successful failover until this test has been performed.
