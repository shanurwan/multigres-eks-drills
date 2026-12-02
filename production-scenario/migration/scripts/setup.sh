#!/usr/bin/env bash
# Sets up the migration drills on the EKS cluster from terraform/:
#   1. the operator (the pinned install manifest in results/_versions) and the 3-zone
#      Multigres cluster (manifests/cluster.yaml, data plane pinned);
#   2. the source Postgres and the application pod (manifests/source.yaml), with random
#      passwords that are never printed or written to disk;
#   3. migcheck copied into the application pod, and the source seeded.
#
#   production-scenario/migration/scripts/setup.sh            # SEED_ORDERS (3000000)
set -euo pipefail
here="$(cd "$(dirname "$0")/.." && pwd)"; root="$here/../.."
tf() { (cd "$root/terraform" && terraform output -raw "$1"); }
list() { (cd "$root/terraform" && terraform output -json "$1") | tr -d '[]" \r\n' | tr ',' '\n'; }
mapfile -t zones < <(list zone_ids | sort)

kubectl apply --server-side -f "$here/results/_versions/operator-install.yaml" >/dev/null
kubectl -n multigres-operator rollout status deploy --timeout=5m
CLUSTER_MANIFEST="$here/manifests/cluster.yaml" "$root/failure-drill/scripts/deploy.sh"

kubectl get ns migration-src >/dev/null 2>&1 || kubectl create ns migration-src
if ! kubectl -n migration-src get secret pg-source >/dev/null 2>&1; then
  kubectl -n migration-src create secret generic pg-source \
    --from-literal=postgres="$(openssl rand -hex 16)" --from-literal=app="$(openssl rand -hex 16)" >/dev/null
fi
sed -e "s|ZONE_ID_1|${zones[0]}|" -e "s|ZONE_ID_2|${zones[1]}|" "$here/manifests/source.yaml" | kubectl apply -f -
kubectl -n migration-src rollout status statefulset/pg-source --timeout=5m
kubectl -n migration-src wait pod/app --for=condition=Ready --timeout=3m
kubectl -n migration-src cp "$here/tools/migcheck/migcheck" app:/usr/local/bin/migcheck
kubectl -n migration-src exec app -- chmod +x /usr/local/bin/migcheck

# DSNs for the application pod, kept in the pod only (/etc/migcheck/env).
src_pw="$(kubectl -n migration-src get secret pg-source -o jsonpath='{.data.app}' | base64 -d)"
src_admin_pw="$(kubectl -n migration-src get secret pg-source -o jsonpath='{.data.postgres}' | base64 -d)"
gw_pw="$(kubectl -n multigres-demo get secret multigres-admin-password -o jsonpath='{.data.password}' | base64 -d)"
gw_svc=demo-multigateway   # the operator's Service in front of every cell's gateway
gw_port="$(kubectl -n multigres-demo get svc "$gw_svc" -o jsonpath='{.spec.ports[0].port}')"
envf="$(mktemp)"; chmod 600 "$envf"
cat > "$envf" <<EOF
SRC='postgres://app:$src_pw@pg-source.migration-src.svc:5432/app?sslmode=disable'
GW='postgres://postgres:$gw_pw@$gw_svc.multigres-demo.svc:$gw_port/postgres?sslmode=disable'
SRC_ADMIN='postgres://postgres:$src_admin_pw@pg-source.migration-src.svc:5432/app?sslmode=disable'
GW_PW='$gw_pw'
EOF
kubectl -n migration-src exec app -- mkdir -p /etc/migcheck
kubectl -n migration-src cp "$envf" app:/etc/migcheck/env; rm -f "$envf"
echo "gateway: $gw_svc.multigres-demo.svc:$gw_port"

kubectl -n migration-src exec app -- sh -c '. /etc/migcheck/env && migcheck seed -dsn "$SRC" -orders '"${SEED_ORDERS:-3000000}"
