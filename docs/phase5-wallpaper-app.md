# Phase 5 — First application: wallpaper-app

A real workload deployed through Argo CD, from its **own independent repository**.
`onpremk8s` holds nothing but a ~25-line `Application` manifest.

| | |
|---|---|
| App repo | `github.com/vijai-veerapandian/wallpaper-app` (public) |
| Stack | Python 3.12, Flask, gunicorn |
| Image | `ghcr.io/vijai-veerapandian/wallpaper-app` |
| Manifests | `deploy/` **in the app repo**, kustomize |
| Application | `bootstrap/apps/wallpaper-app.yaml` in this repo |
| URL | `https://wallpaper.k8s.vijaiveerapandian.com` |
| Deploys | Manual immutable `sha-` tag bump, committed to git |

```
wallpaper-app repo              onpremk8s repo
├── app/         code           └── bootstrap/apps/
├── Dockerfile                       └── wallpaper-app.yaml
├── .github/workflows/ci.yml
└── deploy/      manifests
```

Requires Phase 4 (Argo CD) and a default StorageClass from Phase 3 — the app keeps its
schedule on a PVC.

---

## The pipeline

Three stages in `.github/workflows/ci.yml`. **Nothing is published until every scan passes.**

| Stage | Question it answers | Tools |
|---|---|---|
| `quality` | Is the code correct and consistent? | flake8, black, pytest + coverage |
| `security` | Is the source safe? | gitleaks, CodeQL, bandit, pip-audit |
| `build` | Is the artifact safe — then publish | hadolint, Trivy, ZAP DAST, cosign |

`build` depends on the other two. Inside it, the image is built **locally**, scanned
statically (Trivy) and dynamically (ZAP), and only then pushed and signed — so an
unscanned image never reaches the registry.

Choices worth being able to defend:

- **pip-audit gates on `requirements.txt` only.** Dev tooling never ships in the image, so
  a CVE in `black` should not block a release. Dependabot still tracks it.
- **CodeQL and Trivy report to the Security tab**; everything else fails the build with
  console output. A SARIF upload per tool is more plumbing than it is worth.
- **cosign keyless** — identity from the Actions OIDC token, signature in the registry and
  the Rekor log. No private key to store or rotate.
- **PRs build but never push.** No registry credentials are exposed to pull requests.

### What it caught

Not theoretical — these were found by the pipeline on the first runs:

- **ZAP**: no CSRF token on `POST /settings`, a state-changing endpoint. Fixed with
  Flask-WTF. Also five missing security headers, now set in an `after_request` hook.
- **hadolint**: `USER app` is non-numeric, so the kubelet cannot verify `runAsNonRoot`.
  Changed to `USER 1000:1000`.
- **pip-audit**: two real Flask advisories. Bumped to 3.1.3.

The CSP fix required moving an inline `<script>` in `index.html` to `data-` attributes —
keeping it would have forced `'unsafe-inline'`, which defeats the point.

---

## Deploy

### 1. Make the GHCR package public

**GHCR packages are private by default, even from a public repo.** The cluster holds no
registry credentials, so the pod fails `ImagePullBackOff / unauthorized`.

Repo → **Packages** → `wallpaper-app` → Package settings → **Change visibility → Public**.

```bash
docker pull ghcr.io/vijai-veerapandian/wallpaper-app:latest
```

### 2. Namespace and secret

```bash
kubectl create namespace wallpaper-app
kubectl -n wallpaper-app create secret generic wallpaper-app-secret \
  --from-literal=secret-key="$(openssl rand -hex 32)"
```

Flask signs CSRF tokens with this. It must be identical across gunicorn workers and
survive restarts, so it cannot be generated in-process.

### 3. Pin an image tag

```bash
gh api "/user/packages/container/wallpaper-app/versions" \
  --jq '.[0].metadata.container.tags'

cd ~/Development/repos/personal/wallpaper-app/deploy
kustomize edit set image \
  ghcr.io/vijai-veerapandian/wallpaper-app=ghcr.io/vijai-veerapandian/wallpaper-app:sha-XXXXXXX
git commit -am "deploy: sha-XXXXXXX"
git push
```

### 4. Sync

```bash
cd ~/Development/repos/personal/onpremk8s
git add bootstrap/apps/wallpaper-app.yaml
git commit -m "apps: add wallpaper-app"
git push

argocd app sync root
argocd app diff wallpaper-app     # always look before syncing
argocd app sync wallpaper-app
```

