#!/usr/bin/env bash
# tests/bootstrap/test_static.sh
# Static checks that need no Docker and no cluster. Safe to run anywhere (and in CI later).
set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=../../scripts/lib/common.sh
source "$SCRIPT_DIR/../../scripts/lib/common.sh"
ROOT="$(repo_root)"
cd "$ROOT" || exit 1

PASSED=0
FAILED=0
ok()  { log_ok "$1"; PASSED=$((PASSED + 1)); }
bad() { log_fail "$1"; FAILED=$((FAILED + 1)); }

# 1. Shell syntax
while IFS= read -r f; do
  if bash -n "$f" 2>/dev/null; then ok "syntax ok: $f"; else bad "syntax error: $f"; fi
done < <(find scripts tests -name '*.sh' -type f | sort)

# 2. Scripts are executable
while IFS= read -r f; do
  if [[ -x "$f" ]]; then ok "executable: $f"; else bad "not executable (chmod +x): $f"; fi
done < <(find scripts tests -name '*.sh' -type f ! -path 'scripts/lib/*' | sort)

# 3. No CRLF line endings (breaks bash: 'bad interpreter: /usr/bin/env: bash\r')
crlf="$(grep -rIl $'\r' --exclude-dir=.venv --exclude-dir=__pycache__ --exclude-dir='*.egg-info' scripts tests deploy app Makefile versions.env 2>/dev/null || true)"
if [[ -z "$crlf" ]]; then ok "no CRLF line endings"; else bad "CRLF line endings in: $crlf"; fi

# 4. versions.env
# shellcheck source=/dev/null
source "$ROOT/versions.env"
for var in K3D_VERSION KUBECTL_VERSION HELM_VERSION; do
  val="${!var:-}"
  if [[ "$val" =~ ^v[0-9]+\.[0-9]+\.[0-9]+$ ]]; then ok "$var=$val"; else bad "$var is missing or not vX.Y.Z (got '$val')"; fi
