# Vitess Operator

This is an **unofficial Helm chart** for the [PlanetScale Vitess Operator](https://github.com/planetscale/vitess-operator/tree/v2.17.2). It packages upstream deployment manifests into a configurable Helm release. It installs the operator, scoped namespaced RBAC and service accounts, a restricted cluster-wide namespace-read grant, optional cluster-wide PriorityClasses, and eight cluster-wide CRDs. Create a `VitessCluster` separately to run a database; this chart does not provision one.

Chart **0.17.0** pins operator **v2.17.2**. The default image tag follows `Chart.yaml`'s `appVersion`. CRDs are copied byte-for-byte from [`deploy/crds` at v2.17.2](https://github.com/planetscale/vitess-operator/tree/v2.17.2/deploy/crds); RBAC capabilities and operator defaults come from the [same tagged deploy directory](https://github.com/planetscale/vitess-operator/tree/v2.17.2/deploy). Helm templates add release configuration and labels. Image tag overrides do not update CRDs or RBAC: validate all three together before changing the operator version.

## Chart snapshots

Each snapshot pins an exact upstream operator tag and its CRDs. Preparation in this repository does not mean a version has been published to the chart repository.

| Chart | Operator |
| --- | --- |
| 0.11.0 | v2.14.0 |
| 0.12.0 | v2.15.0 |
| 0.13.0 | v2.15.1 |
| 0.14.0 | v2.16.0 |
| 0.15.0 | v2.17.0 |
| 0.16.0 | v2.17.1 |
| 0.17.0 | v2.17.2 |

## Install

From a checkout of this repository:

```sh
helm lint charts/vitess-operator
helm upgrade --install vitess-operator ./charts/vitess-operator \
  --namespace vitess --create-namespace --wait
kubectl rollout status deployment/vitess-operator -n vitess
```

The installer needs permissions to create cluster-wide CRDs, PriorityClasses, and namespace-read RBAC as well as resources in every watched namespace. By default, the operator manages only the Helm release namespace. The namespace-read ClusterRole permits only `get` on explicitly watched namespaces; workload management uses a Role and RoleBinding in each watched namespace.

### Namespace scope and multiple installations

The default is explicit single-namespace operation:

```yaml
namespaceScope:
  mode: single
  namespaces: []
```

Install the operator and its `VitessCluster` resources in the same release namespace. `single` requires an empty namespace list. To manage selected namespaces, create them first and use:

```yaml
namespaceScope:
  mode: multiple
  namespaces: [database-a, database-b]
```

`multiple` requires a nonempty list of valid, unique Kubernetes namespace names. The release namespace is always included automatically because the operator reads its own pod through its namespaced cache when creating backup subcontrollers. It can also be listed explicitly once. The chart does not support watching all namespaces. `WATCH_NAMESPACE` is generated from this scope; setting it in either environment map fails rendering so cache and RBAC cannot diverge.

For example, run one single-namespace installation and another installation managing two databases:

```sh
helm upgrade --install operator ./charts/vitess-operator \
  --namespace database-single --create-namespace --wait

kubectl create namespace database-a
kubectl create namespace database-b
helm upgrade --install operator ./charts/vitess-operator \
  --namespace operator-multiple --create-namespace --skip-crds \
  --set namespaceScope.mode=multiple \
  --set 'namespaceScope.namespaces={database-a,database-b}' \
  --set priorityClass.useExisting=true --wait
```

Use **distinct operator release namespaces and disjoint effective watched namespace sets**. Upstream's leader-election lock has a fixed name, so only one operator installation can run in each operator namespace even with different release names. Do not let one installation watch another installation's operator namespace. The same release name can be used in different namespaces. Namespace management RoleBindings always target the operator account in its release namespace. Additional watched namespaces receive a same-named account and an upstream-limited backup-storage Role/RoleBinding; these accounts let forked backup subcontrollers run locally without the parent operator's management permissions. Chart-created accounts copy `serviceAccount.annotations`, including cloud identity annotations.

With `serviceAccount.create: false`, precreate `serviceAccount.name` in **every effective watched namespace**. The chart creates the RoleBindings but no accounts. Backup storage specifications with a custom `subcontroller.serviceAccountName` require you to provision that account and its permissions separately.

CRDs and default PriorityClasses are shared cluster resources. Install CRDs once, use `--skip-crds` for additional installations, and manage CRD upgrades explicitly. Let one release own shared PriorityClasses and set `priorityClass.useExisting=true` on additional releases. Keep the owning release installed while those classes are in use. Namespaces are never created by this chart; `--create-namespace` creates only the release namespace. Helm cannot detect overlaps with other installations, so check scope lists before deploying.

Follow upstream's [tagged getting-started documentation](https://github.com/planetscale/vitess-operator/tree/v2.17.2/docs) and [CRD API reference](https://github.com/planetscale/vitess-operator/blob/v2.17.2/docs/api.md) to configure a database, storage, credentials, and access. Use the [tagged compatibility table](https://github.com/planetscale/vitess-operator/blob/v2.17.2/README.md#compatibility) to choose Kubernetes and Vitess versions.

## Configuration

Pass a values file with `-f operator-values.yaml`. All options and defaults are in [values.yaml](values.yaml).

| Value | Default | Behavior |
| --- | --- | --- |
| `replicaCount` | `1` | Operator Deployment replicas. |
| `image.repository`, `image.tag` | `planetscale/vitess-operator`, empty | Empty tag uses `appVersion` (`v2.17.2`). |
| `image.pullPolicy`, `imagePullSecrets` | `IfNotPresent`, `[]` | Image pulling configuration. |
| `namespaceScope.mode`, `namespaceScope.namespaces` | `single`, `[]` | Watch the release namespace, or selected namespaces plus the release namespace in `multiple` mode. |
| `serviceAccount.create`, `serviceAccount.name` | `true`, `vitess-operator` | Create or reference an account in every effective watched namespace. An empty name uses the operator resource name when creating, or `default` when reusing. |
| `serviceAccount.annotations` | `{}` | Annotations on a chart-created service account. |
| `podSecurityContext` | `{}` | Pod-level fields such as `fsGroup`. |
| `securityContext` | `{}` | Operator container fields such as capabilities and `allowPrivilegeEscalation`. |
| `deployment.args` | `--logtostderr`, `-v=4` | Replaces the operator argument list. |
| `deployment.envVars` | `{}` | Named environment entries; entries override matching `defaultEnvVars` without duplicates; `WATCH_NAMESPACE` is reserved. |
| `deployment.defaultEnvVars` | See values | Downward API pod identity and `OPERATOR_NAME`; namespace scope is generated separately. |
| `labels`, `selectorLabels` | `{}`, `{}` | Extra common or Deployment selector labels; see label rules below. |
| `nameOverride`, `fullnameOverride` | Empty | Explicit naming changes; see upgrade cautions below. |
| `priorityClass.enabled`, `priorityClass.useExisting` | `true`, `false` | Control PriorityClass creation and the operator pod reference. |
| `resources` | Request `100m` CPU / `128Mi` memory; limit `512Mi` memory | Operator container resources. |
| `podAnnotations`, `nodeSelector`, `affinity`, `tolerations` | Empty | Pod scheduling and metadata. |

For example, reuse a service account and configure security at the correct levels:

```yaml
serviceAccount:
  create: false
  name: existing-vitess-operator
podSecurityContext:
  fsGroup: 2000
securityContext:
  allowPrivilegeEscalation: false
  capabilities:
    drop: [ALL]
deployment:
  envVars:
    OPERATOR_NAME:
      value: production-vitess-operator
labels:
  team: database
```

The management RoleBindings grant permissions to `existing-vitess-operator` in the release namespace; create that account in every watched namespace first for local backup subcontrollers. Environment values use Kubernetes `EnvVar` bodies (`value` or `valueFrom`), keyed by variable name. Arrays such as args, tolerations, and imagePullSecrets replace their defaults when overridden.

`labels` apply to chart-managed resources and operator pods, excluding the unmodified upstream CRDs. `selectorLabels` also apply to Deployment selectors and take precedence over matching custom `labels`. Chart-owned keys `helm.sh/chart`, `app.kubernetes.io/name`, `app.kubernetes.io/instance`, `app.kubernetes.io/version`, and `app.kubernetes.io/managed-by` are reserved; setting them in either map fails rendering. Changing `selectorLabels` after installation changes an immutable Deployment selector and requires deliberate Deployment recreation.

### PriorityClasses

By default the chart creates `vitess` (value `1000`) and `vitess-operator-control-plane` (value `5000`). These objects are cluster-wide and cannot be owned by multiple Helm releases. To share existing classes, set:

```yaml
priorityClass:
  enabled: true
  useExisting: true
  vitess:
    name: vitess
  vitessOperatorControlPlane:
    name: shared-operator-control-plane
```

With `enabled: true`, the operator pod references `vitessOperatorControlPlane.name` whether the chart creates the class or reuses it. With `enabled: false`, neither class is created and the operator pod omits `priorityClassName`; `useExisting` has no effect in that mode. Create the referenced class before installing with `useExisting: true`.

`vitess.name` changes the name of the class created by this chart. It does **not** change the priority class of operator-generated database workloads: upstream v2.17.2 defaults those workloads to `vitess`. Keep that shared class available, or set appropriate workload priority class fields in your `VitessCluster` specification using the upstream API. Disabling this chart's classes does not remove that workload requirement.

## Upgrade

Helm installs files in `crds/` on initial installation, but **does not upgrade CRDs during `helm upgrade`**. Review and apply the target chart's CRDs before upgrading the operator. From the target release checkout:

```sh
kubectl apply --server-side -f charts/vitess-operator/crds/
helm upgrade vitess-operator ./charts/vitess-operator \
  --namespace vitess -f operator-values.yaml --wait
```

If using a packaged chart, extract its `crds/` directory and apply that directory first. Review server-side ownership conflicts before resolving them; do not force ownership changes blindly. Inspect CRD `metadata.managedFields` when an apply conflicts. Helm 4 installations may already use the `helm` field manager; if the platform owner deliberately retains that management identity, applying with `--server-side --field-manager=helm` can preserve it. Reuse an existing manager only after reviewing ownership; do not blindly add `--force-conflicts`. Back up database resources and review upstream compatibility and release notes before an operator or schema upgrade. Helm uninstall does not delete CRDs or the custom resources stored through them.

For upgrades from 0.11.0 to 0.12.0:

- Operator and CRDs advance from v2.14.0 to v2.15.0. Apply the target CRDs before upgrading. Default Deployment name and selector stay unchanged.
- Remove `WATCH_NAMESPACE` entries from both environment maps, including copied old `defaultEnvVars`; use `namespaceScope` instead. The default remains the release namespace only.
- The installer now creates a narrowly scoped ClusterRole/ClusterRoleBinding for namespace reads and grants upstream HPA management within the watched namespaces. Multi-namespace installations also provision local backup identities.
- Review watched sets and existing account ownership before extending an installation to additional namespaces. Removing a watched namespace removes its chart-managed Roles, bindings, and accounts, and stops reconciliation there; migrate existing workloads and backups deliberately.

For upgrades from 0.10.0 to 0.11.0:

- The operator remains v2.14.0; all eight bundled CRDs now match that exact upstream tag. Apply them explicitly before upgrading.
- Duplicate PriorityClass manifests are removed. Existing default names and values remain. PriorityClass values are immutable; changing values requires planned deletion/recreation or a new class name. Switching existing Helm-owned classes to shared ownership needs a separate ownership migration: setting `useExisting` alone can cause Helm to delete previously managed classes.
- `securityContext` now correctly configures the container. Move pod-only fields (for example `fsGroup`) to `podSecurityContext`. Review existing values before upgrading.
- Default Deployment, Role, RoleBinding, and ServiceAccount names stay `vitess-operator`. Default selector identity remains the chart name plus Helm release name. `fullnameOverride` explicitly renames Deployment/Role/RoleBinding; `nameOverride` changes the base name and selector identity. The service account keeps its explicit `serviceAccount.name` unless that value is empty. PriorityClass names remain controlled independently. Existing installations that set previously ineffective overrides must remove them to preserve identity or plan resource/selector migration.
- Newly honored custom `selectorLabels` can also require Deployment recreation. Review a rendered diff before applying.

Chart and operator versions are independent. Chart-only fixes can keep `appVersion` unchanged, as 0.11.0 does. While chart versions remain `0.x`, each change to a stable upstream `appVersion` advances the chart minor version. Operator prereleases are packaged as corresponding chart prereleases, with `appVersion` pinned to that exact upstream prerelease. Do not infer the operator version from the chart version; inspect `Chart.yaml`.

## Local verification

From the repository root, run `ruby tests/render.rb`, `helm lint charts/vitess-operator`, and `helm package charts/vitess-operator --destination /tmp`. The Ruby tests use only its standard library and Helm. They cover resource identity, priority modes, security placement, environment precedence, service accounts, labels/naming, and SHA-256 fidelity of all eight CRDs to upstream v2.17.2, plus scope validation, cache/RBAC agreement, local backup identities, and cross-installation cluster resource uniqueness.