Once healthy, enable auto-sync in `bootstrap/apps/wallpaper-app.yaml`:

```yaml
  syncPolicy:
    automated:
      prune: true
      selfHeal: true
```

### 5. Verify

```bash
kubectl -n wallpaper-app get pods,svc,httproute,pvc
curl -v https://wallpaper.k8s.vijaiveerapandian.com/health
```

Open it in a browser and confirm the wallpapers rotate — that exercises the strict CSP and
the `data-` attribute change.

---

## Deploying a new version

**Argo CD watches git, not your registry.** A new image under the same tag changes nothing:
the manifest text is identical, so there is no diff and no sync. A deploy *is* a git commit.

```bash
cd ~/Development/repos/personal/wallpaper-app/deploy
kustomize edit set image ghcr.io/...=ghcr.io/...:sha-NEW
git commit -am "deploy: sha-NEW" && git push
```

Rollback is the same command with an older tag, or `git revert` on the deploy commit.
GHCR keeps every version, so any old `sha-` tag stays pullable.

This only works because tags are immutable. With `latest`, git would record the same
string before and after — nothing to roll back to, and no record of what is running.

> Argo CD's UI has a **History and Rollback** button, but with `selfHeal` enabled it syncs
> forward again within minutes. The UI buys thinking time; the git commit is the rollback.

---

## Manifests

`deploy/` is kustomize: `pvc.yaml`, `deployment.yaml`, `service.yaml`, `httproute.yaml`.

Two decisions in the Deployment worth knowing:

**`replicas: 1` with `strategy: Recreate`.** The app persists settings to a file on a
ReadWriteOnce, node-bound `local-path` volume. Two replicas would each hold a private copy
and disagree depending on which served the request. Scaling out requires moving that state
to a shared store first. `Recreate` because RWO means the new pod cannot attach the volume
until the old one releases it.

**PSA `restricted`-compliant already** — non-root, `readOnlyRootFilesystem`, all
capabilities dropped, `seccompProfile: RuntimeDefault`. That is Phase 11 work done up
front rather than retrofitted.

Because the root filesystem is read-only, an initContainer seeds `schedule.json` into the
PVC on first start only, leaving existing settings alone.

---

## Repository security

| Control | Where |
|---|---|
| Branch protection ruleset on `main` | Settings → Rules → Rulesets |
| Required status checks | `quality`, `security`, `build` |
| Block force pushes and deletions | same ruleset |
| Secret scanning + push protection | Settings → Advanced Security |
| Dependabot | `.github/dependabot.yml` — pip, docker, github-actions |

**Required approvals must be 0.** GitHub forbids approving your own PR, so 1 on a solo repo
means nothing can ever merge. Zero still enforces the PR flow and the checks.

**`Repository admin` is in the bypass list.** Required status checks otherwise block direct
pushes too — including a one-line deploy tag bump — because a brand-new commit has no
checks yet. Remove the bypass once the PR rhythm is comfortable; that is the version with
real teeth.

> **No `paths-ignore` on the workflow trigger.** A workflow that never runs reports no
> status, so a required check stays pending forever and the merge is blocked. To skip
> expensive jobs for manifest-only changes, filter at the *job* level — a skipped job
> reports as skipped and satisfies protection.

---

## Deferred

**Argo CD Image Updater.** Deploys stay manual. It would add a second controller holding
git write credentials, and its write-back pushes straight to `main`, which branch
protection rejects. If manual bumps become tedious, the next step is CI opening a PR.

**Later on the pipeline:** pin actions to commit SHAs, flip Trivy and ZAP to blocking once
a baseline exists, set `--cov-fail-under`.

---

## Troubleshooting

| Symptom | Cause |
|---|---|
| `ImagePullBackOff / unauthorized` | GHCR package still private |
| Pod `CreateContainerConfigError` | `wallpaper-app-secret` missing |
| PVC `Pending`, no pod | Normal — `local-path` binds on first consumer |
| Pod `Pending`, volume affinity conflict | PV bound to a node that cannot take the pod |
| App up, settings will not save | Check the PVC is mounted at `/app/config` |
| `OutOfSync` right after a sync | Auto-sync fighting a manual change — git is the source of truth |
