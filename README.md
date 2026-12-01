# Local openEHR server (EHRbase + PostgreSQL)

## Single instance

    docker compose up -d        # start
    docker compose logs -f ehrbase
    docker compose down         # stop (data kept in volume ehrdb-data)
    docker compose down -v      # stop and wipe the database

## Scaled: 2+ EHRbase instances, 1 PostgreSQL, nginx load balancer

    docker compose -f docker-compose.yml -f docker-compose.scale.yml up -d
    docker compose -f docker-compose.yml -f docker-compose.scale.yml up -d --scale ehrbase=3
    docker compose -f docker-compose.yml -f docker-compose.scale.yml logs -f ehrbase
    docker compose -f docker-compose.yml -f docker-compose.scale.yml down

Same URL as before (port 8080 is now nginx). Response header `X-Upstream` shows which instance answered.
Both modes use the same compose project and volume, so you can switch between them without losing data
(switching back to single: `down` with both files, then `docker compose up -d`).

Notes:
- All instances share the DB; templates uploaded through one instance are immediately usable on the others.
- `SYSTEM_NAME` / `SERVER_NODENAME` must be identical on all instances (they come from `.env.ehrbase`).
- If an instance dies abruptly, the first request routed to it gets a 502; nginx then marks it down
  and sends everything to the remaining instances. Clients should retry idempotent requests.
- Each instance has its own DB connection pool: instances x pool size must stay below Postgres `max_connections` (100).

## Monitoring: Prometheus + Grafana

    docker compose -f docker-compose.yml -f docker-compose.scale.yml -f docker-compose.monitoring.yml up -d
    docker compose -f docker-compose.yml -f docker-compose.monitoring.yml up -d     # with a single instance

- Grafana:    http://localhost:3000 – dashboard "EHRbase" opens as home page (no login, local dev only)
- Prometheus: http://localhost:9090 (Status → Targets shows one target per EHRbase replica)

The dashboard shows requests/s and p95 latency per openEHR endpoint, status codes, p50/p95/p99, and per replica:
request share, JVM heap, DB connection pool (active / pending) and CPU. The "Replica" filter selects instances.
Run the data generator or `scripts/medication-scenario.sh` to see it move.

How it works:
- EHRbase already includes Micrometer + Prometheus registry; `.env.ehrbase` turns on the endpoint with
  `MANAGEMENT_ENDPOINT_PROMETHEUS_ACCESS=read_only` (Spring Boot 4 style – `*_ENABLED` variables crash startup)
  and enables histogram buckets for HTTP timings (needed for percentiles).
- Metrics: `http://localhost:8080/ehrbase/management/prometheus`, admin auth only (`ehrbase-admin`).
- Prometheus finds replicas through Docker DNS (service name `ehrbase`), so `--scale ehrbase=3` is picked up
  automatically. Scrape interval 5 s, retention 7 days (volume `prometheus-data`).
- Config: `monitoring/prometheus/prometheus.yml`, Grafana provisioning and dashboard JSON in `monitoring/grafana/`.
  Dashboard edits made in the UI are kept in the `grafana-data` volume; to keep them in git, export the JSON
  into `monitoring/grafana/dashboards/ehrbase.json`.
- Stop: same `down` command with all three files (`down -v` also wipes Prometheus/Grafana data and the DB).

## Kubernetes: EHRbase on a cluster with an existing PostgreSQL

`k8s/base/` deploys only EHRbase (stock image `ehrbase/ehrbase:2.38.0`, nothing to build or push) and uses a
PostgreSQL that already runs in the cluster.

1. **Database (once, as Postgres superuser):** creates database `ehrbase`, the admin and restricted users,
   schemas `ehr`/`ext`, `uuid-ossp`, ICU collation. EHRbase creates its tables itself on first start.

       psql -h <postgres-host> -U postgres \
            -v db_user=ehrbase_restricted -v db_pass='...' \
            -v db_user_admin=ehrbase -v db_pass_admin='...' \
            -f k8s/db/ehrbase-db-setup.sql

2. **Config:** set `DB_URL` (Postgres service host) in `k8s/base/configmap.yaml`, host / ingress class in
   `k8s/base/ingress.yaml`, namespace in `k8s/base/kustomization.yaml` (default `openehr`).