done
if [[ "${SMOKE_IMAGE:-}" == */*:* ]]; then ok "SMOKE_IMAGE=$SMOKE_IMAGE"; else bad "SMOKE_IMAGE must look like repo/name:tag"; fi

# 5. cluster.yaml
CFG="deploy/k3d/cluster.yaml"
if grep -q '^apiVersion: k3d.io/v1alpha5$' "$CFG"; then ok "$CFG uses k3d.io/v1alpha5"; else bad "$CFG apiVersion is not k3d.io/v1alpha5"; fi
image="$(k3s_image_from_config "$CFG")"
if [[ "$image" =~ ^rancher/k3s:v[0-9]+\.[0-9]+\.[0-9]+-k3s[0-9]+$ ]]; then ok "k3s image pinned: $image"; else bad "k3s image not pinned as rancher/k3s:vX.Y.Z-k3sN (got '$image')"; fi
name="$(cluster_name_from_config "$CFG")"
if [[ "$name" == "polaris" ]]; then ok "cluster name: $name"; else bad "cluster name should be 'polaris' (got '$name')"; fi

# 6. Kubernetes version-skew policy: kubectl within one minor of the cluster
if [[ -n "$image" ]]; then
  k3s_minor="$(k3s_minor_from_image "$image")"
  kubectl_minor="$(semver_minor "$KUBECTL_VERSION")"
  d=$((k3s_minor - kubectl_minor)); d=${d#-}
  if [[ "$d" -le 1 ]]; then ok "kubectl 1.$kubectl_minor is within one minor of cluster 1.$k3s_minor"; else bad "kubectl 1.$kubectl_minor vs cluster 1.$k3s_minor violates version skew policy"; fi
fi

# 7. Smoke manifest and script agree on the in-cluster image reference
reg_name="$(awk '/create:/{f=1} f && /name:/{print $2; exit}' deploy/k3d/cluster.yaml)"
ref="$(grep -oE "${reg_name//./\\.}:5000/[^\" ]+" deploy/k8s-smoke/whoami.yaml | head -n1)"
if [[ -n "$reg_name" && -n "$ref" ]] && grep -q "CLUSTER_REF=\"$ref\"" scripts/bootstrap/smoke-test.sh; then
  ok "smoke manifest and script use the registry name from cluster.yaml ($ref)"
else
  bad "smoke image ref ('$ref') must start with the registry name from cluster.yaml ('$reg_name') and match CLUSTER_REF in smoke-test.sh"
fi

# 8. Host ports: parsed from cluster.yaml, numeric, and no duplicates
ingress_port="$(host_port_for deploy/k3d/cluster.yaml 80)"
if [[ "$ingress_port" =~ ^[0-9]+$ ]]; then ok "ingress host port read from cluster.yaml: $ingress_port"; else bad "cannot read the host port mapped to container port 80 from cluster.yaml (got '$ingress_port')"; fi
ports="$(host_ports_from_config deploy/k3d/cluster.yaml)"
dupes="$(sort <<<"$ports" | uniq -d)"
if [[ -n "$ports" && -z "$dupes" ]]; then ok "host ports are unique: $(tr '\n' ' ' <<<"$ports")"; else bad "host ports missing or duplicated in cluster.yaml: '$ports'"; fi

# 9. Documentation does not contradict the configuration (stale versions/ports)
k3s_min="1.$(k3s_minor_from_image "$(k3s_image_from_config deploy/k3d/cluster.yaml)")"
stale="$(grep -rnE "localhost:(8080|8443)\b" README.md docs scripts deploy 2>/dev/null | grep -v 'docs/troubleshooting.md' || true)"
if [[ -z "$stale" ]]; then ok "no stale localhost:8080/8443 references (cluster is on $k3s_min, ports from cluster.yaml)"; else bad "stale port references: $stale"; fi

# 10. Python requirements are pinned exactly (== or an include of another requirements file)
for req in app/ai_service/requirements.txt app/ai_service/requirements-dev.txt; do
  if [[ ! -f "$req" ]]; then bad "missing $req"; continue; fi
  loose="$(grep -vE '^\s*(#|$)' "$req" | grep -vE '^-r ' | grep -vE '^[A-Za-z0-9._-]+==[A-Za-z0-9.+!_-]+\s*$' || true)"
  if [[ -z "$loose" ]]; then ok "exactly pinned: $req"; else bad "not exactly pinned in $req: $loose"; fi
done

# 11. No obvious secrets or local cluster credentials committed
if grep -rIEl 'BEGIN (RSA |EC |OPENSSH )?PRIVATE KEY|AKIA[0-9A-Z]{16}|ghp_[A-Za-z0-9]{36}' . --exclude-dir=.git --exclude-dir=.venv --exclude-dir=__pycache__ --exclude-dir='*.egg-info' --exclude=test_static.sh 2>/dev/null | grep -q .; then
  bad "secret-looking string found in repository"
else
  ok "no secret-looking strings found"
fi

# 12. Phase 3: pinned values for the image build and the scanner
if [[ "${PYTHON_BASE_TAG:-}" =~ ^3\.12-slim-[a-z]+$ ]]; then ok "PYTHON_BASE_TAG=$PYTHON_BASE_TAG (Debian release named, no floating tag)"; else bad "PYTHON_BASE_TAG must look like 3.12-slim-<debian codename> (got '${PYTHON_BASE_TAG:-}')"; fi
for var in PYTHON_BASE_DIGEST TRIVY_IMAGE_DIGEST; do
  val="${!var-unset}"
  if [[ "$val" == "unset" ]]; then bad "$var is missing from versions.env (it may be empty, but it must exist)"
  elif [[ -z "$val" || "$val" =~ ^sha256:[0-9a-f]{64}$ ]]; then ok "$var is empty or a sha256 digest"
  else bad "$var must be empty or sha256:<64 hex characters> (got '$val')"; fi
done
if [[ "${TRIVY_VERSION:-}" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]]; then ok "TRIVY_VERSION=$TRIVY_VERSION"; else bad "TRIVY_VERSION must be X.Y.Z without a leading v (got '${TRIVY_VERSION:-}')"; fi
case "${TRIVY_VERSION:-}" in
  0.69.4|0.69.5|0.69.6) bad "TRIVY_VERSION=$TRIVY_VERSION is a known malicious release (GHSA-69fq-xp46-6x23)" ;;
  *) ok "TRIVY_VERSION is not one of the known malicious releases (0.69.4, 0.69.5, 0.69.6)" ;;
esac

# 13. Dockerfile: the default base image matches versions.env, no floating tags
DF="app/ai_service/Dockerfile"
if [[ ! -f "$DF" ]]; then
  bad "missing $DF"
else
  df_base="$(sed -n 's/^ARG PYTHON_IMAGE=//p' "$DF" | head -n1)"
  if [[ "$df_base" == "python:${PYTHON_BASE_TAG:-}" ]]; then ok "Dockerfile default base image matches versions.env ($df_base)"; else bad "Dockerfile ARG PYTHON_IMAGE ('$df_base') must equal python:PYTHON_BASE_TAG from versions.env ('python:${PYTHON_BASE_TAG:-}')"; fi

  bad_from="$(grep -E '^FROM ' "$DF" | grep -vE '^FROM \$\{PYTHON_IMAGE\}( AS [a-z]+)?$' || true)"
  if [[ -z "$bad_from" ]]; then ok "every FROM in the Dockerfile uses the pinned PYTHON_IMAGE argument"; else bad "FROM lines that do not use \${PYTHON_IMAGE}: $bad_from"; fi

  if grep -rnE ':latest\b' "$DF" scripts/build/image.sh >/dev/null 2>&1; then bad "a ':latest' tag is used in the Dockerfile or the image script"; else ok "no ':latest' tag in the Dockerfile or the image script"; fi

  last_user="$(grep -E '^USER ' "$DF" | tail -n1 | awk '{print $2}')"
  if [[ "$last_user" =~ ^[0-9]+(:[0-9]+)?$ && "${last_user%%:*}" != "0" ]]; then ok "the image runs as a numeric non-root user (USER $last_user)"; else bad "the last USER in the Dockerfile must be a numeric non-root id (got '$last_user')"; fi

  if grep -qE '^HEALTHCHECK ' "$DF"; then ok "the Dockerfile defines a HEALTHCHECK"; else bad "the Dockerfile has no HEALTHCHECK"; fi

  if grep -nE 'curl[^|]*\|[[:space:]]*(ba)?sh|^ADD https?://|\bsudo\b|--privileged' "$DF" >/dev/null 2>&1; then bad "the Dockerfile pipes a download into a shell, uses ADD from a URL, sudo or --privileged"; else ok "no curl|sh, remote ADD, sudo or --privileged in the Dockerfile"; fi
fi

# 14. .dockerignore keeps local state and secrets out of the build context
DI="app/ai_service/.dockerignore"
if [[ -f "$DI" ]] && grep -qxF '.venv' "$DI" && grep -qxF 'tests' "$DI" && grep -qxF '.env' "$DI"; then
  ok ".dockerignore excludes .venv, tests and .env"
else
  bad "$DI must exist and exclude .venv, tests and .env"
fi

# 15. Phase 4: the Kubernetes manifests all exist
KDIR="deploy/k8s/ai-service"
for f in namespace.yaml configmap.yaml deployment.yaml service.yaml ingress.yaml poddisruptionbudget.yaml networkpolicy.yaml; do
  if [[ -f "$KDIR/$f" ]]; then ok "$KDIR/$f exists"; else bad "missing $KDIR/$f"; fi
done

# 16. deployment.yaml still carries the placeholder image (never a resolved tag, never :latest)
DEP="$KDIR/deployment.yaml"
if [[ -f "$DEP" ]]; then
  if grep -q '__AI_SERVICE_IMAGE__' "$DEP"; then ok "deployment.yaml uses the __AI_SERVICE_IMAGE__ placeholder"; else bad "deployment.yaml must reference the __AI_SERVICE_IMAGE__ placeholder, substituted by scripts/deploy/app.sh"; fi
  if grep -qE ':latest\b' "$DEP"; then bad "deployment.yaml uses a ':latest' tag"; else ok "no ':latest' tag in deployment.yaml"; fi

  # 17. Pod-level and container-level hardening matches the Phase 3 run restrictions
  for needle in 'runAsNonRoot: true' 'runAsUser: 10001' 'readOnlyRootFilesystem: true' 'allowPrivilegeEscalation: false' 'drop: \["ALL"\]'; do
    if grep -qE -- "$needle" "$DEP"; then ok "deployment.yaml sets $needle"; else bad "deployment.yaml is missing '$needle'"; fi
  done

  # 18. Probes point at the Phase 3 endpoints
  if grep -A2 'livenessProbe' "$DEP" | grep -q 'path: /healthz'; then ok "livenessProbe uses /healthz"; else bad "livenessProbe must use /healthz"; fi
  if grep -A2 'readinessProbe' "$DEP" | grep -q 'path: /readyz'; then ok "readinessProbe uses /readyz"; else bad "readinessProbe must use /readyz"; fi

  # 19. Resource limits are declared (values are a documented estimate, not enforced here)
  if grep -q 'limits:' "$DEP" && grep -A3 'limits:' "$DEP" | grep -q 'memory:' && grep -A3 'limits:' "$DEP" | grep -q 'cpu:'; then
    ok "deployment.yaml declares resources.limits (memory and cpu)"
  else
    bad "deployment.yaml must declare resources.limits.memory and resources.limits.cpu"
  fi
else
  bad "cannot check deployment.yaml hardening: file is missing"
fi

# 20. namespace.yaml enforces the "restricted" Pod Security Standard
NS="$KDIR/namespace.yaml"
if [[ -f "$NS" ]] && grep -q 'pod-security.kubernetes.io/enforce: restricted' "$NS"; then
  ok "namespace.yaml enforces the restricted Pod Security Standard"
else
  bad "$NS must set pod-security.kubernetes.io/enforce: restricted"
fi

# 21. ingress.yaml uses Traefik and does not collide with the Phase 1 smoke test's host
ING="$KDIR/ingress.yaml"
if [[ -f "$ING" ]] && grep -q 'ingressClassName: traefik' "$ING"; then ok "ingress.yaml uses ingressClassName: traefik"; else bad "$ING must set ingressClassName: traefik"; fi
if [[ -f "$ING" ]] && grep -q 'host: whoami.localhost' "$ING"; then bad "$ING must not reuse whoami.localhost (Phase 1 smoke test)"; else ok "ingress.yaml host does not collide with the Phase 1 smoke test"; fi

# 22. scripts/deploy/app.sh and the manifests agree on the namespace
NS_FROM_SCRIPT="$(awk -F'"' '/^NAMESPACE="/{print $2; exit}' scripts/deploy/app.sh)"
ns_mismatch=""
for f in "$KDIR"/configmap.yaml "$KDIR"/deployment.yaml "$KDIR"/service.yaml "$KDIR"/ingress.yaml "$KDIR"/poddisruptionbudget.yaml "$KDIR"/networkpolicy.yaml; do
  [[ -f "$f" ]] || continue
  grep -q "namespace: $NS_FROM_SCRIPT" "$f" || ns_mismatch="$ns_mismatch $f"
done
if [[ -n "$NS_FROM_SCRIPT" && -z "$ns_mismatch" ]]; then
  ok "scripts/deploy/app.sh and every manifest use the same namespace ($NS_FROM_SCRIPT)"
else
  bad "namespace mismatch between scripts/deploy/app.sh ('$NS_FROM_SCRIPT') and:$ns_mismatch"
fi

# ---- Phase 5: Helm chart (helm/ai-platform) -------------------------------------------------
HDIR="helm/ai-platform"

# 23. Chart.yaml and every expected template file exist
if [[ -f "$HDIR/Chart.yaml" ]]; then ok "$HDIR/Chart.yaml exists"; else bad "$HDIR/Chart.yaml is missing"; fi
for f in _helpers.tpl namespace.yaml configmap.yaml rollout.yaml service.yaml ingress.yaml poddisruptionbudget.yaml networkpolicy.yaml NOTES.txt; do
  if [[ -f "$HDIR/templates/$f" ]]; then ok "$HDIR/templates/$f exists"; else bad "$HDIR/templates/$f is missing"; fi
done

# 24. values.yaml and one values-<env>.yaml per environment exist
for f in values.yaml values-dev.yaml values-staging.yaml values-prod.yaml; do
  if [[ -f "$HDIR/$f" ]]; then ok "$HDIR/$f exists"; else bad "$HDIR/$f is missing"; fi
done

# 25. every values-<env>.yaml is valid YAML and sets namespace/environment/ingress.host
if have python3; then
  for env in dev staging prod; do
    vf="$HDIR/values-$env.yaml"
    [[ -f "$vf" ]] || continue
    if python3 -c "
import sys, yaml
d = yaml.safe_load(open('$vf')) or {}
env, ns, host = d.get('environment'), d.get('namespace'), (d.get('ingress') or {}).get('host')
assert env == '$env', f'environment must be \'$env\', got {env!r}'
assert ns == 'polaris-$env', f'namespace must be \'polaris-$env\', got {ns!r}'
assert host, 'ingress.host must be set'
" 2>/tmp/helm_values_check.err; then
      ok "$vf sets environment=$env, namespace=polaris-$env, ingress.host"
    else
      bad "$vf: $(cat /tmp/helm_values_check.err)"
    fi
  done
else
  bad "python3 not found: cannot validate $HDIR/values-*.yaml"
fi

# 26. the three ingress hosts (dev/staging/prod) are distinct from each other and from Phase 1's whoami.localhost
if have python3; then
  hosts="$(python3 -c "
import yaml
for env in ('dev', 'staging', 'prod'):
    d = yaml.safe_load(open(f'$HDIR/values-{env}.yaml')) or {}
    print((d.get('ingress') or {}).get('host', ''))
")"
  n_distinct="$(sort -u <<<"$hosts" | grep -c .)"
  if [[ "$n_distinct" -eq 3 ]] && ! grep -qx 'whoami.localhost' <<<"$hosts"; then
    ok "dev/staging/prod ingress hosts are distinct and do not collide with whoami.localhost"
  else
    bad "ingress hosts must be three distinct values, none equal to whoami.localhost (got: $(tr '\n' ' ' <<<"$hosts"))"
  fi
fi

# 27. no hardcoded namespace/environment inside templates/ (everything must come from values, unlike Phase 4's raw YAML)
if grep -rEl 'namespace: polaris-(dev|staging|prod)' "$HDIR/templates" >/dev/null 2>&1; then
  bad "a template under $HDIR/templates hardcodes a namespace instead of using {{ include \"ai-platform.namespace\" . }}"
else
  ok "no template under $HDIR/templates hardcodes a namespace"
fi

# 28. the ai-service pod template never hardcodes an image reference (must come from values, no
# 'latest') -- rollout.yaml since Phase 18 (ADR-39), deployment.yaml before it
DTPL="$HDIR/templates/rollout.yaml"
if [[ -f "$DTPL" ]] && grep -qE 'image:\s*"?[a-zA-Z0-9.]+/.*:(latest)?"?\s*$' "$DTPL"; then
  bad "$DTPL must not hardcode an image reference or use :latest"
elif [[ -f "$DTPL" ]]; then
  ok "$DTPL takes its image from values (image.repository/image.tag), no :latest"
else
  bad "$DTPL is missing: cannot check its image reference"
fi

# 29. the ai-service pod template still carries the Phase 3/4 hardening fields, now as template lines
if [[ -f "$DTPL" ]] \
  && grep -q 'runAsNonRoot: true' "$DTPL" \
  && grep -q 'runAsUser: 10001' "$DTPL" \
  && grep -q 'readOnlyRootFilesystem: true' "$DTPL" \
  && grep -q 'drop: \["ALL"\]' "$DTPL"; then
  ok "$DTPL keeps the Phase 3/4 securityContext hardening fields"
else
  bad "$DTPL is missing one or more of: runAsNonRoot, runAsUser: 10001, readOnlyRootFilesystem, capabilities.drop: [ALL]"
fi

# 30. scripts/deploy/helm.sh and the chart agree on the registry image repository pattern
# shellcheck disable=SC2016
if grep -q 'CLUSTER_REPO="\$REG_NAME:5000/\$IMAGE_REPO"' scripts/deploy/helm.sh \
  && grep -q 'IMAGE_REPO="polaris/ai-service"' scripts/deploy/helm.sh; then
  ok "scripts/deploy/helm.sh computes the same registry image repository pattern as scripts/deploy/app.sh"
else
  bad "scripts/deploy/helm.sh's image repository computation changed unexpectedly"
fi

# ---- Phase 6: CI pipeline (.github/workflows/ci.yml, scripts/ci/) --------------------------

# 31. versions.env: Phase 6 tool pins exist and are in the right shape
for var in GITLEAKS_VERSION ACTIONLINT_VERSION; do
  val="${!var:-}"
  if [[ "$val" =~ ^v[0-9]+\.[0-9]+\.[0-9]+$ ]]; then ok "$var=$val"; else bad "$var is missing or not vX.Y.Z (got '$val')"; fi
done
for var in PIP_AUDIT_VERSION YAMLLINT_VERSION; do
  val="${!var:-}"
  if [[ "$val" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]]; then ok "$var=$val"; else bad "$var is missing or not X.Y.Z without a leading v (got '$val')"; fi
done

# 32. install-tools.sh knows how to install the two new tools, and doctor.sh checks for them
if grep -q 'install_gitleaks' scripts/bootstrap/install-tools.sh && grep -q 'install_actionlint' scripts/bootstrap/install-tools.sh; then
  ok "scripts/bootstrap/install-tools.sh installs gitleaks and actionlint"
else
  bad "scripts/bootstrap/install-tools.sh must define install_gitleaks and install_actionlint"
fi
if grep -qE 'for t in k3d kubectl helm gitleaks actionlint' scripts/bootstrap/doctor.sh; then
  ok "doctor.sh checks gitleaks and actionlint alongside k3d/kubectl/helm"
else
  bad "doctor.sh's tool-version loop must include gitleaks and actionlint"
fi

# 33. scripts/ci/*.sh exist (executability and shell syntax are already covered by checks 1-2)
for f in secrets-scan.sh deps-audit.sh workflow-lint.sh; do
  if [[ -f "scripts/ci/$f" ]]; then ok "scripts/ci/$f exists"; else bad "missing scripts/ci/$f"; fi
done

# 34. .yamllint.yml exists and relaxes line-length (GitHub Actions YAML routinely exceeds 80 cols)
if [[ -f .yamllint.yml ]] && grep -q 'line-length' .yamllint.yml; then
  ok ".yamllint.yml exists and configures line-length"
else
  bad ".yamllint.yml must exist and configure the line-length rule"
fi

# 35. .venv-ci (the throwaway venv scripts/ci/*.sh create) is gitignored.
# Accepts both the unanchored form (.venv-ci/) and the root-anchored form
# (/.venv-ci/) — the latter is what Phase 6's .gitignore fix uses, to avoid
# the same unanchored-pattern bug that once hid scripts/build/image.sh.
if grep -qxE '/?\.venv-ci/' .gitignore; then ok ".venv-ci/ is gitignored"; else bad ".gitignore must exclude .venv-ci/"; fi

# 36. scripts/build/image.sh gained a publish subcommand (GHCR) without touching push (local registry)
if grep -q 'cmd_publish' scripts/build/image.sh && grep -q 'publish) cmd_publish' scripts/build/image.sh; then
  ok "scripts/build/image.sh dispatches 'publish' to cmd_publish"
else
  bad "scripts/build/image.sh must add a 'publish' subcommand (cmd_publish)"
fi
if grep -q 'cmd_push' scripts/build/image.sh && grep -q 'REGISTRY_HOST' scripts/build/image.sh; then
  ok "scripts/build/image.sh still pushes to the local registry unchanged (cmd_push/REGISTRY_HOST)"
else
  bad "scripts/build/image.sh's existing local-registry push (cmd_push) must be unchanged"
fi
if grep -q "tr '\[:upper:\]' '\[:lower:\]'" scripts/build/image.sh; then
  ok "scripts/build/image.sh lowercases the GHCR owner/repo (GHCR requires a lowercase path)"
else
  bad "scripts/build/image.sh's cmd_publish must lowercase the owner/repo before building the GHCR image ref"
fi

# 37. Makefile: new Phase 6 targets exist and route to the right script
for tgt in ci-secrets-scan ci-deps-audit ci-workflow-lint ci-verify image-publish; do
  if grep -qE "^${tgt}:" Makefile; then ok "Makefile target: $tgt"; else bad "Makefile is missing target: $tgt"; fi
done
# shellcheck disable=SC2016
if grep -q 'install-tools.sh \$(ARGS)' Makefile; then
  ok "make tools-install passes through ARGS (for --only gitleaks / --only actionlint)"
else
  bad "Makefile's tools-install target must pass \$(ARGS) to install-tools.sh"
fi
if grep -q 'scripts/ci/\*\.sh' Makefile; then
  ok "make lint shellchecks scripts/ci/*.sh too"
else
  bad "Makefile's lint target must include scripts/ci/*.sh"
fi

# 38. .github/workflows/ci.yml exists and is valid YAML
WF=".github/workflows/ci.yml"
if [[ -f "$WF" ]]; then
  ok "$WF exists"
  if have python3 && python3 -c "import yaml; yaml.safe_load(open('$WF'))" 2>/tmp/ci_yaml_check.err; then
    ok "$WF is valid YAML"
  else
    bad "$WF is not valid YAML: $(cat /tmp/ci_yaml_check.err 2>/dev/null)"
  fi
else
  bad "missing $WF"
fi

# 39. The workflow defines every job the pipeline is supposed to have, and nothing scope-creeps
# into Phase 7/8/18 (gitops commit, Argo CD, canary, post-deploy verification). Phase 15 session 2
# (ADR-35) is now the one deliberate, legitimate exception to this guard's original "no cosign
# either" list — signing moved from "a later phase" to "this one" — so `cosign` was removed from
# the forbidden pattern below in that same commit, not loosened casually: everything else
# (GitOps/Argo/canary) remains exactly as out-of-scope for this single-repo CI file as it always
# was, and still fails this check if it ever shows up here.
# 2026-12-22: second deliberate exception, and only for one step. Since Phase 18 the chart renders
# Rollout/AnalysisTemplate objects, so the ephemeral cluster needs their CRDs before the deploy.
# The step name and `make rollout-install` are allowed; canary logic in CI is still out of scope.
if [[ -f "$WF" ]]; then
  for job in lint-and-test secrets-scan deps-audit workflow-lint build-scan-deploy publish; do
    if grep -qE "^  ${job}:" "$WF"; then ok "$WF defines job: $job"; else bad "$WF is missing job: $job"; fi
  done
  # Comment lines may legitimately explain what is deliberately NOT here (see the file header);
  # only real content (job/step definitions) counts as scope creep.
  out_of_scope="$(grep -vE '^\s*#' "$WF" | grep -vE '^      - name: Install the Argo Rollouts controller$' | grep -inE 'argo-?cd|argo ?rollouts|gitops|sealed-?secret' || true)"
  if [[ -z "$out_of_scope" ]]; then
    ok "$WF stays inside Phase 6+15's scope (no GitOps/Argo/canary references)"
  else
    bad "$WF references something out of scope (belongs to a later phase): $out_of_scope"
  fi
fi

# 40. publish only runs on a push to main, and only after build-scan-deploy
if [[ -f "$WF" ]]; then
  if grep -A3 "^  publish:" "$WF" | grep -q "needs: \[build-scan-deploy\]"; then
    ok "publish job needs build-scan-deploy"
  else
    bad "publish job must declare 'needs: [build-scan-deploy]'"
  fi
  if grep -A8 "^  publish:" "$WF" | grep -q "refs/heads/main"; then
    ok "publish job is gated to the main branch"
  else
    bad "publish job must be gated with an 'if' on refs/heads/main"
  fi
fi

# 41. Every heavy/scoped step in the workflow calls a make target that also exists locally —
# nothing here is logic that only runs in CI and was never run or reviewed locally.
if [[ -f "$WF" ]]; then
  missing=""
  for tgt in lint test app-install app-check ci-secrets-scan ci-deps-audit ci-workflow-lint \
    tools-install cluster-up image-build image-check image-scan image-sbom image-push \
    helm-lint helm-apply-dev helm-smoke-dev cluster-down image-publish; do
    grep -qE "make ${tgt}\b" "$WF" || missing="$missing $tgt"
  done
  if [[ -z "$missing" ]]; then
    ok "every Phase 6 workflow step calls a make target that also exists for local use"
  else
    bad "$WF is missing a call to these make targets, or the target no longer exists:$missing"
  fi
fi

# --- Phase 7: post-deploy verification (scripts/verify/post-deploy.sh) -------------------------

# 42. scripts/verify/post-deploy.sh exists (syntax/executable already covered by checks 1-2)
VERIFY_SCRIPT="scripts/verify/post-deploy.sh"
if [[ -f "$VERIFY_SCRIPT" ]]; then ok "$VERIFY_SCRIPT exists"; else bad "$VERIFY_SCRIPT is missing"; fi

# 43. it implements all six checks the Phase 7 roadmap line names: rollout, health, readyz,
# a real AI answer, logs, metrics
if [[ -f "$VERIFY_SCRIPT" ]]; then
  missing=""
  for fn in check_rollout check_health check_ready check_ai_answer check_logs check_metrics; do
    grep -q "^${fn}()" "$VERIFY_SCRIPT" || missing="$missing $fn"
  done
  if [[ -z "$missing" ]]; then
    ok "$VERIFY_SCRIPT implements rollout, health, readyz, ai-answer, logs and metrics checks"
  else
    bad "$VERIFY_SCRIPT is missing checks:$missing"
  fi
fi

# 44. main() actually calls all six, not just defines them
if [[ -f "$VERIFY_SCRIPT" ]]; then
  main_body="$(awk '/^main\(\)/,/^}/' "$VERIFY_SCRIPT")"
  missing=""
  for fn in check_rollout check_health check_ready check_ai_answer check_logs check_metrics; do
    grep -q "$fn" <<<"$main_body" || missing="$missing $fn"
  done
  if [[ -z "$missing" ]]; then
    ok "main() calls all six checks"
  else
    bad "$VERIFY_SCRIPT defines but main() never calls:$missing"
  fi
fi

# 45. the AI-answer check looks at the actual answer content, not just that the envelope has the
# right keys (that weaker check already exists in Phase 5's helm.sh smoke)
if [[ -f "$VERIFY_SCRIPT" ]] && grep -q '\.response | length > 0' "$VERIFY_SCRIPT"; then
  ok "$VERIFY_SCRIPT checks that response.response is non-empty, not just present"
else
  bad "$VERIFY_SCRIPT must assert the AI answer itself is non-empty, not only that the field exists"
fi

# 46. the metrics check is advisory: it must never be able to fail the whole verification by
# itself, since there is no Prometheus/threshold-based analysis until Phase 9/10/18
if [[ -f "$VERIFY_SCRIPT" ]]; then
  metrics_body="$(awk '/^check_metrics\(\)/,/^}/' "$VERIFY_SCRIPT")"
  if grep -q 'record_warn' <<<"$metrics_body" && ! grep -q 'record_fail' <<<"$metrics_body"; then
    ok "check_metrics is advisory (record_warn only, never record_fail)"
  else
    bad "check_metrics must only ever record_warn, never record_fail — it has no threshold to judge against yet"
  fi
fi

# 47. every other check reports through record_pass/record_fail instead of calling die() itself,
# so one run can report every problem instead of stopping at the first (unlike helm.sh's smoke)
if [[ -f "$VERIFY_SCRIPT" ]]; then
  die_in_checks="$(awk '/^check_/{f=1} /^main\(\)/{f=0} f' "$VERIFY_SCRIPT" | grep -c '\bdie\b' || true)"
  if [[ "$die_in_checks" -eq 0 ]]; then
    ok "individual checks never call die() — all six always run, and all failures are reported together"
  else
    bad "a check_* function calls die() directly, which would stop the script before every check has run"
  fi
fi

# 48. Makefile: verify-dev/staging/prod exist and route to the right script and environment
for env in dev staging prod; do
  if grep -qE "^verify-${env}:" Makefile && grep -A1 "^verify-${env}:" Makefile | grep -q "post-deploy.sh ${env}"; then
    ok "Makefile target: verify-$env"
  else
    bad "Makefile is missing verify-$env, or it does not call post-deploy.sh $env"
  fi
done

# 49. make lint shellchecks scripts/verify/*.sh too
if grep -q 'scripts/verify/\*\.sh' Makefile; then
  ok "make lint shellchecks scripts/verify/*.sh too"
else
  bad "Makefile's lint target must include scripts/verify/*.sh"
fi

# 50. the ai-service pod template carries a checksum/config annotation derived from
# configmap.yaml, so a ConfigMap-only value change (e.g. `helm upgrade --set config.X=...`)
# forces a new rollout instead of silently leaving the running pods on their old environment.
# Discovered missing during Phase 7's first real deliberate-failure test (all six verify checks
# kept passing because no pod ever restarted) -- see ADR-25 and docs/troubleshooting.md. Still
# rollout.yaml's job since Phase 18 (ADR-39) converted this resource from Deployment to Rollout.
if [[ -f "$DTPL" ]] \
  && grep -q 'checksum/config:' "$DTPL" \
  && grep -q 'configmap.yaml' "$DTPL" \
  && grep -q 'sha256sum' "$DTPL"; then
  ok "$DTPL carries a checksum/config annotation derived from configmap.yaml"
else
  bad "$DTPL must annotate its pod template with a checksum/config hash of configmap.yaml (see ADR-25), or a ConfigMap-only change never triggers a rollout"
fi

# --- Phase 8: GitOps with Argo CD (scripts/bootstrap/argocd.sh, scripts/gitops/*.sh) -----------
# polaris-gitops itself (ADR-08's repo split) is a *separate* repository, not part of this
# checkout, so it cannot be statically tested here the way everything else in this file is —
# checks 62-63 below validate a local sibling checkout only when one happens to be present, the
# same best-effort pattern check 40-41 already use for an optional file.

ARGOCD_SCRIPT="scripts/bootstrap/argocd.sh"

# 51. versions.env: ARGOCD_VERSION is vX.Y.Z and ARGOCD_INSTALL_SHA256 is a real sha256 digest
if [[ "${ARGOCD_VERSION:-}" =~ ^v[0-9]+\.[0-9]+\.[0-9]+$ ]]; then ok "ARGOCD_VERSION=$ARGOCD_VERSION"; else bad "ARGOCD_VERSION is missing or not vX.Y.Z (got '${ARGOCD_VERSION:-}')"; fi
if [[ "${ARGOCD_INSTALL_SHA256:-}" =~ ^[0-9a-f]{64}$ ]]; then ok "ARGOCD_INSTALL_SHA256 is a 64-character sha256 digest"; else bad "ARGOCD_INSTALL_SHA256 must be a sha256 digest, 64 hex characters, no 'sha256:' prefix (got '${ARGOCD_INSTALL_SHA256:-}')"; fi

# 52. scripts/bootstrap/argocd.sh exists and implements all four subcommands the make targets need
# (syntax/executable already covered by checks 1-2, which sweep scripts/ recursively)
if [[ -f "$ARGOCD_SCRIPT" ]]; then
  ok "$ARGOCD_SCRIPT exists"
  missing=""
  for fn in cmd_install cmd_status cmd_password cmd_uninstall; do
    grep -q "^${fn}()" "$ARGOCD_SCRIPT" || missing="$missing $fn"
  done
  if [[ -z "$missing" ]]; then
    ok "$ARGOCD_SCRIPT implements install, status, password and uninstall"
  else
    bad "$ARGOCD_SCRIPT is missing:$missing"
  fi
  dispatch="$(awk '/^CMD=/,0' "$ARGOCD_SCRIPT")"
  missing=""
  for fn in cmd_install cmd_status cmd_password cmd_uninstall; do
    grep -q "$fn" <<<"$dispatch" || missing="$missing $fn"
  done
  if [[ -z "$missing" ]]; then
    ok "$ARGOCD_SCRIPT's dispatch actually calls all four subcommands"
  else
    bad "$ARGOCD_SCRIPT defines but never dispatches to:$missing"
  fi
else
  bad "$ARGOCD_SCRIPT is missing"
fi

# 53. argocd.sh's rollout-wait lists match what the pinned manifest actually creates: 6
# Deployments and 1 StatefulSet, confirmed for real by downloading manifests/install.yaml for
# ARGOCD_VERSION and parsing it with Python's yaml.safe_load_all in the sandbox (docs/adr/
# README.md ADR-26). A textual pin, not a live check -- it catches the list silently drifting
# out of sync with the comment above it, not a real future Argo CD release adding a workload.
if [[ -f "$ARGOCD_SCRIPT" ]]; then
  expected_deploy='DEPLOYMENTS=(argocd-applicationset-controller argocd-dex-server argocd-notifications-controller argocd-redis argocd-repo-server argocd-server)'
  expected_sts='STATEFULSETS=(argocd-application-controller)'
  actual_deploy="$(grep '^DEPLOYMENTS=' "$ARGOCD_SCRIPT" || true)"
  actual_sts="$(grep '^STATEFULSETS=' "$ARGOCD_SCRIPT" || true)"
  if [[ "$actual_deploy" == "$expected_deploy" && "$actual_sts" == "$expected_sts" ]]; then
    ok "$ARGOCD_SCRIPT waits for exactly the Deployments/StatefulSet the pinned manifest creates"
  else
    bad "$ARGOCD_SCRIPT's DEPLOYMENTS/STATEFULSETS no longer match the verified list for $ARGOCD_VERSION (see ADR-26) -- re-verify against manifests/install.yaml before changing this"
  fi
fi

# 54. Makefile: argocd-install/-status/-password/-uninstall exist and route to argocd.sh
for sub in install status password uninstall; do
  if grep -qE "^argocd-${sub}:" Makefile && grep -A1 "^argocd-${sub}:" Makefile | grep -q "argocd.sh ${sub}"; then
    ok "Makefile target: argocd-$sub"
  else
    bad "Makefile is missing argocd-$sub, or it does not call argocd.sh $sub"
  fi
done

# 55. Makefile: gitops-bootstrap and gitops-bump-{dev,staging,prod} exist and route to the right
# scripts
if grep -qE '^gitops-bootstrap:' Makefile && grep -A1 '^gitops-bootstrap:' Makefile | grep -q 'gitops/bootstrap.sh'; then
  ok "Makefile target: gitops-bootstrap"
else
  bad "Makefile is missing gitops-bootstrap, or it does not call scripts/gitops/bootstrap.sh"
fi
for env in dev staging prod; do
  if grep -qE "^gitops-bump-${env}:" Makefile && grep -A1 "^gitops-bump-${env}:" Makefile | grep -q "bump-image-tag.sh ${env}"; then
    ok "Makefile target: gitops-bump-$env"
  else
    bad "Makefile is missing gitops-bump-$env, or it does not call scripts/gitops/bump-image-tag.sh $env"
  fi
done

# 56. make lint shellchecks scripts/gitops/*.sh too
if grep -q 'scripts/gitops/\*\.sh' Makefile; then
  ok "make lint shellchecks scripts/gitops/*.sh too"
else
  bad "Makefile's lint target must include scripts/gitops/*.sh"
fi

# 57. bump-image-tag.sh refuses to write a tag that has not actually been pushed to the local
# registry (same guard as scripts/deploy/helm.sh's need_pushed) -- otherwise it could point
# polaris-gitops at an image that does not exist
BUMP_SCRIPT="scripts/gitops/bump-image-tag.sh"
if [[ -f "$BUMP_SCRIPT" ]] && grep -q 'need_pushed' "$BUMP_SCRIPT" && grep -q 'tags/list' "$BUMP_SCRIPT"; then
  ok "$BUMP_SCRIPT checks the local registry before writing an image tag"
else
  bad "$BUMP_SCRIPT must verify the tag exists in the local registry before writing it (see scripts/deploy/helm.sh's need_pushed)"
fi

# 58. .github/workflows/ci.yml does not reference scripts/gitops -- this phase deliberately keeps
# image-tag promotion a manual step, not a CI job (ADR-26); this check guards against that
# boundary being crossed by accident later without a matching ADR update
if [[ -f "$WF" ]]; then
  if grep -q 'scripts/gitops' "$WF"; then
    bad "$WF references scripts/gitops -- Phase 8 deliberately keeps image-tag promotion manual (ADR-26); if this is now wired into CI on purpose, update ADR-26 and this check together"
  else
    ok "$WF does not call scripts/gitops (image-tag promotion is still a manual step, ADR-26)"
  fi
fi

# 59. README.md: Phase 8's status row is no longer "Planned"
if grep -E '^\| 8 \|' docs/status.md | grep -qv 'Planned'; then
  ok "README.md Phase 8 status row has moved on from 'Planned'"
else
  bad "README.md's Phase 8 status row still says Planned (or the row is missing/reworded)"
fi

# 60. docs/adr/README.md documents ADR-26 (GitOps with Argo CD)
if grep -q 'ADR-26' docs/adr/README.md; then
  ok "docs/adr/README.md documents ADR-26"
else
  bad "docs/adr/README.md is missing ADR-26 (GitOps with Argo CD)"
fi

# 61. docs/troubleshooting.md and docs/component-qa.md have a Phase 8 section
for f in docs/troubleshooting.md docs/component-qa.md; do
  if grep -qi 'phase 8' "$f"; then
    ok "$f has a Phase 8 section"
  else
    bad "$f is missing a Phase 8 section"
  fi
done

# 62-63. Best-effort validation of a local polaris-gitops checkout, if one happens to exist next
# to this repository (the default GITOPS_DIR) -- this repository's own CI never has one, so these
# two checks simply do not run there. Local convenience only, never load-bearing for PASSED/FAILED
# in a fresh checkout. Gated on bootstrap/root-app.yaml specifically, not just the directory
# existing: `mkdir -p` (e.g. from a retried, previously-failed unzip) can leave an empty
# directory behind, and an empty checkout is not something to report FAIL against -- it is simply
# not there yet, the same "nothing to check" case the directory-missing branch already handles.
GITOPS_SIBLING="$ROOT/../polaris-gitops"
if [[ -f "$GITOPS_SIBLING/bootstrap/root-app.yaml" ]]; then
  if have python3 && python3 -c "
import sys, yaml, glob
files = sorted(glob.glob('**/*.yaml', root_dir='$GITOPS_SIBLING', recursive=True))
ok = True
for f in files:
    try:
        list(yaml.safe_load_all(open('$GITOPS_SIBLING/' + f)))
    except Exception as e:
        print(f'{f}: {e}', file=sys.stderr)
        ok = False
sys.exit(0 if ok and files else 1)
" 2>/tmp/gitops-yaml-errors; then
    ok "polaris-gitops sibling checkout: every *.yaml file parses (found at $GITOPS_SIBLING)"
  else
    bad "polaris-gitops sibling checkout has invalid YAML: $(cat /tmp/gitops-yaml-errors 2>/dev/null)"
  fi
  missing=""
  for f in bootstrap/root-app.yaml apps/dev-app.yaml apps/staging-app.yaml apps/prod-app.yaml \
    environments/dev/image.yaml environments/staging/image.yaml environments/prod/image.yaml; do
    [[ -f "$GITOPS_SIBLING/$f" ]] || missing="$missing $f"
  done
  if [[ -z "$missing" ]]; then
    ok "polaris-gitops sibling checkout has the expected Phase 8 layout"
  else
    bad "polaris-gitops sibling checkout is missing:$missing"
  fi
fi

# --- Phase 9: Observability (kube-prometheus-stack, Loki, Tempo, OTel Collector) ---------------

# 64. versions.env: the two charts that ARE pinned exactly look like semver
for var in KUBE_PROMETHEUS_STACK_VERSION OTEL_COLLECTOR_CHART_VERSION; do
  val="${!var:-}"
  if [[ "$val" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]]; then ok "$var=$val"; else bad "$var is missing or not X.Y.Z (got '$val')"; fi
done

# 65. versions.env: Loki/Tempo chart versions are deliberately EMPTY (see that file's own Phase 9
# comment for why), but their repo URLs must still be set, or observability.sh has nothing to
# 'helm repo add'
for var in LOKI_HELM_REPO TEMPO_HELM_REPO; do
  val="${!var:-}"
  if [[ "$val" == https://* ]]; then ok "$var=$val"; else bad "$var must be set to a https:// repo URL"; fi
done
if [[ -z "${LOKI_CHART_VERSION:-}" && -z "${TEMPO_CHART_VERSION:-}" ]]; then
  ok "LOKI_CHART_VERSION/TEMPO_CHART_VERSION are still deliberately unpinned"
else
  ok "LOKI_CHART_VERSION/TEMPO_CHART_VERSION have been pinned from real install output (versions.env)"
fi

# 66. Every deploy/platform/observability/*.yaml file parses as valid YAML (helm itself cannot
# run in CI/this sandbox -- see scripts/bootstrap/observability.sh's header comment -- so this is
# the syntax check available without it; semantic correctness is the target-machine step)
if have python3; then
  if python3 -c "
import sys, glob, yaml
files = sorted(glob.glob('deploy/platform/observability/**/*.yaml', recursive=True))
ok = True
for f in files:
    try:
        list(yaml.safe_load_all(open(f)))
    except Exception as e:
        print(f'{f}: {e}', file=sys.stderr)
        ok = False
sys.exit(0 if ok and files else 1)
" 2>/tmp/obs-yaml-errors; then
    ok "every deploy/platform/observability/*.yaml file parses as YAML"
  else
    bad "invalid YAML under deploy/platform/observability/: $(cat /tmp/obs-yaml-errors 2>/dev/null)"
  fi
fi

# 67. The dashboard JSON is valid, and the ConfigMap's embedded copy matches it byte-for-byte --
# this is exactly the drift `make obs-dashboard-configmap` exists to prevent, so CI catches it
# even before anyone runs that command by hand.
DASHBOARD_JSON="deploy/platform/observability/dashboards/ai-service-dashboard.json"
DASHBOARD_CONFIGMAP="deploy/platform/observability/dashboards/ai-service-dashboard-configmap.yaml"
if have python3 && [[ -f "$DASHBOARD_JSON" && -f "$DASHBOARD_CONFIGMAP" ]]; then
  if DASHBOARD_JSON="$DASHBOARD_JSON" DASHBOARD_CONFIGMAP="$DASHBOARD_CONFIGMAP" python3 -c "
import json, os, sys
json_path = os.environ['DASHBOARD_JSON']
configmap_path = os.environ['DASHBOARD_CONFIGMAP']
with open(json_path) as f:
    want = json.load(f)
import yaml
with open(configmap_path) as f:
    doc = yaml.safe_load(f)
got = json.loads(doc['data']['ai-service-dashboard.json'])
sys.exit(0 if want == got else 1)
"; then
    ok "dashboard ConfigMap matches ai-service-dashboard.json (run 'make obs-dashboard-configmap' if not)"
  else
    bad "dashboard ConfigMap has drifted from ai-service-dashboard.json -- run 'make obs-dashboard-configmap'"
  fi
fi

# 68. The ConfigMap carries the label the Grafana sidecar watches for
if grep -q 'grafana_dashboard: "1"' "$DASHBOARD_CONFIGMAP" 2>/dev/null; then
  ok "dashboard ConfigMap carries grafana_dashboard: \"1\""
else
  bad "$DASHBOARD_CONFIGMAP is missing the grafana_dashboard: \"1\" label the sidecar watches for"
fi

# 69. The new ServiceMonitor template exists
SVCMON="helm/ai-platform/templates/servicemonitor.yaml"
if [[ -f "$SVCMON" ]] && grep -q 'kind: ServiceMonitor' "$SVCMON" && grep -q 'serviceMonitor.enabled' "$SVCMON"; then
  ok "$SVCMON exists and is gated on .Values.serviceMonitor.enabled"
else
  bad "$SVCMON is missing, or not gated on .Values.serviceMonitor.enabled (see values.yaml's comment on why it must be)"
fi

# 70. Base values.yaml keeps serviceMonitor.enabled and POLARIS_OTEL_ENABLED both false: the
# CRD-ordering hazard documented in values.yaml/ADR-27 means the shared defaults must stay off
if grep -A2 '^serviceMonitor:' helm/ai-platform/values.yaml | grep -q 'enabled: false'; then
  ok "helm/ai-platform/values.yaml: serviceMonitor.enabled defaults to false"
else
  bad "helm/ai-platform/values.yaml must default serviceMonitor.enabled to false (CRD-ordering hazard, see ADR-27)"
fi
if grep -q 'POLARIS_OTEL_ENABLED: "false"' helm/ai-platform/values.yaml; then
  ok "helm/ai-platform/values.yaml: config.POLARIS_OTEL_ENABLED defaults to \"false\""
else
  bad "helm/ai-platform/values.yaml must default config.POLARIS_OTEL_ENABLED to \"false\""
fi

# 71. values-dev.yaml is the one environment wired up to the observability stack in this delivery
if grep -q 'POLARIS_OTEL_ENABLED: "true"' helm/ai-platform/values-dev.yaml \
  && grep -A1 '^serviceMonitor:' helm/ai-platform/values-dev.yaml | grep -q 'enabled: true'; then
  ok "helm/ai-platform/values-dev.yaml turns on serviceMonitor and POLARIS_OTEL_ENABLED"
else
  bad "helm/ai-platform/values-dev.yaml must set serviceMonitor.enabled and config.POLARIS_OTEL_ENABLED to true"
fi

# 72. values-staging.yaml/values-prod.yaml keep POLARIS_OTEL_ENABLED off (full traces/logs are
# still only proved in polaris-dev, Phase 9/ADR-27, untouched) but DO turn serviceMonitor.enabled
# on -- a real Phase 18 (ADR-39) need, not a reversal of ADR-27's scoping: without it Prometheus
# never discovers ai-service here, so the AnalysisTemplate always queries an empty series and
# the canary sits Paused/Inconclusive forever, confirmed for real against polaris-staging,
# 2026-10-30. staging/prod (not dev) are where canary-demo.sh --good/--bad actually run, since
# only MockBackend (staging/prod) has the fault-injection knob --bad needs.
for env in staging prod; do
  f="helm/ai-platform/values-$env.yaml"
  if grep -q 'POLARIS_OTEL_ENABLED: "true"' "$f" 2>/dev/null; then
    bad "$f must not enable POLARIS_OTEL_ENABLED yet -- full traces/logs are only installed in polaris-dev this phase"
  elif grep -A1 '^serviceMonitor:' "$f" 2>/dev/null | grep -q 'enabled: true'; then
    ok "$f correctly leaves POLARIS_OTEL_ENABLED off and turns serviceMonitor.enabled on (Phase 18's real need, ADR-39)"
  else
    bad "$f must set serviceMonitor.enabled: true (Phase 18/ADR-39 -- without it the AnalysisTemplate always sees an empty Prometheus series)"
  fi
done

# 73. app/ai_service pins the new Phase 9 packages in both requirements.txt and pyproject.toml
for pkg in prometheus-fastapi-instrumentator opentelemetry-api opentelemetry-sdk \
  opentelemetry-exporter-otlp-proto-http opentelemetry-instrumentation-fastapi; do
  if grep -q "^$pkg==" app/ai_service/requirements.txt; then
    ok "requirements.txt pins $pkg"
  else
    bad "requirements.txt is missing a pin for $pkg"
  fi
  if grep -q "\"$pkg" app/ai_service/pyproject.toml; then
    ok "pyproject.toml declares $pkg as a direct dependency"
  else
    bad "pyproject.toml is missing $pkg in [project].dependencies"
  fi
done

# 74. README.md: Phase 9's status row is no longer "Planned"
if grep -E '^\| 9 \|' docs/status.md | grep -qv 'Planned'; then
  ok "README.md Phase 9 status row has moved on from 'Planned'"
else
  bad "README.md's Phase 9 status row still says Planned (or the row is missing/reworded)"
fi

# 75. docs/adr/README.md documents ADR-27
if grep -q 'ADR-27' docs/adr/README.md; then
  ok "docs/adr/README.md documents ADR-27"
else
  bad "docs/adr/README.md is missing ADR-27 (Observability scope/trade-off decisions)"
fi

# 76. docs/troubleshooting.md, docs/component-qa.md and docs/observability.md all exist/mention Phase 9
for f in docs/troubleshooting.md docs/component-qa.md; do
  if grep -qi 'phase 9' "$f"; then
    ok "$f has a Phase 9 section"
  else
    bad "$f is missing a Phase 9 section"
  fi
done
if [[ -f docs/observability.md ]]; then
  ok "docs/observability.md exists"
else
  bad "docs/observability.md is missing (named in Phase 0's repository layout)"
fi

# 77. README.md: Phase 10's status row is no longer "Planned"
if grep -E '^\| 10 \|' docs/status.md | grep -qv 'Planned'; then
  ok "README.md Phase 10 status row has moved on from 'Planned'"
else
  bad "README.md's Phase 10 status row still says Planned (or the row is missing/reworded)"
fi

# 78. docs/adr/README.md documents ADR-28
if grep -q 'ADR-28' docs/adr/README.md; then
  ok "docs/adr/README.md documents ADR-28"
else
  bad "docs/adr/README.md is missing ADR-28 (OpenTelemetry attribute curation decisions)"
fi

# 79. docs/troubleshooting.md and docs/component-qa.md have a Phase 10 section
for f in docs/troubleshooting.md docs/component-qa.md; do
  if grep -qi 'phase 10' "$f"; then
    ok "$f has a Phase 10 section"
  else
    bad "$f is missing a Phase 10 section"
  fi
done

# 80. telemetry.py actually defines the Phase 10 curation pieces (not just documented, wired in)
if grep -q 'SPAN_ATTRIBUTE_ALLOWLIST' app/ai_service/src/ai_service/telemetry.py \
  && grep -q '_FilteringSpanExporter' app/ai_service/src/ai_service/telemetry.py \
  && grep -q '_LogAttributeAllowlistFilter' app/ai_service/src/ai_service/telemetry.py; then
  ok "telemetry.py defines the Phase 10 span/log attribute curation pieces"
else
  bad "telemetry.py is missing one of SPAN_ATTRIBUTE_ALLOWLIST / _FilteringSpanExporter / _LogAttributeAllowlistFilter"
fi

# 81. logging_setup.py defines TraceContextFilter and LOG_FIELDS carries trace_id/span_id
if grep -q 'class TraceContextFilter' app/ai_service/src/ai_service/logging_setup.py \
  && grep -q '"trace_id"' app/ai_service/src/ai_service/logging_setup.py \
  && grep -q '"span_id"' app/ai_service/src/ai_service/logging_setup.py; then
  ok "logging_setup.py defines TraceContextFilter and LOG_FIELDS carries trace_id/span_id"
else
  bad "logging_setup.py is missing TraceContextFilter or the trace_id/span_id LOG_FIELDS entries"
fi

# --- Phase 11: AI model serving (deploy/platform/model-serving/, scripts/bootstrap/model-serving.sh) ---

# 82. Every deploy/platform/model-serving/*.yaml file parses as valid YAML (same "no helm/cluster
# in this sandbox" reasoning as check 66's observability equivalent)
MS_DIR="deploy/platform/model-serving"
if have python3; then
  if python3 -c "
import sys, glob, yaml
files = sorted(glob.glob('$MS_DIR/*.yaml'))
ok = True
for f in files:
    try:
        list(yaml.safe_load_all(open(f)))
    except Exception as e:
        print(f'{f}: {e}', file=sys.stderr)
        ok = False
sys.exit(0 if ok and files else 1)
" 2>/tmp/ms-yaml-errors; then
    ok "every $MS_DIR/*.yaml file parses as YAML"
  else
    bad "invalid YAML under $MS_DIR/: $(cat /tmp/ms-yaml-errors 2>/dev/null)"
  fi
fi

# 83. namespace.yaml enforces Pod Security "baseline", not "restricted" -- deliberate (see its own
# header comment and ADR-29): the upstream ollama/ollama image has not been verified to start
# under "restricted" the way ai-service's own image was in Phase 3.
if grep -q 'pod-security.kubernetes.io/enforce: baseline' "$MS_DIR/namespace.yaml" 2>/dev/null; then
  ok "$MS_DIR/namespace.yaml enforces the baseline Pod Security Standard (see ADR-29 for why not restricted)"
else
  bad "$MS_DIR/namespace.yaml must set pod-security.kubernetes.io/enforce: baseline"
fi

# 84. deployment.yaml uses the __OLLAMA_IMAGE__ placeholder, never a hardcoded or floating image
MS_DEPLOY="$MS_DIR/deployment.yaml"
if [[ -f "$MS_DEPLOY" ]]; then
  if grep -q '__OLLAMA_IMAGE__' "$MS_DEPLOY"; then ok "$MS_DEPLOY uses the __OLLAMA_IMAGE__ placeholder"; else bad "$MS_DEPLOY must reference the __OLLAMA_IMAGE__ placeholder, substituted by scripts/bootstrap/model-serving.sh"; fi
  if grep -qE ':latest\b' "$MS_DEPLOY"; then bad "$MS_DEPLOY uses a ':latest' tag"; else ok "no ':latest' tag in $MS_DEPLOY"; fi
else
  bad "missing $MS_DEPLOY"
fi

# 85. versions.env: OLLAMA_IMAGE_TAG looks like a real, non-floating version
if [[ "${OLLAMA_IMAGE_TAG:-}" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
  ok "OLLAMA_IMAGE_TAG=$OLLAMA_IMAGE_TAG"
else
  bad "OLLAMA_IMAGE_TAG is missing or not X.Y.Z (got '${OLLAMA_IMAGE_TAG:-}')"
fi

# 86. versions.env: OLLAMA_MODEL is a fully-qualified tag (name:tag-with-a-quantization-suffix),
# never the bare "llama3.2:1b" which silently maps to whichever quantization Ollama's library
# treats as that tag's default (see versions.env's own comment and ADR-29)
if [[ "${OLLAMA_MODEL:-}" =~ ^[A-Za-z0-9._-]+:[A-Za-z0-9._-]+-[A-Za-z0-9._-]+$ ]]; then
  ok "OLLAMA_MODEL=$OLLAMA_MODEL (fully-qualified, not a bare/floating tag)"
else
  bad "OLLAMA_MODEL must be a fully-qualified '<model>:<tag>-<quant>' reference, not a bare tag (got '${OLLAMA_MODEL:-}')"
fi

# 87. scripts/bootstrap/model-serving.sh exists and implements + dispatches all four subcommands
MS_SCRIPT="scripts/bootstrap/model-serving.sh"
if [[ -f "$MS_SCRIPT" ]]; then
  ok "$MS_SCRIPT exists"
  missing=""
  for fn in cmd_install cmd_status cmd_pull_model cmd_uninstall; do
    grep -q "^${fn}()" "$MS_SCRIPT" || missing="$missing $fn"
  done
  if [[ -z "$missing" ]]; then
    ok "$MS_SCRIPT implements install, status, pull-model and uninstall"
  else
    bad "$MS_SCRIPT is missing:$missing"
  fi
  dispatch="$(awk '/^CMD=/,0' "$MS_SCRIPT")"
  missing=""
  for fn in cmd_install cmd_status cmd_pull_model cmd_uninstall; do
    grep -q "$fn" <<<"$dispatch" || missing="$missing $fn"
  done
  if [[ -z "$missing" ]]; then
    ok "$MS_SCRIPT's dispatch actually calls all four subcommands"
  else
    bad "$MS_SCRIPT defines but never dispatches to:$missing"
  fi
else
  bad "$MS_SCRIPT is missing"
fi

# 88. Makefile: model-serving-install/-status/-pull/-uninstall exist and route to model-serving.sh
for pair in "install:install" "status:status" "pull:pull-model" "uninstall:uninstall"; do
  tgt="${pair%%:*}"; verb="${pair##*:}"
  if grep -qE "^model-serving-${tgt}:" Makefile && grep -A1 "^model-serving-${tgt}:" Makefile | grep -q "model-serving.sh ${verb}"; then
    ok "Makefile target: model-serving-$tgt"
  else
    bad "Makefile is missing model-serving-$tgt, or it does not call model-serving.sh $verb"
  fi
done

# 89. values-dev.yaml switches polaris-dev to the real backend, and its model name matches
# versions.env's OLLAMA_MODEL exactly (a mismatch would fail GET /readyz honestly, per ADR-29,
# but should never happen silently in what is committed)
VDEV="helm/ai-platform/values-dev.yaml"
if grep -q 'POLARIS_BACKEND: "openai_compat"' "$VDEV" 2>/dev/null; then
  ok "$VDEV switches config.POLARIS_BACKEND to openai_compat"
else
  bad "$VDEV must set config.POLARIS_BACKEND: \"openai_compat\""
fi
if grep -q "POLARIS_OPENAI_MODEL: \"${OLLAMA_MODEL:-__unset__}\"" "$VDEV" 2>/dev/null; then
  ok "$VDEV's POLARIS_OPENAI_MODEL matches versions.env's OLLAMA_MODEL"
else
  bad "$VDEV's config.POLARIS_OPENAI_MODEL must equal versions.env's OLLAMA_MODEL ('${OLLAMA_MODEL:-}') exactly"
fi
if grep -q 'POLARIS_OPENAI_BASE_URL: "http://ollama.model-serving.svc.cluster.local:11434/v1"' "$VDEV" 2>/dev/null; then
  ok "$VDEV points POLARIS_OPENAI_BASE_URL at the model-serving Service"
else
  bad "$VDEV must set config.POLARIS_OPENAI_BASE_URL to the model-serving namespace's Ollama Service"
fi

# 90. values.yaml (shared defaults) and values-staging.yaml/values-prod.yaml stay on the mock
# backend -- only polaris-dev is wired up to Ollama in this delivery (see docs/model-serving.md)
if grep -q 'POLARIS_BACKEND: "mock"' helm/ai-platform/values.yaml 2>/dev/null; then
  ok "helm/ai-platform/values.yaml keeps the shared default backend as mock"
else
  bad "helm/ai-platform/values.yaml's shared config.POLARIS_BACKEND must stay \"mock\" -- only values-dev.yaml switches it"
fi
for env in staging prod; do
  f="helm/ai-platform/values-$env.yaml"
  if grep -q 'openai_compat' "$f" 2>/dev/null; then
    bad "$f must not switch to openai_compat yet -- only polaris-dev is wired up to Ollama in this delivery"
  else
    ok "$f correctly stays on the mock backend"
  fi
done

# 91. README.md: Phase 11's status row is no longer "Planned"
if grep -E '^\| 11 \|' docs/status.md | grep -qv 'Planned'; then
  ok "README.md Phase 11 status row has moved on from 'Planned'"
else
  bad "README.md's Phase 11 status row still says Planned (or the row is missing/reworded)"
fi

# 92. docs/adr/README.md documents ADR-29
if grep -q 'ADR-29' docs/adr/README.md; then
  ok "docs/adr/README.md documents ADR-29"
else
  bad "docs/adr/README.md is missing ADR-29 (AI model serving decisions)"
fi

# 93. docs/troubleshooting.md and docs/component-qa.md have a Phase 11 section
for f in docs/troubleshooting.md docs/component-qa.md; do
  if grep -qi 'phase 11' "$f"; then
    ok "$f has a Phase 11 section"
  else
    bad "$f is missing a Phase 11 section"
  fi
done

# 94. docs/model-serving.md exists (named in this phase's own repository layout, same pattern as
# docs/observability.md for Phase 9)
if [[ -f docs/model-serving.md ]]; then
  ok "docs/model-serving.md exists"
else
  bad "docs/model-serving.md is missing"
fi

# 95. openai_compat.py's check_ready() actually checks model membership, not just a 200 (Phase 11's
# one real finding -- not just documented, wired into the code)
OAC="app/ai_service/src/ai_service/backends/openai_compat.py"
if grep -q 'model_ids' "$OAC" 2>/dev/null && grep -q 'not loaded on the model backend' "$OAC" 2>/dev/null; then
  ok "openai_compat.py's check_ready() verifies the configured model is present in the models list"
else
  bad "openai_compat.py's check_ready() must verify the configured model is present in GET /models's response, not just that it answers 200"
fi

# --- Phase 12: API gateway (app/gateway/, helm gateway-*.yaml, scripts/build/gateway-image.sh) ---

# 96. app/gateway's package and test layout exists
for f in \
  app/gateway/pyproject.toml \
  app/gateway/requirements.txt \
  app/gateway/requirements-dev.txt \
  app/gateway/Dockerfile \
  app/gateway/src/gateway/__init__.py \
  app/gateway/src/gateway/config.py \
  app/gateway/src/gateway/schemas.py \
  app/gateway/src/gateway/auth.py \
  app/gateway/src/gateway/ratelimit.py \
  app/gateway/src/gateway/logging_setup.py \
  app/gateway/src/gateway/telemetry.py \
  app/gateway/src/gateway/main.py \
  app/gateway/tests/conftest.py \
  app/gateway/tests/fakes.py \
  app/gateway/tests/test_main.py \
  app/gateway/tests/test_auth.py \
  app/gateway/tests/test_ratelimit.py \
  app/gateway/tests/test_config.py \
  app/gateway/tests/test_telemetry.py; do
  if [[ -f "$f" ]]; then ok "exists: $f"; else bad "missing: $f"; fi
done

# 97. gateway/main.py structurally implements the documented request pipeline: auth, tenant-id
# mismatch, rate limit, quota, and the one proxied path -- grep-based, mirroring check 95's style
GW_MAIN="app/gateway/src/gateway/main.py"
if [[ -f "$GW_MAIN" ]]; then
  missing=""
  for marker in '"unauthorized"' '"tenant_mismatch"' '"rate_limited"' '"quota_exceeded"' 'PROXIED_PATH = "/v1/chat"'; do
    grep -qF "$marker" "$GW_MAIN" || missing="$missing $marker"
  done
  if [[ -z "$missing" ]]; then
    ok "$GW_MAIN implements auth / tenant-mismatch / rate-limit / quota rejection and the /v1/chat proxy path"
  else
    bad "$GW_MAIN is missing:$missing"
  fi
else
  bad "missing $GW_MAIN"
fi

# 98. gateway/main.py uses per-client OTel httpx instrumentation (instrument_client/
# uninstrument_client), not the global instrument()/uninstrument() form -- the real bug found in
# this phase's own test suite (httpx.MockTransport never goes through the globally patched
# transport classes). See docs/troubleshooting.md's Phase 12 section.
if grep -q 'HTTPXClientInstrumentor().instrument_client(' "$GW_MAIN" 2>/dev/null \
  && grep -q 'HTTPXClientInstrumentor().uninstrument_client(' "$GW_MAIN" 2>/dev/null; then
  ok "$GW_MAIN instruments/uninstruments its httpx client per-instance (instrument_client), not globally"
else
  bad "$GW_MAIN must call HTTPXClientInstrumentor().instrument_client()/uninstrument_client() on app.state.http_client, not the global instrument()/uninstrument() form"
fi

# 99. helm/ai-platform: every gateway-*.yaml template exists, and _helpers.tpl defines the
# gateway's own, deliberately distinct selector/name helpers (never built on ai-platform.name)
for f in \
  helm/ai-platform/templates/gateway-deployment.yaml \
  helm/ai-platform/templates/gateway-service.yaml \
  helm/ai-platform/templates/gateway-configmap.yaml \
  helm/ai-platform/templates/gateway-secret.yaml \
  helm/ai-platform/templates/gateway-networkpolicy.yaml \
  helm/ai-platform/templates/gateway-servicemonitor.yaml; do
  if [[ -f "$f" ]]; then ok "exists: $f"; else bad "missing: $f"; fi
done
if grep -q 'define "ai-platform.gatewayName"' helm/ai-platform/templates/_helpers.tpl 2>/dev/null \
  && grep -q 'define "ai-platform.gatewaySelectorLabels"' helm/ai-platform/templates/_helpers.tpl 2>/dev/null; then
  ok "_helpers.tpl defines ai-platform.gatewayName/gatewaySelectorLabels, distinct from ai-service's"
else
  bad "_helpers.tpl is missing ai-platform.gatewayName or ai-platform.gatewaySelectorLabels"
fi

# 100. values.yaml defaults the gateway off; only values-dev.yaml turns it on (staging/prod are
# untouched by this phase, same "prove it in one environment first" pattern as Phase 9/11)
if grep -qE '^\s*enabled:\s*false\s*$' <(awk '/^gateway:/,0' helm/ai-platform/values.yaml); then
  ok "helm/ai-platform/values.yaml defaults gateway.enabled to false"
else
  bad "helm/ai-platform/values.yaml must default gateway.enabled to false"
fi
if grep -qE '^\s*enabled:\s*true\s*$' <(awk '/^gateway:/,0' helm/ai-platform/values-dev.yaml); then
  ok "helm/ai-platform/values-dev.yaml turns gateway.enabled on"
else
  bad "helm/ai-platform/values-dev.yaml must set gateway.enabled: true"
fi
for env in staging prod; do
  f="helm/ai-platform/values-$env.yaml"
  if grep -q 'gateway' "$f" 2>/dev/null; then
    bad "$f must not mention gateway yet -- only values-dev.yaml enables it in this delivery"
  else
    ok "$f correctly leaves the gateway untouched (inherits enabled: false from values.yaml)"
  fi
done

# 101. ingress.yaml and networkpolicy.yaml both branch on .Values.gateway.enabled, so turning the
# gateway on actually puts it in the request path instead of leaving ai-service directly exposed
if grep -q 'gateway.enabled | ternary "ai-gateway" "ai-service"' helm/ai-platform/templates/ingress.yaml 2>/dev/null; then
  ok "ingress.yaml routes to ai-gateway instead of ai-service when gateway.enabled"
else
  bad "ingress.yaml must route to ai-gateway (not ai-service) when .Values.gateway.enabled is true"
fi
if grep -q 'Values.gateway.enabled' helm/ai-platform/templates/networkpolicy.yaml 2>/dev/null \
  && grep -q 'gatewaySelectorLabels' helm/ai-platform/templates/networkpolicy.yaml 2>/dev/null; then
  ok "networkpolicy.yaml only allows ai-service ingress from ai-gateway's pods when gateway.enabled"
else
  bad "networkpolicy.yaml must source ai-service's allow-ingress rule from ai-gateway's pods when .Values.gateway.enabled is true"
fi

# 102. scripts/build/gateway-image.sh exists, is executable, and implements the same subcommand
# set as scripts/build/image.sh
GW_IMAGE_SCRIPT="scripts/build/gateway-image.sh"
if [[ -f "$GW_IMAGE_SCRIPT" && -x "$GW_IMAGE_SCRIPT" ]]; then
  ok "$GW_IMAGE_SCRIPT exists and is executable"
  missing=""
  for fn in cmd_info cmd_pin cmd_build cmd_run cmd_check cmd_push cmd_scan cmd_sbom cmd_publish; do
    grep -q "^${fn}()" "$GW_IMAGE_SCRIPT" || missing="$missing $fn"
  done
  if [[ -z "$missing" ]]; then
    ok "$GW_IMAGE_SCRIPT implements the full info/pin/build/run/check/push/scan/sbom/publish set"
  else
    bad "$GW_IMAGE_SCRIPT is missing:$missing"
  fi
else
  bad "$GW_IMAGE_SCRIPT is missing or not executable"
fi

# 103. Makefile: gateway-install/lint/test/check/run and gateway-image-* targets all exist
for tgt in gateway-install gateway-lint gateway-test gateway-check gateway-run \
  gateway-image-info gateway-image-build gateway-image-run gateway-image-check \
  gateway-image-push gateway-image-scan gateway-image-sbom gateway-image-publish; do
  if grep -qE "^${tgt}:" Makefile; then
    ok "Makefile target: $tgt"
  else
    bad "Makefile is missing target: $tgt"
  fi
done

# 104. deploy/platform/gateway/api-keys.dev.example.json is committed (a template with an
# obviously fake key) and the real per-environment files are gitignored, never the example
GW_KEYS_EXAMPLE="deploy/platform/gateway/api-keys.dev.example.json"
if [[ -f "$GW_KEYS_EXAMPLE" ]]; then
  if have python3 && python3 -c "import json,sys; json.load(open('$GW_KEYS_EXAMPLE'))" 2>/dev/null; then
    ok "$GW_KEYS_EXAMPLE exists and is valid JSON"
  else
    bad "$GW_KEYS_EXAMPLE is missing or is not valid JSON"
  fi
else
  bad "missing $GW_KEYS_EXAMPLE"
fi
if grep -q '/deploy/platform/gateway/api-keys\.\*\.local\.json' .gitignore 2>/dev/null; then
  ok ".gitignore excludes the real per-environment gateway api-keys.*.local.json files"
else
  bad ".gitignore must exclude /deploy/platform/gateway/api-keys.*.local.json"
fi

# 105. README.md / ADR / troubleshooting / component-qa / docs/gateway.md all gained a Phase 12
# section -- same pattern as checks 91-94 for Phase 11
if grep -E '^\| 12 \|' docs/status.md | grep -qv 'Planned'; then
  ok "README.md Phase 12 status row has moved on from 'Planned'"
else
  bad "README.md's Phase 12 status row still says Planned (or the row is missing/reworded)"
fi
if grep -q 'ADR-30' docs/adr/README.md 2>/dev/null; then
  ok "docs/adr/README.md documents ADR-30"
else
  bad "docs/adr/README.md is missing ADR-30 (API gateway decisions)"
fi
for f in docs/troubleshooting.md docs/component-qa.md; do
  if grep -qi 'phase 12' "$f" 2>/dev/null; then
    ok "$f has a Phase 12 section"
  else
    bad "$f is missing a Phase 12 section"
  fi
done
if [[ -f docs/gateway.md ]]; then
  ok "docs/gateway.md exists"
else
  bad "docs/gateway.md is missing"
fi

# --- Phase 13: FinOps (OpenCost, tenant-attribution counters) ----------------------------------

# 106. versions.env: OPENCOST_HELM_REPO is a real https:// URL; OPENCOST_CHART_VERSION is
# deliberately empty (same unpinned-*.github.io-chart pattern as LOKI_CHART_VERSION/
# TEMPO_CHART_VERSION, check 65)
if [[ "${OPENCOST_HELM_REPO:-}" == https://* ]]; then
  ok "OPENCOST_HELM_REPO=$OPENCOST_HELM_REPO"
else
  bad "OPENCOST_HELM_REPO must be set to a https:// repo URL"
fi
if [[ -z "${OPENCOST_CHART_VERSION:-}" ]]; then
  ok "OPENCOST_CHART_VERSION is still deliberately unpinned"
else
  ok "OPENCOST_CHART_VERSION has been pinned from real install output (versions.env)"
fi

# 107. Every deploy/platform/finops/**/*.yaml file parses as valid YAML (same "no helm/cluster in
# this sandbox" reasoning as checks 66/82's observability/model-serving equivalents)
if have python3; then
  if python3 -c "
import sys, glob, yaml
files = sorted(glob.glob('deploy/platform/finops/**/*.yaml', recursive=True))
ok = True
for f in files:
    try:
        list(yaml.safe_load_all(open(f)))
    except Exception as e:
        print(f'{f}: {e}', file=sys.stderr)
        ok = False
sys.exit(0 if ok and files else 1)
"; then
    ok "every deploy/platform/finops/**/*.yaml file parses as valid YAML"
  else
    bad "a deploy/platform/finops/**/*.yaml file failed to parse (see stderr above)"
  fi
else
  bad "python3 not found -- cannot check deploy/platform/finops/**/*.yaml"
fi

# 108. namespace.yaml enforces Pod Security "baseline", not "restricted" -- deliberate (see its
# own comment), same pattern as check 83's model-serving equivalent
FINOPS_NS="deploy/platform/finops/namespace.yaml"
if grep -q 'pod-security.kubernetes.io/enforce: baseline' "$FINOPS_NS" 2>/dev/null; then
  ok "$FINOPS_NS enforces Pod Security 'baseline'"
else
  bad "$FINOPS_NS is missing or does not enforce Pod Security 'baseline'"
fi

# 109. scripts/bootstrap/finops.sh exists, is executable, and implements the full subcommand set
FINOPS_SCRIPT="scripts/bootstrap/finops.sh"
if [[ -f "$FINOPS_SCRIPT" && -x "$FINOPS_SCRIPT" ]]; then
  ok "$FINOPS_SCRIPT exists and is executable"
  missing=""
  for fn in cmd_install cmd_status cmd_ui cmd_dashboard_configmap cmd_uninstall; do
    grep -q "^${fn}()" "$FINOPS_SCRIPT" || missing="$missing $fn"
  done
  if [[ -z "$missing" ]]; then
    ok "$FINOPS_SCRIPT implements the full install/status/ui/dashboard-configmap/uninstall set"
  else
    bad "$FINOPS_SCRIPT is missing:$missing"
  fi
else
  bad "$FINOPS_SCRIPT is missing or not executable"
fi

# 110. Makefile: finops-install/-status/-ui/-dashboard-configmap/-uninstall targets exist
for tgt in finops-install finops-status finops-ui finops-dashboard-configmap finops-uninstall; do
  if grep -qE "^${tgt}:" Makefile; then
    ok "Makefile target: $tgt"
  else
    bad "Makefile is missing target: $tgt"
  fi
done

# 111. ai_service/telemetry.py and gateway/telemetry.py actually define the Phase 13
# cost-attribution counters (not just documented, wired in) -- same "wired in" reasoning as
# check 80's Phase 10 equivalent
if grep -q 'class FinOpsMetrics' app/ai_service/src/ai_service/telemetry.py \
  && grep -q '"ai_requests"' app/ai_service/src/ai_service/telemetry.py \
  && grep -q '"ai_tokens"' app/ai_service/src/ai_service/telemetry.py \
  && grep -q '"ai_inference_seconds"' app/ai_service/src/ai_service/telemetry.py; then
  ok "ai_service/telemetry.py defines the Phase 13 FinOps counters"
else
  bad "ai_service/telemetry.py is missing FinOpsMetrics or one of its three Counters"
fi
if grep -q '"ai_gateway_requests"' app/gateway/src/gateway/telemetry.py; then
  ok "gateway/telemetry.py defines the Phase 13 ai_gateway_requests_total counter"
else
  bad "gateway/telemetry.py is missing the ai_gateway_requests_total counter"
fi
if grep -q 'finops_metrics' app/ai_service/src/ai_service/main.py \
  && grep -q 'gateway_requests_total' app/gateway/src/gateway/main.py; then
  ok "main.py in both services actually records into the Phase 13 counters, not just telemetry.py defining them"
else
  bad "one of the two main.py handlers never records into its Phase 13 counter(s)"
fi

# 112. README.md / ADR / troubleshooting / component-qa / docs/finops.md all gained a Phase 13
# section -- same pattern as checks 91-94/105 for Phases 11/12
if grep -E '^\| 13 \|' docs/status.md | grep -qv 'Planned'; then
  ok "README.md Phase 13 status row has moved on from 'Planned'"
else
  bad "README.md's Phase 13 status row still says Planned (or the row is missing/reworded)"
fi
if grep -q 'ADR-31' docs/adr/README.md 2>/dev/null; then
  ok "docs/adr/README.md documents ADR-31"
else
  bad "docs/adr/README.md is missing ADR-31 (FinOps decisions)"
fi
for f in docs/troubleshooting.md docs/component-qa.md; do
  if grep -qi 'phase 13' "$f" 2>/dev/null; then
    ok "$f has a Phase 13 section"
  else
    bad "$f is missing a Phase 13 section"
  fi
done
if [[ -f docs/finops.md ]]; then
  ok "docs/finops.md exists"
else
  bad "docs/finops.md is missing"
fi

# --- Phase 14: multi-tenancy (per-tenant configured rate limit/quota) --------------------------
# No new chart/namespace this phase (logical tenancy, not hard isolation -- docs/architecture.md
# line 674), so there is no Phase-13-style chart-version/namespace/install-script block here --
# only what this phase actually added: the TenantLimits config/resolution code, its Helm wiring,
# the new verification script, and the doc/ADR trail.

# 113. gateway/config.py defines GATEWAY_TENANT_LIMITS_JSON and validates it strictly (rejects,
# not ignores, an unknown key -- ADR-23's own lesson, applied again here)
GW_CONFIG="app/gateway/src/gateway/config.py"
if grep -q 'tenant_limits_json' "$GW_CONFIG" && grep -q '_tenant_limits_must_be_well_formed' "$GW_CONFIG"; then
  ok "gateway/config.py defines tenant_limits_json and its validator"
else
  bad "gateway/config.py is missing tenant_limits_json or its validator"
fi

# 114. gateway/ratelimit.py's TenantLimits is the one abstraction both TokenBucketLimiter and
# DailyQuota are built on, not two independent resolvers (Decision bullet 1, ADR-32)
GW_RATELIMIT="app/gateway/src/gateway/ratelimit.py"
if grep -q 'class TenantLimits' "$GW_RATELIMIT" \
  && grep -q 'limits: TenantLimits' "$GW_RATELIMIT"; then
  ok "gateway/ratelimit.py's TenantLimits is shared by the rate limiter and the daily quota"
else
  bad "gateway/ratelimit.py is missing TenantLimits or it is not wired into both limiter classes"
fi

# 115. helm/ai-platform/values.yaml / values-dev.yaml both carry GATEWAY_TENANT_LIMITS_JSON --
# "{}" (flat defaults) at the shared-defaults level, the real three-tier JSON only in dev, same
# "shared stays off/generic, only values-dev.yaml turns it on with real numbers" pattern this
# project already used for gateway.enabled itself (ADR-30)
if grep -q 'GATEWAY_TENANT_LIMITS_JSON: "{}"' helm/ai-platform/values.yaml; then
  ok "values.yaml's shared default for GATEWAY_TENANT_LIMITS_JSON is the empty, flat-defaults '{}'"
else
  bad "values.yaml is missing GATEWAY_TENANT_LIMITS_JSON's '{}' shared default"
fi
if grep -q 'GATEWAY_TENANT_LIMITS_JSON' helm/ai-platform/values-dev.yaml \
  && grep -q '"acme"' helm/ai-platform/values-dev.yaml \
  && grep -q '"globex"' helm/ai-platform/values-dev.yaml; then
  ok "values-dev.yaml configures real acme/globex tenant-limit overrides"
else
  bad "values-dev.yaml is missing GATEWAY_TENANT_LIMITS_JSON or the acme/globex overrides"
fi
if have python3; then
  if python3 -c "
import re, yaml, json
doc = yaml.safe_load(open('helm/ai-platform/values-dev.yaml'))
raw = doc['gateway']['config']['GATEWAY_TENANT_LIMITS_JSON']
parsed = json.loads(raw)
assert set(parsed) == {'acme', 'globex'}, parsed
"; then
    ok "values-dev.yaml's folded-scalar GATEWAY_TENANT_LIMITS_JSON parses as valid JSON for exactly acme/globex"
  else
    bad "values-dev.yaml's GATEWAY_TENANT_LIMITS_JSON does not parse as the expected JSON (see stderr above)"
  fi
else
  bad "python3 not found -- cannot check values-dev.yaml's GATEWAY_TENANT_LIMITS_JSON folded scalar"
fi

# 116. deploy/platform/gateway/api-keys.dev.example.json lists all three tenants (demo/acme/globex),
# not just the one Phase 12 shipped with
GW_KEYS_EXAMPLE="deploy/platform/gateway/api-keys.dev.example.json"
if grep -q '"demo"' "$GW_KEYS_EXAMPLE" && grep -q '"acme"' "$GW_KEYS_EXAMPLE" \
  && grep -q '"globex"' "$GW_KEYS_EXAMPLE"; then
  ok "$GW_KEYS_EXAMPLE lists all three Phase 14 tenants"
else
  bad "$GW_KEYS_EXAMPLE is missing one of demo/acme/globex"
fi

# 117. scripts/verify/tenant-tiers.sh exists, is executable, and asserts the acme > demo > globex
# tier ordering -- the one new check this phase adds beyond helm-smoke's existing contract check
TENANT_TIERS_SCRIPT="scripts/verify/tenant-tiers.sh"
if [[ -f "$TENANT_TIERS_SCRIPT" && -x "$TENANT_TIERS_SCRIPT" ]]; then
  ok "$TENANT_TIERS_SCRIPT exists and is executable"
  if grep -q 'acme_ok.*-gt.*demo_ok' "$TENANT_TIERS_SCRIPT" && grep -q 'demo_ok.*-gt.*globex_ok' "$TENANT_TIERS_SCRIPT"; then
    ok "$TENANT_TIERS_SCRIPT asserts acme > demo > globex"
  else
    bad "$TENANT_TIERS_SCRIPT does not assert the expected acme > demo > globex ordering"
  fi
else
  bad "$TENANT_TIERS_SCRIPT is missing or not executable"
fi

# 118. Makefile: tenants-smoke target exists
if grep -qE '^tenants-smoke:' Makefile; then
  ok "Makefile target: tenants-smoke"
else
  bad "Makefile is missing target: tenants-smoke"
fi

# 119. README.md / ADR / component-qa / docs/multitenancy.md all gained a Phase 14 section --
# same pattern as check 112's Phase 13 equivalent. docs/troubleshooting.md WAS deliberately left
# unchecked here while Phase 14 had not yet had its first real target-machine run -- it has
# since (acme (42) > demo (23) > globex (9), three real bugs found and fixed for real), so this
# now checks it too, same as every other phase at this point in the file's own history. Leaving
# the old comment's reasoning in place above this update, rather than deleting it, is deliberate
# -- it is still correct about why the check was absent earlier, just no longer about today.
if grep -E '^\| 14 \|' docs/status.md | grep -qv 'Planned'; then
  ok "README.md Phase 14 status row has moved on from 'Planned'"
else
  bad "README.md's Phase 14 status row still says Planned (or the row is missing/reworded)"
fi
if grep -q 'ADR-32' docs/adr/README.md 2>/dev/null; then
  ok "docs/adr/README.md documents ADR-32"
else
  bad "docs/adr/README.md is missing ADR-32 (multi-tenancy decisions)"
fi
for f in docs/troubleshooting.md docs/component-qa.md; do
  if grep -qi 'phase 14' "$f" 2>/dev/null; then
    ok "$f has a Phase 14 section"
  else
    bad "$f is missing a Phase 14 section"
  fi
done
if [[ -f docs/multitenancy.md ]]; then
  ok "docs/multitenancy.md exists"
else
  bad "docs/multitenancy.md is missing"
fi

# --- Phase 15: Security / supply chain (Sealed Secrets, egress NetworkPolicy) ------------------
# Session 1 of this phase (ADR-33 Sealed Secrets, ADR-34 egress NetworkPolicy) -- Cosign signing
# and the Kyverno admission policy are this phase's remaining scope and have no checks yet; they
# get their own block here once that session's own files exist.

# 120. the sealed-secrets controller's platform files exist and parse as valid YAML
SS_DIR="deploy/platform/sealed-secrets"
if [[ -f "$SS_DIR/namespace.yaml" && -f "$SS_DIR/sealed-secrets-values.yaml" ]]; then
  ok "exists: $SS_DIR/namespace.yaml and sealed-secrets-values.yaml"
else
  bad "$SS_DIR is missing namespace.yaml or sealed-secrets-values.yaml"
fi
if have python3; then
  for f in "$SS_DIR/namespace.yaml" "$SS_DIR/sealed-secrets-values.yaml"; do
    if python3 -c "
import yaml
list(yaml.safe_load_all(open('$f')))
" 2>/dev/null; then
      ok "$f parses as valid YAML"
    else
      bad "$f does not parse as valid YAML"
    fi
  done
fi
if grep -q 'enforce: baseline' "$SS_DIR/namespace.yaml" 2>/dev/null; then
  ok "$SS_DIR/namespace.yaml enforces Pod Security 'baseline'"
else
  bad "$SS_DIR/namespace.yaml does not enforce Pod Security 'baseline'"
fi
if grep -q 'namespacedRoles: true' "$SS_DIR/sealed-secrets-values.yaml" 2>/dev/null \
  && grep -q 'clusterRole: false' "$SS_DIR/sealed-secrets-values.yaml" 2>/dev/null; then
  ok "$SS_DIR/sealed-secrets-values.yaml scopes the controller to namespaced RBAC, not its cluster-wide default"
else
  bad "$SS_DIR/sealed-secrets-values.yaml is missing rbac.namespacedRoles/clusterRole (controller would default to cluster-wide secrets access)"
fi

# 121. scripts/bootstrap/sealed-secrets.sh and scripts/deploy/seal-gateway-secret.sh exist, are
# executable, and implement their stated verb sets
SS_SCRIPT="scripts/bootstrap/sealed-secrets.sh"
SEAL_SCRIPT="scripts/deploy/seal-gateway-secret.sh"
if [[ -x "$SS_SCRIPT" ]]; then
  ok "$SS_SCRIPT exists and is executable"
  if grep -q 'cmd_install' "$SS_SCRIPT" && grep -q 'cmd_fetch_cert' "$SS_SCRIPT" && grep -q 'cmd_uninstall' "$SS_SCRIPT"; then
    ok "$SS_SCRIPT implements install/status/fetch-cert/uninstall"
  else
    bad "$SS_SCRIPT is missing one of install/status/fetch-cert/uninstall"
  fi
else
  bad "$SS_SCRIPT is missing or not executable"
fi
if [[ -x "$SEAL_SCRIPT" ]]; then
  ok "$SEAL_SCRIPT exists and is executable"
  if grep -q 'kubeseal' "$SEAL_SCRIPT" && grep -q 'KEYS_FILE=' "$SEAL_SCRIPT" && grep -q 'api-keys' "$SEAL_SCRIPT"; then
    ok "$SEAL_SCRIPT seals the real local api-keys file with kubeseal, not a fabricated one"
  else
    bad "$SEAL_SCRIPT does not reference both kubeseal and the real local api-keys file"
  fi
else
  bad "$SEAL_SCRIPT is missing or not executable"
fi

# 122. the chart's SealedSecret/plain-Secret paths are mutually exclusive, and off by default
if grep -q 'and .Values.gateway.enabled (not .Values.sealedSecrets.enabled)' helm/ai-platform/templates/gateway-secret.yaml; then
  ok "gateway-secret.yaml only renders when sealedSecrets.enabled is false"
else
  bad "gateway-secret.yaml is missing its sealedSecrets.enabled guard (could double-render alongside gateway-sealedsecret.yaml)"
fi
if [[ -f helm/ai-platform/templates/gateway-sealedsecret.yaml ]] \
  && grep -q 'and .Values.gateway.enabled .Values.sealedSecrets.enabled' helm/ai-platform/templates/gateway-sealedsecret.yaml \
  && grep -q 'kind: SealedSecret' helm/ai-platform/templates/gateway-sealedsecret.yaml; then
  ok "gateway-sealedsecret.yaml exists and renders a SealedSecret only when both gateway and sealedSecrets are enabled"
else
  bad "gateway-sealedsecret.yaml is missing, or missing its guard, or not a SealedSecret"
fi
if grep -A2 '^sealedSecrets:' helm/ai-platform/values.yaml | grep -q 'enabled: false'; then
  ok "values.yaml defaults sealedSecrets.enabled to false"
else
  bad "values.yaml does not default sealedSecrets.enabled to false"
fi

# 123. egress NetworkPolicy: off by default, on in dev, with the expected allow-list destinations
if grep -A2 '^  egress:' helm/ai-platform/values.yaml | grep -q 'enabled: false'; then
  ok "values.yaml defaults networkPolicy.egress.enabled to false"
else
  bad "values.yaml does not default networkPolicy.egress.enabled to false"
fi
if grep -q 'networkPolicy:' helm/ai-platform/values-dev.yaml && grep -A2 'networkPolicy:' helm/ai-platform/values-dev.yaml | grep -q 'enabled: true'; then
  ok "values-dev.yaml turns networkPolicy.egress.enabled on"
else
  bad "values-dev.yaml does not turn networkPolicy.egress.enabled on"
fi
if grep -q 'ai-service-allow-egress' helm/ai-platform/templates/networkpolicy.yaml \
  && grep -q 'egress.modelServingNamespace' helm/ai-platform/templates/networkpolicy.yaml \
  && grep -q 'egress.observabilityNamespace' helm/ai-platform/templates/networkpolicy.yaml; then
  ok "networkpolicy.yaml defines ai-service-allow-egress with model-serving and observability destinations"
else
  bad "networkpolicy.yaml is missing ai-service-allow-egress or one of its expected destinations"
fi
if grep -q 'ai-gateway-allow-egress' helm/ai-platform/templates/gateway-networkpolicy.yaml; then
  ok "gateway-networkpolicy.yaml defines ai-gateway-allow-egress"
else
  bad "gateway-networkpolicy.yaml is missing ai-gateway-allow-egress"
fi

# 124. versions.env: kubeseal pinned with a sandbox-computed (not published-checksums-file)
# digest for both architectures this project supports
if grep -q '^KUBESEAL_VERSION=' versions.env && grep -q '^KUBESEAL_SHA256_AMD64=' versions.env && grep -q '^KUBESEAL_SHA256_ARM64=' versions.env; then
  ok "versions.env pins KUBESEAL_VERSION and both architectures' checksums"
else
  bad "versions.env is missing KUBESEAL_VERSION or one of KUBESEAL_SHA256_AMD64/ARM64"
fi
if grep -q 'install_kubeseal' scripts/bootstrap/install-tools.sh && grep -q 'kubeseal)' scripts/lib/common.sh; then
  ok "install-tools.sh and common.sh's tool_version() both know about kubeseal"
else
  bad "install-tools.sh or common.sh's tool_version() is missing kubeseal support"
fi

# 125. Makefile: the five new Phase 15 targets exist
for target in sealed-secrets-install sealed-secrets-status sealed-secrets-fetch-cert sealed-secrets-uninstall gateway-seal; do
  if grep -qE "^${target}:" Makefile; then
    ok "Makefile target: $target"
  else
    bad "Makefile is missing target: $target"
  fi
done

# 126. README.md / ADR / docs/security/*.md all gained Phase 15 material. docs/troubleshooting.md
# is deliberately NOT checked here yet, same reasoning check 119's own comment gives for why it
# was once absent for Phase 14: this phase has not yet had its first real target-machine run, so
# there is nothing real to put there yet.
if grep -E '^\| 15 \|' docs/status.md | grep -qv 'Planned'; then
  ok "README.md Phase 15 status row has moved on from 'Planned'"
else
  bad "README.md's Phase 15 status row still says Planned (or the row is missing/reworded)"
fi
if grep -q 'ADR-33' docs/adr/README.md 2>/dev/null && grep -q 'ADR-34' docs/adr/README.md 2>/dev/null; then
  ok "docs/adr/README.md documents ADR-33 and ADR-34"
else
  bad "docs/adr/README.md is missing ADR-33 (Sealed Secrets) or ADR-34 (egress NetworkPolicy)"
fi
if grep -qi 'phase 15' docs/component-qa.md 2>/dev/null; then
  ok "docs/component-qa.md has a Phase 15 section"
else
  bad "docs/component-qa.md is missing a Phase 15 section"
fi
if [[ -f docs/security/secrets-management.md && -f docs/security/network-policy.md ]]; then
  ok "docs/security/secrets-management.md and docs/security/network-policy.md both exist"
else
  bad "docs/security/ is missing secrets-management.md or network-policy.md"
fi

# --- Phase 15 session 2: Cosign keyless signing, Kyverno admission policy ----------------------
# Same "no cluster, no real CI run yet" status as session 1's own checks above until the first
# real GitHub Actions run — these only verify the sandbox-side shape (files exist, reference each
# other correctly), never anything that needs a cluster or a real signature.

# 127. versions.env: cosign pinned with checksums read from a real downloaded checksums.txt
# (unlike kubeseal's sandbox-computed exception), plus the Kyverno chart repo/version pair
# (version deliberately left unpinned, same two-step as SEALED_SECRETS_CHART_VERSION)
if grep -q '^COSIGN_VERSION=' versions.env && grep -q '^COSIGN_SHA256_AMD64=' versions.env && grep -q '^COSIGN_SHA256_ARM64=' versions.env; then
  ok "versions.env pins COSIGN_VERSION and both architectures' checksums"
else
  bad "versions.env is missing COSIGN_VERSION or one of COSIGN_SHA256_AMD64/ARM64"
fi
if grep -q '^KYVERNO_HELM_REPO=' versions.env && grep -q '^KYVERNO_CHART_VERSION=' versions.env; then
  ok "versions.env declares KYVERNO_HELM_REPO and KYVERNO_CHART_VERSION (the latter deliberately unpinned until a real install)"
else
  bad "versions.env is missing KYVERNO_HELM_REPO or the KYVERNO_CHART_VERSION line"
fi

# 128. install-tools.sh/common.sh both know about cosign, the same way they already know kubeseal
if grep -q 'install_cosign' scripts/bootstrap/install-tools.sh && grep -q 'cosign)' scripts/lib/common.sh; then
  ok "install-tools.sh and common.sh's tool_version() both know about cosign"
else
  bad "install-tools.sh or common.sh's tool_version() is missing cosign support"
fi

# 129. image.sh's cmd_publish prints a parseable digest line for the CI publish job to sign
if grep -q 'GHCR_IMAGE_DIGEST' scripts/build/image.sh; then
  ok "image.sh's cmd_publish prints a GHCR_IMAGE_DIGEST= line for Cosign to sign"
else
  bad "image.sh's cmd_publish does not print a parseable digest — nothing for the CI publish job's cosign step to sign"
fi

# 130. ci.yml's publish job: id-token: write (needed for keyless OIDC) and an actual cosign sign step
if grep -q 'id-token: write' .github/workflows/ci.yml && grep -q 'cosign sign' .github/workflows/ci.yml; then
  ok "ci.yml's publish job has id-token: write and a cosign sign step"
else
  bad "ci.yml's publish job is missing id-token: write or a cosign sign step"
fi
if grep -q 'install-tools.sh --only cosign' .github/workflows/ci.yml; then
  ok "ci.yml installs cosign the same way gitleaks/actionlint already are (--only, pinned, checksum-verified), not a marketplace action"
else
  bad "ci.yml does not install cosign via install-tools.sh --only cosign"
fi

# 131. the Kyverno platform files exist, and the policy is a template holding a placeholder,
# never a pre-resolved owner/repo value baked in and committed
KY_DIR="deploy/platform/kyverno"
if [[ -f "$KY_DIR/namespace.yaml" && -f "$KY_DIR/kyverno-values.yaml" && -f "$KY_DIR/policies/verify-ai-service-images.yaml.tmpl" ]]; then
  ok "exists: $KY_DIR/namespace.yaml, kyverno-values.yaml and the policy template"
else
  bad "$KY_DIR is missing namespace.yaml, kyverno-values.yaml or the policy template"
fi
for f in "$KY_DIR/namespace.yaml" "$KY_DIR/kyverno-values.yaml"; do
  if [[ -f "$f" ]] && python3 -c "import yaml, sys; yaml.safe_load(open(sys.argv[1]))" "$f" 2>/dev/null; then
    ok "$f parses as valid YAML"
  else
    bad "$f is missing or does not parse as valid YAML"
  fi
done
if grep -q '__POLARIS_OWNER_REPO__' "$KY_DIR/policies/verify-ai-service-images.yaml.tmpl" 2>/dev/null \
  && grep -q 'verifyImages' "$KY_DIR/policies/verify-ai-service-images.yaml.tmpl" 2>/dev/null; then
  ok "the policy template uses the __POLARIS_OWNER_REPO__ placeholder (never a resolved, committed value) and defines verifyImages"
else
  bad "the policy template is missing the __POLARIS_OWNER_REPO__ placeholder or a verifyImages rule"
fi

# 132. scripts/bootstrap/kyverno.sh and scripts/verify/cosign-verify.sh exist, are executable,
# and reference the real mechanisms they claim to (never applying a resolved file from disk)
KY_SCRIPT="scripts/bootstrap/kyverno.sh"
if [[ -x "$KY_SCRIPT" ]] && grep -q 'apply-policy' "$KY_SCRIPT" && grep -q 'verify-demo' "$KY_SCRIPT" \
  && grep -q "kctl apply -f -" "$KY_SCRIPT"; then
  ok "$KY_SCRIPT is executable and applies the rendered policy from stdin, never a file on disk"
else
  bad "$KY_SCRIPT is missing, not executable, or does not apply-policy/verify-demo via stdin"
fi
COSIGN_VERIFY_SCRIPT="scripts/verify/cosign-verify.sh"
if [[ -x "$COSIGN_VERIFY_SCRIPT" ]] && grep -q 'certificate-identity' "$COSIGN_VERIFY_SCRIPT" && grep -q 'certificate-oidc-issuer' "$COSIGN_VERIFY_SCRIPT"; then
  ok "$COSIGN_VERIFY_SCRIPT is executable and verifies by certificate identity + OIDC issuer, not a bare 'cosign verify' with no identity pinned"
else
  bad "$COSIGN_VERIFY_SCRIPT is missing, not executable, or does not pin --certificate-identity/--certificate-oidc-issuer"
fi

# 133. Makefile: the six new Phase 15 session 2 targets exist
for target in cosign-verify kyverno-install kyverno-status kyverno-apply-policy kyverno-verify-demo kyverno-uninstall; do
  if grep -qE "^${target}:" Makefile; then
    ok "Makefile target: $target"
  else
    bad "Makefile is missing target: $target"
  fi
done

# 134. README.md / ADR / docs/security/*.md all gained Phase 15 session 2 material
if grep -q 'ADR-35' docs/adr/README.md 2>/dev/null && grep -q 'ADR-36' docs/adr/README.md 2>/dev/null; then
  ok "docs/adr/README.md documents ADR-35 and ADR-36"
else
  bad "docs/adr/README.md is missing ADR-35 (Cosign signing) or ADR-36 (Kyverno admission policy)"
fi
if [[ -f docs/security/image-signing.md && -f docs/security/admission-policy.md ]]; then
  ok "docs/security/image-signing.md and docs/security/admission-policy.md both exist"
else
  bad "docs/security/ is missing image-signing.md or admission-policy.md"
fi
if grep -E '^\| 15 \|' docs/status.md | grep -qi 'session 2'; then
  ok "README.md's Phase 15 status row mentions session 2"
else
  bad "README.md's Phase 15 status row does not mention session 2"
fi

# --- Phase 16: AI governance (declared model/prompt/deployment/config version registry) -------
# Pure-Python side is fully exercised by app/ai_service's own pytest suite (183 tests, 99.32%
# coverage) -- these checks only verify the sandbox-side shape: the manifest exists and parses,
# it does not silently drift from versions.env, and the Helm/doc/ADR trail is all actually there.
# The Helm-chart half (a real helm upgrade injecting these values into a running Pod) is
# explicitly NOT checked here -- this sandbox has no helm binary and no cluster; see
# docs/ai-governance.md section 6.

# 135. the governance manifest and its prompt file exist and the manifest parses as valid JSON
GOV_DIR="app/ai_service/src/ai_service/governance"
if [[ -f "$GOV_DIR/manifest.json" && -f "$GOV_DIR/prompts/v1-system.txt" ]]; then
  ok "exists: $GOV_DIR/manifest.json and $GOV_DIR/prompts/v1-system.txt"
else
  bad "$GOV_DIR is missing manifest.json or prompts/v1-system.txt"
fi
if python3 -c "import json, sys; json.load(open(sys.argv[1]))" "$GOV_DIR/manifest.json" 2>/dev/null; then
  ok "$GOV_DIR/manifest.json parses as valid JSON"
else
  bad "$GOV_DIR/manifest.json is missing or does not parse as valid JSON"
fi

# 136. manifest.json's models.openai_compat must equal versions.env's OLLAMA_MODEL exactly -- the
# declared version and the thing scripts/bootstrap actually install must never silently drift
# apart, same discipline as check 86's values-dev.yaml/OLLAMA_MODEL comparison
GOV_OPENAI_MODEL="$(python3 -c "import json; print(json.load(open('$GOV_DIR/manifest.json'))['models']['openai_compat'])" 2>/dev/null || true)"
if [[ -n "$GOV_OPENAI_MODEL" && "$GOV_OPENAI_MODEL" == "${OLLAMA_MODEL:-__unset__}" ]]; then
  ok "manifest.json's models.openai_compat matches versions.env's OLLAMA_MODEL ($GOV_OPENAI_MODEL)"
else
  bad "manifest.json's models.openai_compat ('$GOV_OPENAI_MODEL') must equal versions.env's OLLAMA_MODEL ('${OLLAMA_MODEL:-}') exactly"
fi

# 137. pyproject.toml actually ships the manifest/prompt files inside the built wheel -- a
# package-data declaration that silently stops matching real files would build a wheel with no
# governance directory inside it and fail only at runtime, inside the real container image
if grep -q 'ai_service = \["governance/manifest.json", "governance/prompts/\*.txt"\]' app/ai_service/pyproject.toml; then
  ok "pyproject.toml's [tool.setuptools.package-data] ships governance/manifest.json and governance/prompts/*.txt"
else
  bad "app/ai_service/pyproject.toml is missing the governance package-data declaration"
fi

# 138. helm/ai-platform/templates/configmap.yaml injects both new values from the real sources
# named in docs/ai-governance.md (image.tag / Chart.Version), never a hardcoded placeholder
CM="helm/ai-platform/templates/configmap.yaml"
if grep -q 'POLARIS_DEPLOYMENT_VERSION:.*\.Values\.image\.tag' "$CM" && grep -q 'POLARIS_CONFIG_VERSION:.*\.Chart\.Version' "$CM"; then
  ok "$CM sets POLARIS_DEPLOYMENT_VERSION from .Values.image.tag and POLARIS_CONFIG_VERSION from .Chart.Version"
else
  bad "$CM is missing POLARIS_DEPLOYMENT_VERSION (from .Values.image.tag) or POLARIS_CONFIG_VERSION (from .Chart.Version)"
fi

# 139. README.md / ADR / docs/ai-governance.md / docs/component-qa.md all gained Phase 16
# material -- same pattern as check 134's Phase 15 session 2 equivalent
if grep -q 'ADR-37' docs/adr/README.md 2>/dev/null; then
  ok "docs/adr/README.md documents ADR-37"
else
  bad "docs/adr/README.md is missing ADR-37 (AI governance)"
fi
if [[ -f docs/ai-governance.md ]]; then
  ok "docs/ai-governance.md exists"
else
  bad "docs/ai-governance.md is missing"
fi
if grep -qi 'phase 16' docs/component-qa.md 2>/dev/null; then
  ok "docs/component-qa.md has a Phase 16 section"
else
  bad "docs/component-qa.md is missing a Phase 16 section"
fi
if grep -E '^\| 16' docs/status.md | grep -qvi 'planned'; then
  ok "README.md's Phase 16 status row has moved on from 'Planned'"
else
  bad "README.md's Phase 16 status row still says Planned (or the row is missing/reworded)"
fi

# --- Phase 17: AI evaluation (golden dataset, keyword-presence score, Pushgateway) -------------
# eval/'s own pure-Python logic is fully exercised by its own pytest suite (44 tests, 99.15%
# coverage) -- these checks only verify the sandbox-side shape: the dataset/harness files exist
# and the dataset parses, and the Pushgateway/dashboard platform pieces are statically sane. A
# real helm install and a real eval run against polaris-dev are this phase's target-machine step
# -- this sandbox has no helm binary and no cluster; see docs/ai-evaluation.md section 6.

# 140. the golden dataset and every eval_harness module exist, and the dataset parses as JSON
EVAL_DIR_CHECK="eval"
if [[ -f "$EVAL_DIR_CHECK/golden_dataset.json" ]] && python3 -c "import json, sys; json.load(open(sys.argv[1]))" "$EVAL_DIR_CHECK/golden_dataset.json" 2>/dev/null; then
  ok "$EVAL_DIR_CHECK/golden_dataset.json exists and parses as valid JSON"
else
  bad "$EVAL_DIR_CHECK/golden_dataset.json is missing or does not parse as valid JSON"
fi
EVAL_SRC="$EVAL_DIR_CHECK/src/eval_harness"
missing_eval_modules=""
for f in dataset.py scoring.py runner.py client.py pushgateway.py cli.py; do
  [[ -f "$EVAL_SRC/$f" ]] || missing_eval_modules+=" $f"
done
if [[ -z "$missing_eval_modules" ]]; then
  ok "$EVAL_SRC has all six eval_harness modules"
else
  bad "$EVAL_SRC is missing:$missing_eval_modules"
fi
if [[ -f "$EVAL_DIR_CHECK/pyproject.toml" && -f "$EVAL_DIR_CHECK/requirements.txt" && -f "$EVAL_DIR_CHECK/requirements-dev.txt" ]]; then
  ok "$EVAL_DIR_CHECK has pyproject.toml, requirements.txt and requirements-dev.txt"
else
  bad "$EVAL_DIR_CHECK is missing pyproject.toml, requirements.txt or requirements-dev.txt"
fi

# 141. deploy/platform/pushgateway/ parses as YAML and sets the two confirmed, real chart fields
PG_DIR="deploy/platform/pushgateway"
if [[ -f "$PG_DIR/namespace.yaml" && -f "$PG_DIR/pushgateway-values.yaml" ]]; then
  ok "exists: $PG_DIR/namespace.yaml and pushgateway-values.yaml"
else
  bad "$PG_DIR is missing namespace.yaml or pushgateway-values.yaml"
fi
for f in "$PG_DIR/namespace.yaml" "$PG_DIR/pushgateway-values.yaml"; do
  if [[ -f "$f" ]] && python3 -c "import yaml, sys; yaml.safe_load(open(sys.argv[1]))" "$f" 2>/dev/null; then
    ok "$f parses as valid YAML"
  else
    bad "$f is missing or does not parse as valid YAML"
  fi
done
if grep -q 'honorLabels: true' "$PG_DIR/pushgateway-values.yaml" 2>/dev/null; then
  ok "pushgateway-values.yaml sets serviceMonitor.honorLabels: true (ADR-38 -- without it the pushed job/instance labels would be overwritten)"
else
  bad "pushgateway-values.yaml is missing serviceMonitor.honorLabels: true"
fi

# 142. the eval dashboard JSON is valid, and the ConfigMap's embedded copy matches it byte-for-byte
# -- same drift check as check 67's ai-service-dashboard.json/finops-dashboard.json equivalents
EVAL_DASHBOARD_JSON="deploy/platform/eval/dashboards/eval-dashboard.json"
EVAL_DASHBOARD_CONFIGMAP="deploy/platform/eval/dashboards/eval-dashboard-configmap.yaml"
if have python3 && [[ -f "$EVAL_DASHBOARD_JSON" && -f "$EVAL_DASHBOARD_CONFIGMAP" ]]; then
  if EVAL_DASHBOARD_JSON="$EVAL_DASHBOARD_JSON" EVAL_DASHBOARD_CONFIGMAP="$EVAL_DASHBOARD_CONFIGMAP" python3 -c "
import json, os, sys
json_path = os.environ['EVAL_DASHBOARD_JSON']
configmap_path = os.environ['EVAL_DASHBOARD_CONFIGMAP']
with open(json_path) as f:
    want = json.load(f)
import yaml
with open(configmap_path) as f:
    doc = yaml.safe_load(f)
got = json.loads(doc['data']['eval-dashboard.json'])
sys.exit(0 if want == got else 1)
"; then
    ok "eval dashboard ConfigMap matches eval-dashboard.json (run 'make pushgateway-dashboard-configmap' if not)"
  else
    bad "eval dashboard ConfigMap has drifted from eval-dashboard.json -- run 'make pushgateway-dashboard-configmap'"
  fi
else
  bad "$EVAL_DASHBOARD_JSON or $EVAL_DASHBOARD_CONFIGMAP is missing"
fi

# 143. scripts/bootstrap/pushgateway.sh exists, is executable, and implements the full subcommand set
PG_SCRIPT="scripts/bootstrap/pushgateway.sh"
if [[ -x "$PG_SCRIPT" ]] && grep -q 'cmd_install' "$PG_SCRIPT" && grep -q 'cmd_status' "$PG_SCRIPT" \
  && grep -q 'cmd_dashboard_configmap' "$PG_SCRIPT" && grep -q 'cmd_uninstall' "$PG_SCRIPT"; then
  ok "$PG_SCRIPT is executable and implements install/status/dashboard-configmap/uninstall"
else
  bad "$PG_SCRIPT is missing, not executable, or missing one of its subcommands"
fi

# 144. versions.env pins the Pushgateway chart repo/version
if grep -q '^PUSHGATEWAY_HELM_REPO=' versions.env && grep -q '^PUSHGATEWAY_CHART_VERSION=' versions.env; then
  ok "versions.env pins PUSHGATEWAY_HELM_REPO and PUSHGATEWAY_CHART_VERSION"
else
  bad "versions.env is missing PUSHGATEWAY_HELM_REPO or PUSHGATEWAY_CHART_VERSION"
fi

# 145. Makefile: the new Phase 17 targets exist
for target in eval-install eval-lint eval-test eval-check eval-run \
  pushgateway-install pushgateway-status pushgateway-dashboard-configmap pushgateway-uninstall; do
  if grep -qE "^${target}:" Makefile; then
    ok "Makefile target: $target"
  else
    bad "Makefile is missing target: $target"
  fi
done

# 146. README.md / ADR / docs/ai-evaluation.md / docs/component-qa.md all gained Phase 17 material
if grep -q 'ADR-38' docs/adr/README.md 2>/dev/null; then
  ok "docs/adr/README.md documents ADR-38"
else
  bad "docs/adr/README.md is missing ADR-38 (AI evaluation)"
fi
if [[ -f docs/ai-evaluation.md ]]; then
  ok "docs/ai-evaluation.md exists"
else
  bad "docs/ai-evaluation.md is missing"
fi
if grep -qi 'phase 17' docs/component-qa.md 2>/dev/null; then
  ok "docs/component-qa.md has a Phase 17 section"
else
  bad "docs/component-qa.md is missing a Phase 17 section"
fi
if grep -E '^\| 17' docs/status.md | grep -qvi 'planned'; then
  ok "README.md's Phase 17 status row has moved on from 'Planned'"
else
  bad "README.md's Phase 17 status row still says Planned (or the row is missing/reworded)"
fi


# --- Phase 18: progressive delivery (Argo Rollouts canary, analysis-gated) ----------------------
# A real canary controller, a real canary promoting/aborting and the one-time Deployment->Rollout
# migration are this phase's target-machine step -- this sandbox has no helm binary, no Docker
# daemon and no cluster; see docs/progressive-delivery.md. These checks verify the sandbox-side
# shape: the Rollout/AnalysisTemplate chart pieces exist and are internally consistent, the new
# k6 load script and the two verify/bootstrap scripts exist and are executable, and the version
# pins/Makefile targets/docs all gained Phase 18 material.

# 147. ai-service is now a Rollout, not a Deployment: deployment.yaml is gone, rollout.yaml exists
# and actually declares kind: Rollout (not just a renamed file with the old kind left behind)
if [[ -f helm/ai-platform/templates/rollout.yaml ]] && ! [[ -f helm/ai-platform/templates/deployment.yaml ]]; then
  ok "helm/ai-platform/templates/deployment.yaml is gone and rollout.yaml exists"
else
  bad "helm/ai-platform/templates/ still has deployment.yaml, or rollout.yaml is missing"
fi
if grep -q '^kind: Rollout$' helm/ai-platform/templates/rollout.yaml 2>/dev/null \
  && grep -q '^apiVersion: argoproj.io/v1alpha1$' helm/ai-platform/templates/rollout.yaml 2>/dev/null; then
  ok "rollout.yaml declares apiVersion: argoproj.io/v1alpha1, kind: Rollout"
else
  bad "rollout.yaml is missing apiVersion: argoproj.io/v1alpha1 or kind: Rollout"
fi
if grep -q 'setWeight: 50' helm/ai-platform/templates/rollout.yaml 2>/dev/null \
  && grep -q 'ai-service-canary-analysis' helm/ai-platform/templates/rollout.yaml 2>/dev/null \
  && grep -q 'setWeight: 100' helm/ai-platform/templates/rollout.yaml 2>/dev/null; then
  ok "rollout.yaml's canary strategy is setWeight 50 -> analysis (ai-service-canary-analysis) -> setWeight 100"
else
  bad "rollout.yaml is missing the setWeight 50 -> analysis -> setWeight 100 canary steps"
fi

# 148. the AnalysisTemplate exists, parses as YAML, and both metrics define successCondition AND
# failureCondition (ADR-39: a successCondition alone scores an empty Prometheus result Failed,
# not Inconclusive)
ANALYSIS_TEMPLATE="helm/ai-platform/templates/analysistemplate.yaml"
if [[ -f "$ANALYSIS_TEMPLATE" ]] && have helm && helm template ai-platform-static-check helm/ai-platform \
  --show-only templates/analysistemplate.yaml >/dev/null 2>&1; then
  ok "$ANALYSIS_TEMPLATE renders cleanly with helm template"
elif [[ -f "$ANALYSIS_TEMPLATE" ]]; then
  ok "$ANALYSIS_TEMPLATE exists (helm not available in this sandbox to render it -- see docs/progressive-delivery.md)"
else
  bad "$ANALYSIS_TEMPLATE is missing"
fi
if grep -c 'successCondition:' "$ANALYSIS_TEMPLATE" 2>/dev/null | grep -q '^2$' \
  && grep -c 'failureCondition:' "$ANALYSIS_TEMPLATE" 2>/dev/null | grep -q '^2$'; then
  ok "$ANALYSIS_TEMPLATE's two metrics (success-rate, latency-p95) both define successCondition and failureCondition"
else
  bad "$ANALYSIS_TEMPLATE is missing a successCondition/failureCondition pair on one of its two metrics"
fi
if grep -q 'name: success-rate' "$ANALYSIS_TEMPLATE" 2>/dev/null && grep -q 'name: latency-p95' "$ANALYSIS_TEMPLATE" 2>/dev/null; then
  ok "$ANALYSIS_TEMPLATE defines the success-rate and latency-p95 metrics"
else
  bad "$ANALYSIS_TEMPLATE is missing the success-rate or latency-p95 metric"
fi

# 149. per-environment latency-p95 thresholds are baked in at Helm-render time, not left to Argo
# Rollouts' own {{args.X}} runtime templating (would collide with Helm's own {{ }} syntax) --
# values-dev.yaml gets the real Ollama-CPU number (5s), values-staging/-prod get the mock number
# (0.3s); values.yaml's own base default is deliberately empty so a missing per-env override
# fails fast via the `required` guard in analysistemplate.yaml, not a silent wrong threshold.
if grep -q 'latencyP95ThresholdSeconds: ""' helm/ai-platform/values.yaml 2>/dev/null; then
  ok "values.yaml's own rollout.analysis.latencyP95ThresholdSeconds default is empty (forces every env to set a real one)"
else
  bad "values.yaml's rollout.analysis.latencyP95ThresholdSeconds is missing or not empty"
fi
if grep -q 'latencyP95ThresholdSeconds: "5"' helm/ai-platform/values-dev.yaml 2>/dev/null; then
  ok "values-dev.yaml sets rollout.analysis.latencyP95ThresholdSeconds to 5 (the real Ollama-CPU backend)"
else
  bad "values-dev.yaml is missing rollout.analysis.latencyP95ThresholdSeconds: \"5\""
fi
missing_mock_threshold=""
for f in values-staging.yaml values-prod.yaml; do
  grep -q 'latencyP95ThresholdSeconds: "0.3"' "helm/ai-platform/$f" 2>/dev/null || missing_mock_threshold+=" $f"
done
if [[ -z "$missing_mock_threshold" ]]; then
  ok "values-staging.yaml and values-prod.yaml both set rollout.analysis.latencyP95ThresholdSeconds to 0.3 (the mock backend)"
else
  bad "missing rollout.analysis.latencyP95ThresholdSeconds: \"0.3\" in:$missing_mock_threshold"
fi

# 150. the k6 load script and the two new shell scripts exist and are executable/well-formed
if [[ -f scripts/load/chat-load.js ]] && grep -q 'export default function' scripts/load/chat-load.js; then
  ok "scripts/load/chat-load.js exists and defines a default export (k6's entry point)"
else
  bad "scripts/load/chat-load.js is missing or does not define a default export"
fi
ARGO_SCRIPT="scripts/bootstrap/argo-rollouts.sh"
if [[ -x "$ARGO_SCRIPT" ]] && grep -q 'cmd_install' "$ARGO_SCRIPT" && grep -q 'cmd_status' "$ARGO_SCRIPT" \
  && grep -q 'cmd_dashboard' "$ARGO_SCRIPT" && grep -q 'cmd_uninstall' "$ARGO_SCRIPT"; then
  ok "$ARGO_SCRIPT is executable and implements install/status/dashboard/uninstall"
else
  bad "$ARGO_SCRIPT is missing, not executable, or missing one of its subcommands"
fi
CANARY_SCRIPT="scripts/verify/canary-demo.sh"
if [[ -x "$CANARY_SCRIPT" ]] && grep -q '\-\-good' "$CANARY_SCRIPT" && grep -q '\-\-bad' "$CANARY_SCRIPT" \
  && grep -q 'cmd_good' "$CANARY_SCRIPT" && grep -q 'cmd_bad' "$CANARY_SCRIPT"; then
  ok "$CANARY_SCRIPT is executable and implements --good/--bad"
else
  bad "$CANARY_SCRIPT is missing, not executable, or missing --good/--bad"
fi
if grep -q 'ENV.*==.*dev' "$CANARY_SCRIPT" 2>/dev/null && grep -q '19999' "$CANARY_SCRIPT" 2>/dev/null \
  && grep -q 'POLARIS_OPENAI_BASE_URL' "$CANARY_SCRIPT" 2>/dev/null; then
  ok "$CANARY_SCRIPT points --bad --env dev at an unreachable Ollama port (19999), not a MockBackend refusal (Phase 19/ADR-40)"
else
  bad "$CANARY_SCRIPT is missing its --bad/--env dev fault lever (should point POLARIS_OPENAI_BASE_URL at port 19999)"
fi

# 151. if shellcheck is available, both new scripts pass it (same bar as every earlier phase's
# scripts)
if have shellcheck; then
  if shellcheck -x -P SCRIPTDIR "$ARGO_SCRIPT" "$CANARY_SCRIPT" >/dev/null 2>&1; then
    ok "shellcheck: $ARGO_SCRIPT and $CANARY_SCRIPT are clean"
  else
    bad "shellcheck found issues in $ARGO_SCRIPT or $CANARY_SCRIPT"
  fi
else
  ok "shellcheck not installed in this sandbox -- skipping (not this phase's gap)"
fi

# 152. versions.env pins Argo Rollouts (controller + kubectl plugin) and k6, each with real
# sha256 checksums computed from actual downloaded assets, not copied from a page uncritically
missing_pins=""
for var in ARGO_ROLLOUTS_VERSION ARGO_ROLLOUTS_INSTALL_SHA256 ARGO_ROLLOUTS_KUBECTL_PLUGIN_SHA256_AMD64 \
  ARGO_ROLLOUTS_KUBECTL_PLUGIN_SHA256_ARM64 K6_VERSION K6_SHA256_AMD64 K6_SHA256_ARM64; do
  grep -q "^${var}=" versions.env || missing_pins+=" $var"
done
if [[ -z "$missing_pins" ]]; then
  ok "versions.env pins ARGO_ROLLOUTS_VERSION/K6_VERSION and their checksums"
else
  bad "versions.env is missing:$missing_pins"
fi

# 153. scripts/lib/common.sh's tool_version() knows about k6 and kubectl-argo-rollouts
if grep -q 'k6' scripts/lib/common.sh 2>/dev/null && grep -q 'kubectl-argo-rollouts' scripts/lib/common.sh 2>/dev/null; then
  ok "scripts/lib/common.sh's tool_version() has cases for k6 and kubectl-argo-rollouts"
else
  bad "scripts/lib/common.sh's tool_version() is missing a case for k6 or kubectl-argo-rollouts"
fi

# 154. Makefile: the new Phase 18 targets exist
for target in rollout-install rollout-status rollout-dashboard rollout-uninstall canary-demo-good canary-demo-bad; do
  if grep -qE "^${target}:" Makefile; then
    ok "Makefile target: $target"
  else
    bad "Makefile is missing target: $target"
  fi
done

# 155. README.md / ADR / docs/progressive-delivery.md / docs/component-qa.md all gained Phase 18
# material
if grep -q 'ADR-39' docs/adr/README.md 2>/dev/null; then
  ok "docs/adr/README.md documents ADR-39"
else
  bad "docs/adr/README.md is missing ADR-39 (progressive delivery)"
fi
if [[ -f docs/progressive-delivery.md ]]; then
  ok "docs/progressive-delivery.md exists"
else
  bad "docs/progressive-delivery.md is missing"
fi
if grep -qi 'phase 18' docs/component-qa.md 2>/dev/null; then
  ok "docs/component-qa.md has a Phase 18 section"
else
  bad "docs/component-qa.md is missing a Phase 18 section"
fi
if grep -E '^\| 18 ' docs/status.md | grep -qvi 'planned'; then
  ok "README.md's Phase 18 status row has moved on from 'Planned'"
else
  bad "README.md's Phase 18 status row still says Planned (or the row is missing/reworded)"
fi

# 156. the two new Phase 19 demo scripts exist and implement their real interfaces
TENANT_SCRIPT="scripts/demo/tenant-regression.sh"
if [[ -x "$TENANT_SCRIPT" ]] && grep -q -- '--inject' "$TENANT_SCRIPT" && grep -q -- '--revert' "$TENANT_SCRIPT" \
  && grep -q -- '--status' "$TENANT_SCRIPT" && grep -q 'cmd_inject' "$TENANT_SCRIPT" && grep -q 'cmd_revert' "$TENANT_SCRIPT"; then
  ok "$TENANT_SCRIPT is executable and implements --inject/--revert/--status"
else
  bad "$TENANT_SCRIPT is missing, not executable, or missing --inject/--revert/--status"
fi
IMAGE_BREAK_SCRIPT="scripts/demo/break-image-tag.sh"
if [[ -x "$IMAGE_BREAK_SCRIPT" ]] && grep -q 'GITOPS_DIR' "$IMAGE_BREAK_SCRIPT" \
  && grep -q 'bump-image-tag.sh' "$IMAGE_BREAK_SCRIPT"; then
  ok "$IMAGE_BREAK_SCRIPT is executable, takes ENV/GITOPS_DIR, and points to bump-image-tag.sh for recovery"
else
  bad "$IMAGE_BREAK_SCRIPT is missing, not executable, or missing its ENV/GITOPS_DIR/recovery pointer"
fi

# 157. if shellcheck is available, both new Phase 19 demo scripts pass it
if have shellcheck; then
  if shellcheck -x -P SCRIPTDIR "$TENANT_SCRIPT" "$IMAGE_BREAK_SCRIPT" >/dev/null 2>&1; then
    ok "shellcheck: $TENANT_SCRIPT and $IMAGE_BREAK_SCRIPT are clean"
  else
    bad "shellcheck found issues in $TENANT_SCRIPT or $IMAGE_BREAK_SCRIPT"
  fi
else
  ok "shellcheck not installed in this sandbox -- skipping (not this phase's gap)"
fi

# 158. the two new PrometheusRules exist and Alertmanager is turned on for real
ALERTING_RULES="deploy/platform/observability/alerting-rules.yaml"
if grep -q 'alert: GatewayTenantRateLimited' "$ALERTING_RULES" 2>/dev/null && grep -q 'alert: AIServiceCrashLooping' "$ALERTING_RULES" 2>/dev/null; then
  ok "$ALERTING_RULES defines GatewayTenantRateLimited and AIServiceCrashLooping"
else
  bad "$ALERTING_RULES is missing GatewayTenantRateLimited or AIServiceCrashLooping"
fi
PROM_VALUES="deploy/platform/observability/kube-prometheus-stack-values.yaml"
if grep -A1 '^alertmanager:' "$PROM_VALUES" 2>/dev/null | grep -q 'enabled: true'; then
  ok "$PROM_VALUES turns Alertmanager on (alertmanager.enabled: true)"
else
  bad "$PROM_VALUES does not enable Alertmanager"
fi

# 159. scripts/bootstrap/observability.sh implements the three new Phase 19 subcommands
OBS_SCRIPT="scripts/bootstrap/observability.sh"
if grep -q 'cmd_alerts_apply' "$OBS_SCRIPT" && grep -q 'cmd_alertmanager' "$OBS_SCRIPT" && grep -q 'cmd_alerts_status' "$OBS_SCRIPT"; then
  ok "$OBS_SCRIPT implements alerts-apply/alertmanager/alerts-status"
else
  bad "$OBS_SCRIPT is missing one of alerts-apply/alertmanager/alerts-status"
fi

# 160. Makefile: the new Phase 19 targets exist
for target in obs-alerts-apply obs-alertmanager obs-alerts-status failure-demo-tenant-inject \
  failure-demo-tenant-revert failure-demo-tenant-status failure-demo-image-break failure-demo-image-revert; do
  if grep -qE "^${target}:" Makefile; then
    ok "Makefile target: $target"
  else
    bad "Makefile is missing target: $target"
  fi
done

# 161. README.md / ADR / docs/failure-engineering.md / docs/component-qa.md all gained Phase 19
# material
if grep -q 'ADR-40' docs/adr/README.md 2>/dev/null; then
  ok "docs/adr/README.md documents ADR-40"
else
  bad "docs/adr/README.md is missing ADR-40 (failure engineering)"
fi
if [[ -f docs/failure-engineering.md ]]; then
  ok "docs/failure-engineering.md exists"
else
  bad "docs/failure-engineering.md is missing"
fi
if grep -qi 'phase 19' docs/component-qa.md 2>/dev/null; then
  ok "docs/component-qa.md has a Phase 19 section"
else
  bad "docs/component-qa.md is missing a Phase 19 section"
fi
if grep -E '^\| 19' docs/status.md | grep -qvi 'planned'; then
  ok "README.md's Phase 19-20 status row has moved on from 'Planned'"
else
  bad "README.md's Phase 19-20 status row still says Planned (or the row is missing/reworded)"
fi

printf '\nPASSED=%d  FAILED=%d\n' "$PASSED" "$FAILED"
[[ "$FAILED" -eq 0 ]]