3. **Secret** with DB and API passwords (command in `k8s/base/secret.example.yaml`; a filled-in `k8s/base/secret.yaml`
   is git-ignored). Use URL-safe passwords for the admin user (no `@ : / ?`) – the probes put them into a URL.
4. **Deploy:**

       kubectl create namespace openehr
       kubectl -n openehr create secret generic ehrbase-secrets --from-literal=...   # see step 3
       kubectl apply -k k8s/base
       kubectl -n openehr rollout status deploy/ehrbase
       kubectl -n openehr port-forward svc/ehrbase 8080:8080    # without ingress

What it contains: Deployment (2 replicas, rolling update without downtime, non-root, memory limit with heap at
75 %), Service, optional Ingress on `/ehrbase`, ConfigMap with the same settings as `.env.ehrbase`.
A `preStop` sleep keeps a stopping pod serving until it is out of the Service endpoints: a rolling restart under
load gave 919 requests, 0 failed (without it: 1 timeout per restart).

Probes: startup / liveness / readiness use Spring's `/ehrbase/management/health/liveness` and `/readiness`
(readiness includes the DB check). EHRbase protects all management endpoints with one setting and cannot make
only health public (`security.additionalAuthorizations` can only add role requirements), so the probes are
`exec` probes running busybox `wget` inside the container with the admin credentials from the secret – nothing
public, no credentials in the pod spec. Metrics for a cluster Prometheus: `/ehrbase/management/prometheus` with
admin basic auth.

### Local test on Docker Desktop Kubernetes

Docker Desktop → Settings → Kubernetes → Enable (context `docker-desktop`). `k8s/local/` is an overlay of
`k8s/base` with a throwaway PostgreSQL (namespace `database`, service `postgres` – matches `DB_URL`), the local
dev passwords as secret and no Ingress. The script does the same steps as above:

    k8s/local/up.sh                                            # PostgreSQL, DB setup, EHRbase (~2 min first time)
    kubectl -n openehr port-forward svc/ehrbase 8081:8080      # 8080 is taken by docker compose
    BASE=http://localhost:8081/ehrbase scripts/medication-scenario.sh 2
    java -jar target/data-generator.jar --base http://localhost:8081/ehrbase --ehrs 20 --compositions 5
    k8s/local/up.sh down                                       # remove everything incl. the DB volume

`port-forward` talks to one pod only; inside the cluster the Service balances over both replicas.
The script only uses the `docker-desktop` context, so it cannot touch another cluster.

## Endpoints

- REST API:   http://localhost:8080/ehrbase/rest/openehr/v1
- Swagger UI: http://localhost:8080/ehrbase/swagger-ui/index.html
- Status:     http://localhost:8080/ehrbase/rest/status
- Metrics:    http://localhost:8080/ehrbase/management/prometheus (admin auth; other management endpoints are off)
- API auth:   ehrbase-user / SuperSecretPassword (admin: ehrbase-admin / EvenMoreSecretPassword)
- Postgres:   localhost:5432, db `ehrbase`, user postgres/postgres (or ehrbase/ehrbase)

## Medication order scenario script

Uploads the CKM medication_order template, creates patients, writes/reads/updates compositions,
checks versions, runs AQL queries and prints response times. Results: `docs/medication-scenario-results.md`.

    scripts/medication-scenario.sh 10                                           # Git Bash
    & "C:\Program Files\Git\bin\bash.exe" scripts/medication-scenario.sh 10     # PowerShell

On Windows it needs Git Bash (part of Git for Windows); plain `bash` in PowerShell starts WSL instead.

## Template atlas

`docs/template-atlas.html` is a self-contained, interactive view of the templates: composition counts per template,
the field tree with required / optional / repeating fields, allowed values and units, FLAT and AQL paths, and values
from the sample compositions in `requests/compositions/`. Open it in a browser. Regenerate it against the running
stack after changing templates, sample compositions or data:

    scripts/template-atlas.sh                                                   # Git Bash
    & "C:\Program Files\Git\bin\bash.exe" scripts/template-atlas.sh             # PowerShell

The page layout and rendering live in `scripts/template-atlas/`; the list of templates is at the top of the script.
To use Git Bash in the IntelliJ terminal: Settings > Tools > Terminal > Shell path = `C:\Program Files\Git\bin\bash.exe`.

## Java / Maven project: test data generator

The repo is a Maven project (Java 21). `./mvnw` (Windows: `mvnw.cmd`) downloads Maven 3.10.2 on first use,
so the locally installed Maven version does not matter. Open the folder in IntelliJ as a Maven project.

    ./mvnw test                     # unit tests, no server needed
    ./mvnw package                  # tests + runnable jar target/data-generator.jar
    java -jar target/data-generator.jar --ehrs 100 --compositions 5 --threads 8 --seed 42
    java -jar target/data-generator.jar --help
    ./mvnw compile exec:java -Dexec.args="--ehrs 10"      # run without packaging

The generator creates N EHRs with M random compositions each, using the
[openEHR SDK](https://github.com/ehrbase/openEHR_SDK) 2.36.0 (same version as the server):

- **Entity classes generated from the templates** by the SDK `generator-maven-plugin` during the build
  (`src/main/resources/templates/*.opt` → `target/generated-sources/ehrbase-generator`, package
  `io.github.ruslanasv.openehr.model`), e.g. `MinimalDiagnosisV0Composition`, `BloodPressureObservation`,
  `SeverityDefiningCode` (enum). They are not committed; IntelliJ picks them up after a Maven reload/build.
- **Templates**: `minimal_diagnosis.opt` and `minimal_vital_signs.opt` are hand-written; `medication_order.opt` comes from
  [ehrbase/performance-test](https://github.com/ehrbase/performance-test) (Apache-2.0, CKM archetypes) with one local change:
  the medication item is `DV_CODED_TEXT` bound to ATC (upstream: free `DV_TEXT`), so orders always carry an ATC code.
- **Factories** (`src/main/java/io/github/ruslanasv/openehr/generator`) fill the entities with random data –
  ICD-10 diagnoses, vital signs with realistic distributions, ATC medication orders – and convert them to RM
  compositions (`GeneratedDtoToRmConverter`).
- **SDK REST client** (`DefaultRestClient`) uploads missing templates (`ensureExistence`), creates EHRs and posts
  compositions; basic auth and the connection pool are set up in `EhrbaseClients`.
- **Unit tests** validate generated compositions against their templates with the SDK `LocatableValidator`,
  check reproducibility (same seed → same composition) and that medication items carry ATC codes.

Patients get subject ids `GEN-<run>-0001…` in namespace `generated` (separate from hand-made test data);
the same `--seed` produces the same data. Prints throughput and latency per operation.

Adding a template: put the `.opt` into `src/main/resources/templates`, list it in the `generator-maven-plugin`
configuration (`pom.xml`) and in `ClasspathTemplateProvider`, write a `CompositionFactory` for the generated
entity class and register it in `CompositionFactories`.

## Project layout

    docker-compose*.yml, .env.ehrbase, nginx/   EHRbase + PostgreSQL (+ load balancer)
    docker-compose.monitoring.yml, monitoring/  Prometheus + Grafana (metrics dashboard)
    k8s/base, k8s/db, k8s/local                 Kubernetes manifests, DB setup script, laptop overlay
    pom.xml, mvnw, src/main/java                data generator (openEHR SDK)
    src/main/resources/templates                operational templates (.opt), used by all tools below
    src/test/java                               unit tests
    requests/                                   IntelliJ HTTP client requests + sample FLAT compositions
    postman/                                    Postman collection / newman
    scripts/medication-scenario.sh              curl-based scenario with versions, AQL and timings
    scripts/template-atlas.sh, template-atlas/  generator for docs/template-atlas.html
    docs/                                       curl examples, scenario results, template atlas

## API request examples

- Postman collection + environment: `postman/` (see `postman/README.md`, also runnable with newman via Docker)
- curl: `docs/api-examples-curl.md`

## IntelliJ HTTP client

IntelliJ: open requests/openehr.http, choose environment `local`, run requests.
Templates are in src/main/resources/templates/, sample FLAT compositions in requests/compositions/.
