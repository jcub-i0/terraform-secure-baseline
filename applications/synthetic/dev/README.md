# Deploy the synthetic Fargate application in dev

The [application root](main.tf) supports standalone jobs, a long-running HTTP service or both. All selected workloads share one application state and the existing dev foundation.

| Workload | Deployment instructions |
| --- | --- |
| Standalone jobs | Continue below for on-demand execution and optional EventBridge schedules |
| Long-running service | Follow the [application-owned HTTP service runbook](SERVICE.md) |
| Jobs and service together | Prepare both sets of inputs before reviewing one application plan |

**Restore the complete desired deployment before every plan.** Omitting a previously deployed job, schedule or service can remove its resources. Preserve the inputs of every workload you intend to keep.

## Standalone jobs

Use one digest-pinned image to check the PostgreSQL client or verify private database connectivity. Register either job or both. Each job runs on demand and can have its own Amazon EventBridge Scheduler schedule. No ECS service is required.

| Job | What runs | Database access | Expected log from the named container |
| --- | --- | --- | --- |
| `synthetic-version` | `psql --version` using a primary entry-point override | None. No database secret or secret-key grant. | PostgreSQL 16 client version, such as `psql (PostgreSQL) 16.x` |
| `synthetic-db` | The image's default `/usr/local/bin/synthetic-job` | Private RDS connection using a restricted login and verified TLS | `synthetic: PostgreSQL query succeeded over verified TLS` |

**Keep the deployment inputs intact when running one job.** The foundation handoff selects the jobs Terraform keeps. `job_schedules` selects which of those jobs have schedules. A manual launch uses one `ecs_job_launches` entry and changes neither selection.

1. [Prepare the foundation](#prepare-the-dev-foundation) and [select the handoff](#pass-only-the-selected-foundation-references). If deploying `synthetic-db`, [prepare its credential](#provision-the-restricted-database-credential).
2. [Publish one image](#publish-the-reviewed-image-to-ecr), [initialize the backend](#initialize-the-application-backend), [choose optional schedules](#choose-schedules-for-deployed-jobs) and [review the application plan](#deploy-the-application).
3. [Launch one task on demand](#review-and-launch-one-task) and [check its result](#check-completion-and-logs).
4. If scheduling a job, [inspect its target](#inspect-a-provisioned-schedule) and [activate and verify it separately](#activate-and-verify-one-schedule).
5. [Disable schedules and drain outstanding work](#disable-schedules-and-drain-tasks) before [removal](#remove-only-the-application).

| Owner | Resources |
| --- | --- |
| [Dev bootstrap](../../../bootstrap/dev/state/README.md) | Existing state bucket and state encryption key |
| [Dev foundation](../../../environments/dev/main.tf) | ECS cluster, private subnets, dedicated job security groups and rules, ECR repository, RDS, shared keys and logging settings |
| [Application](main.tf) | Per job, an execution role, inline execution policy, application task role, encrypted log group and task definition |
| [Application scheduling](../../../modules/ecs_schedule/README.md) | Per scheduled job, a schedule, dedicated group, Scheduler role, inline invocation policy and encrypted SQS dead-letter queue (DLQ) |
| [Application service](SERVICE.md) | ECS service, task definition, execution and task roles, execution policy, encrypted log group, dedicated task security group and three connectivity rules |
| Application and database operators | Published images, individual job executions and, for the database job, the restricted login, grants and credential secret |

## Local validation

Run from the repository root with Terraform `1.17.3`. These commands use the [locked AWS provider](.terraform.lock.hcl) and skip backend initialization. Provider installation may require network access.

```bash
app=applications/synthetic/dev
terraform -chdir="$app" fmt -check -diff
terraform -chdir="$app" init -backend=false -lockfile=readonly
terraform -chdir="$app" validate
```

## Build and inspect the image locally

The [database job](../image/run.sh) uses the PostgreSQL 16 client to run one read-only query. It requires `PGSSLMODE=verify-full` and a readable CA bundle. It returns success only when [`pg_stat_ssl`](https://www.postgresql.org/docs/16/monitoring-stats.html#MONITORING-PG-STAT-SSL-VIEW) reports TLS for its own backend and the query returns exactly `1`. It needs no application tables or write privileges. The connection and SQL statement timeouts are each ten seconds.

Use Docker with Linux containers and ShellCheck. The [Dockerfile](../image/Dockerfile) downloads the [Amazon RDS CA bundle](https://docs.aws.amazon.com/AmazonRDS/latest/UserGuide/UsingWithRDS.SSL.html) during the build. The final image includes the bundle at `/etc/ssl/certs/rds-global-bundle.pem` so the private job can start without public internet access. The [build context](../image/.dockerignore) includes only the Dockerfile and script. No AWS account credentials or database secrets are needed for this step.

```bash
image_dir=applications/synthetic/image
sh -n "$image_dir/run.sh"
shellcheck "$image_dir/run.sh"
docker build --pull --platform linux/amd64 --tag synthetic-db:local "$image_dir"
docker image inspect synthetic-db:local \
  --format 'Architecture={{.Architecture}} User={{.Config.User}} Entrypoint={{json .Config.Entrypoint}}'

docker run --rm --network none --read-only --entrypoint /bin/sh \
  synthetic-db:local -ec '
    id
    psql --version
    test -r /etc/ssl/certs/rds-global-bundle.pem
    test -x /usr/local/bin/synthetic-job
    sh -n /usr/local/bin/synthetic-job
  '
```

Expect `amd64`, user `65534:65534`, entry point `/usr/local/bin/synthetic-job` and a PostgreSQL 16 client. To reproduce the version job's exact executable and argument locally, use the same image with networking disabled.

```bash
docker run --rm --network none --read-only --entrypoint psql synthetic-db:local --version
```

Expect a client version and exit code zero. This checks the client only. Refresh the certificate layer with a fresh build when the RDS trust bundle changes.

## Prepare the dev foundation

**The remaining sections cover live operations.** Obtain authorization for deployment, publication, manual launch, schedule activation and removal. Use Bash, AWS CLI v2 and `jq` from the repository root. The examples reuse shell variables across steps. Use a dedicated shell, select the appropriate AWS identity for each role and stop on errors. Keep credentials, plans and state out of source control and logs.

The [dev workload inventory](../../../environments/dev/container-workloads.auto.tfvars.json) already declares both networks and one shared repository. In a customized inventory, preserve the other repositories, job networks, handoffs and the entire `ecs_services` map. The sample `test` service can stay unreleased.

```json
{
  "repositories": {
    "synthetic": {}
  },
  "ecs_job_networks": {
    "synthetic-db": {
      "database_access": true
    },
    "synthetic-version": {}
  },
  "ecs_job_handoffs": {
    "synthetic-db": "synthetic",
    "synthetic-version": "synthetic"
  },
  "ecs_job_handoff": {
    "job_name": "synthetic-db",
    "repository_key": "synthetic"
  }
}
```

The [baseline](../../../baseline/locals.tf) maps job names to logical repository keys. The optional singular selector preserves the original database handoff. The two foundation selectors can coexist when they agree on the repository for any shared job. A selected job needs an existing network and repository. Keep job names distinct from service names because the IAM naming convention is shared. Renaming a job changes its Terraform addresses, role names, log group and task family.

For PostgreSQL 16, set the GitHub Environment variable `RDS_ENGINE_VERSION` to `16` in `dev-plan`, or use `rds_engine_version = "16"` for a local foundation deployment. The [database default](../../../modules/database/README.md#postgresql-version-selection) is `17.10`. Keep the [override](../../../docs/quickstart.md#postgresql-version-override) consistent through teardown. The image's client version does not select the RDS engine version.

If a previous dev foundation was destroyed, [review and reconcile its workload key grants](../../../scripts/bootstrap/README.md#after-a-foundation-destroy) before redeploying. After a rebuild, use `deployed` reconciliation with the new key ARNs. Follow the [foundation deployment process](../../../docs/quickstart.md#deployment-order-summary). Confirm separate security groups with private endpoint and S3 access. Of the two jobs, only `synthetic-db` should have egress to the RDS listener and matching ingress on the database security group. The empty `synthetic-version` network object defaults to `database_access = false`. Keep these foundation resources available while the jobs depend on them.

### Pass only the selected foundation references

Choose the jobs to deploy before reading the [foundation outputs](../../../environments/dev/outputs.tf). The shipped inventory supports all four job selections below. For a first job without database credentials, choose `synthetic-version`. For a service-only deployment, go directly to the [service handoff](SERVICE.md#obtain-the-foundation-references).

| `selection` | Application input | Database secret ARN | Resources before adding schedules |
| --- | --- | --- | --- |
| `both` | `TF_VAR_foundations` with both keys | Required | 10 |
| `synthetic-db` | `TF_VAR_foundations` with only `synthetic-db` | Required | 5 |
| `synthetic-version` | `TF_VAR_foundations` with only `synthetic-version` | Omit | 5 |
| `legacy` | `TF_VAR_foundation` from `ecs_job_foundation` | Required | 5 |

Set `DEV_ACCOUNT_ID` independently. The authorized foundation operator runs the following from the repository root after the approved foundation apply, using the initialized dev backend. Choose one value for `selection`. The filter stops if a requested key is absent and excludes unrelated jobs.

```bash
set -euo pipefail
export AWS_PAGER=""
export TF_WORKSPACE=default
app=applications/synthetic/dev
: "${DEV_ACCOUNT_ID:?Set the approved dev account ID}"
selection=both

case "$selection" in
  both|synthetic-db|synthetic-version)
    foundations=$(terraform -chdir=environments/dev output -json ecs_job_foundations |
      jq -ec --arg choice "$selection" '
        (if $choice == "both" then ["synthetic-db","synthetic-version"]
         else [$choice] end) as $wanted |
        with_entries(select(.key as $name | $wanted | index($name) != null)) |
        select(keys == $wanted)')
    ;;
  legacy)
    foundations=$(terraform -chdir=environments/dev output -json ecs_job_foundation |
      jq -ec 'select(.job_name == "synthetic-db") | {"synthetic-db": .}')
    ;;
  *) exit 1 ;;
esac
```

If operators differ, transfer only the selected `foundations` JSON and the choice through a trusted channel. The application operator sets the same shell options, workspace, `app`, independently verified `DEV_ACCOUNT_ID` and `selection`, then uses the received JSON. The application needs no foundation state access. Refresh the handoff after a foundation change.

Check the names, account, cluster, subnets, security groups, repository and keys against the approved deployment. Both jobs must share the Region, prefix, cluster ARN, ordered private subnets, repository, logging settings and optional GuardDuty agent repository. Each needs its own security group.

For jobs, the [application inputs](variables.tf) accept either a single database `foundation` or a nonempty `foundations` map. Set exactly one. Remove conflicting values from variable files and command-line arguments too.

```bash
jq -e --arg account "$DEV_ACCOUNT_ID" --arg choice "$selection" '
  (if $choice == "both" then ["synthetic-db","synthetic-version"]
   elif $choice == "legacy" then ["synthetic-db"] else [$choice] end) as $wanted |
  keys == $wanted and
  all(to_entries[];
    .key == .value.job_name and .value.account_id == $account and
    .value.environment == "dev" and
    (.value.network.compute_private_subnet_ids | length) > 0 and
    (.value.network.security_group_id | length) > 0 and
    ((.key == "synthetic-db" and .value.database != null) or
     (.key == "synthetic-version" and .value.database == null))) and
  ([.[].network.security_group_id] | unique | length) == length
' <<<"$foundations"

unset TF_VAR_foundation TF_VAR_foundations
if [[ "$selection" == legacy ]]; then
  TF_VAR_foundation=$(jq -ec '.["synthetic-db"]' <<<"$foundations")
  export TF_VAR_foundation
else
  export TF_VAR_foundations="$foundations"
fi
db=$(jq -c '.["synthetic-db"]' <<<"$foundations")
if [[ "$db" == null ]]; then unset TF_VAR_database_secret_arn; fi
shared=$(jq -ec '[.[] | {primary_region, name_prefix, repository, logging,
  cluster_arn: .cluster.arn, subnets: .network.compute_private_subnet_ids,
  guardduty_agent_ecr_repository_arn}] | unique | select(length == 1) | .[0]' <<<"$foundations")
region=$(jq -er '.primary_region' <<<"$shared")
prefix=$(jq -er '.name_prefix' <<<"$shared")
```

A missing output, unexpected key or disagreement between shared values calls for a fresh handoff. Stop before publishing or planning. **For version-only deployment, skip the credential section and [publish the image](#publish-the-reviewed-image-to-ecr).**

### Provision the restricted database credential

**Only for deployments that include the database job.** Use the `database` fields from the selected `synthetic-db` entry (`$db` below). If the secret owner works separately, pass just that entry and have them derive `region` and `prefix` from its `primary_region` and `name_prefix`.

Have the database administrator connect privately to `database.database_name` using `psql`, the RDS CA bundle and `sslmode=verify-full`. If using [Session Manager remote host port forwarding](https://docs.aws.amazon.com/systems-manager/latest/userguide/session-manager-working-with-sessions-start.html), forward to `database.address` and `database.port`. Set `PGHOST` to the RDS hostname for certificate verification, `PGHOSTADDR=127.0.0.1` and `PGPORT` to the local forwarded port for this session only.

For a new login, confirm the target database with `\conninfo`, then run the following in [`psql`](https://www.postgresql.org/docs/16/app-psql.html). Enter the password at the hidden prompts. If the login already exists, review its permissions with the database owner before reusing it.

```sql
CREATE ROLE synthetic_db LOGIN NOINHERIT;
GRANT CONNECT ON DATABASE :"DBNAME" TO synthetic_db;
\password synthetic_db
```

The query needs no application table grants, write privileges or monitoring role. Review effective grants, including those inherited through `PUBLIC`. Never give the job the RDS master credential.

In the foundation account and Region, store the login as a Secrets Manager JSON object with string fields `username` and `password`. Use the name `<name_prefix>/applications/synthetic/database` and choose the exact key in `database.secrets_manager_cmk_arn`. Keep the value out of shell arguments, Terraform inputs and logs.

The secret owner can check the configured key and [current version](https://docs.aws.amazon.com/cli/latest/reference/secretsmanager/list-secret-version-ids.html) using metadata alone. The job's execution role can decrypt the secret only with the Secrets Manager key supplied in the handoff.

```bash
secret_name="$prefix/applications/synthetic/database"
expected_key=$(jq -er '.database.secrets_manager_cmk_arn' <<<"$db")
metadata=$(aws secretsmanager describe-secret --region "$region" \
  --secret-id "$secret_name" --output json)
key_id=$(jq -er 'select(.DeletedDate == null) | .KmsKeyId' <<<"$metadata")
key_arn=$(aws kms describe-key --region "$region" --key-id "$key_id" \
  --query 'KeyMetadata.Arn' --output text)
[[ "$key_arn" == "$expected_key" ]] || exit 1
TF_VAR_database_secret_arn=$(jq -er '.ARN' <<<"$metadata")
aws secretsmanager list-secret-version-ids --region "$region" \
  --secret-id "$TF_VAR_database_secret_arn" --output json |
  jq -e --arg key "$expected_key" '
    [.Versions[] | select(.VersionStages | index("AWSCURRENT"))] |
    length == 1 and (.[0].KmsKeyIds | index($key) != null)
  '
export TF_VAR_database_secret_arn
```

If the configured key differs or the expected key is missing from `AWSCURRENT`, have the secret owner correct the [encryption key](https://docs.aws.amazon.com/secretsmanager/latest/userguide/manage_update-encryption-key.html) and verify the current version again. A version can list both old and new keys after a key change. Pass only the full secret ARN, including its generated suffix, to the deployer as `TF_VAR_database_secret_arn`. Omit JSON selectors.

The execution policy grants access to the selected secret and its declared key. ECS resolves `:username::` and `:password::` into `PGUSER` and `PGPASSWORD` at startup. The [task definition](main.tf) supplies `PGHOST`, `PGPORT`, `PGDATABASE`, `PGSSLMODE` and `PGSSLROOTCERT`. Keep the RDS hostname for certificate verification. The application role has no attached policies. Never copy credentials into Terraform or log connection strings or the container environment.

### Publish the reviewed image to ECR

Use a clean checkout of the reviewed source, an authorized dev image publisher and the Amazon ECR Docker credential helper (`docker-credential-ecr-login`). The [publication script](../../../scripts/deployment/deploy-application.sh) builds from source, pushes an immutable tag and resolves the digest from ECR. Its `--service` argument labels the publication metadata. Leave the service release workflow and service digests unchanged.

Publish once for both jobs. If you already have an approved digest in the same repository, verify it there and export it as `TF_VAR_image_digest` instead of publishing again. The following example uses the `synthetic` repository key.

```bash
repository=$(jq -er '.repository.repository_url' <<<"$shared")
[[ "$prefix" == *-dev && "${repository##*/}" == "$prefix-synthetic" ]] || exit 1
publication=$(mktemp -d)

scripts/deployment/deploy-application.sh publish \
  --environment dev --service synthetic --repository-name synthetic \
  --cloud-name "${prefix%-dev}" --region "$region" \
  --expected-account-id "$DEV_ACCOUNT_ID" \
  --build-context applications/synthetic/image --platform linux/amd64 \
  --metadata-file "$publication/image.json"

TF_VAR_image_digest=$(jq -er --arg uri "$repository" '
  select(.repository_uri == $uri and .platform == "linux/amd64") |
  .image_digest | select(test("^sha256:[0-9a-f]{64}$"))
' "$publication/image.json")
export TF_VAR_image_digest
printf 'Review image %s@%s\n' "$repository" "$TF_VAR_image_digest"
```

Review the repository and digest. Keep a tag on the chosen digest. If a tag already exists, verify the original publication before reusing it. Both jobs use `repository_url@sha256:…`, 256 CPU units and 512 MiB of memory. Switch to the authorized application deployment identity before initializing the backend.

Before deploying jobs, confirm the job image digest and applicable credential reference. Skip this block for a service-only deployment.

```bash
: "${TF_VAR_image_digest:?Set the published job image digest}"
export TF_VAR_image_digest

if [[ "$db" != null ]]; then
  : "${TF_VAR_database_secret_arn:?Set the full application secret ARN}"
  export TF_VAR_database_secret_arn
else
  unset TF_VAR_database_secret_arn
fi
```

## Initialize the application backend

Use the default workspace and the existing dev state bucket in `us-east-1`, even if the application runs in another Region. Set `TF_STATE_BUCKET_NAME` and `TF_VAR_tf_state_bucket_cmk_arn` from the verified [dev state outputs](../../../bootstrap/dev/state/outputs.tf) `tf_state_bucket_name` and `tf_state_bucket_cmk_arn`. Pass the full key ARN explicitly to the [partial backend](backend.tf). The GitHub Environment variable for the same key is `TF_STATE_BUCKET_CMK_ARN`.

The [S3 backend](https://developer.hashicorp.com/terraform/language/backend/s3) uses `applications/synthetic.tfstate` and its `.tflock` sibling for **all selections**. The foundation uses `foundation.tfstate` and its own lock. The two roots can change independently. Broad bucket permissions can still allow access to both states.

For an existing checkout, [verify the backend](../../../docs/terraform-state-encryption.md#verify-an-existing-backend) before initialization. Use `-reconfigure` only when adding `kms_key_id` to an unchanged state location. Stop if the bucket or object key differs from the recorded location, or if Terraform proposes a migration.

```bash
state_cmk=${TF_VAR_tf_state_bucket_cmk_arn:?Set the dev state CMK ARN}
account=$(aws sts get-caller-identity --region "$region" --query Account --output text)
[[ "$account" == "$DEV_ACCOUNT_ID" ]] || exit 1
bucket=${TF_STATE_BUCKET_NAME:?Set the dev state bucket name}
terraform -chdir="$app" init -input=false -lockfile=readonly \
  -backend-config="bucket=$bucket" \
  -backend-config="kms_key_id=$state_cmk"
```

The backend identity needs bucket listing for the relevant prefix, read/write access to the state, read/write/delete access to its lock and `kms:Encrypt`, `kms:Decrypt` and `kms:GenerateDataKey` on the state CMK. The provider account restriction applies separately from backend initialization.

## Choose schedules for deployed jobs

Set [`job_schedules`](variables.tf) in the application only. Every key must match a job selected by `foundations` or `foundation`. For the shipped legacy handoff, use its single job name, `synthetic-db`. You can deploy both jobs and schedule just one.

| Entry for a deployed job | Result after apply |
| --- | --- |
| Key absent | On demand only. Terraform removes any existing schedule for this key and its four supporting resources, including the DLQ. |
| `schedule_expression` with `enabled` omitted or `false` | All five resources exist. The schedule is `DISABLED`. |
| `schedule_expression` with `enabled = true` | The schedule is `ENABLED` and can invoke ECS automatically, including on first creation. |

For a new on-demand deployment, leave the map unset or set `export TF_VAR_job_schedules='{}'`. **Restore the complete reviewed map on every subsequent plan.** Omitting it defaults to `{}` and can delete every schedule and queue. Check variable files and command-line arguments for conflicting values. Terraform does not merge separate assignments to this map.

For example, with both jobs selected, provision two disabled schedules. Adapt the keys and [expressions](https://docs.aws.amazon.com/scheduler/latest/UserGuide/schedule-types.html) to the approved deployment.

```bash
export TF_VAR_job_schedules='{
  "synthetic-version": {"schedule_expression": "rate(15 minutes)"},
  "synthetic-db":      {"schedule_expression": "cron(0 6 * * ? *)", "enabled": false}
}'
```

If enabled, these examples request the version check every 15 minutes and the database check daily at 06:00 UTC. The flexible time window is off. Allow for minute-level invocation precision. Provision disabled first and review activation separately. Terraform permits enabling on creation, so the operator controls this sequencing.

## Deploy the application

The trusted deployer needs authority to manage five resources per job, pass each pair of roles to ECS and associate the logging key with each log group. Review the [logging key permissions](../../../modules/ecs_workload_iam/README.md#encrypted-cloudwatch-logs). Keep saved plans in a private directory. Terraform treats a [saved plan passed to apply](https://developer.hashicorp.com/terraform/cli/commands/apply) as approval to execute it.

For schedules, the deployer also needs to manage the schedule groups, schedules, IAM roles and inline policies, and SQS queues. Scope `iam:PassRole` for each Scheduler role to `scheduler.amazonaws.com`. Use a fresh plan for each change. [Disable and drain affected jobs](#disable-schedules-and-drain-tasks) before replacing a revision or changing its permissions or network. A shared digest change affects both jobs.

For an application-owned service, review the [service permissions and resource inventory](SERVICE.md#review-the-service-plan). Preserve the complete `TF_VAR_service` object during unrelated job or schedule changes. A service-only deployment requires no job selections, job image digest, database credential or schedule.

```bash
plans=$(mktemp -d)
terraform -chdir="$app" plan -input=false -out="$plans/deploy.tfplan"
terraform -chdir="$app" show "$plans/deploy.tfplan"
```

From empty state, add the following counts for the selected workloads. Expect no changes or deletions.

| Selection | Managed resources added |
| --- | ---: |
| Each standalone job | 5 |
| Each schedule and its supporting resources | 5 |
| Application-owned HTTP service | 12 |

Two jobs with zero, one or two schedules contribute 10, 15 or 20 additions. To expand the original database deployment, switch from `foundation` to `foundations` with both keys. Keep the existing `synthetic-db` references, digest, secret ARN and any schedule unchanged. Expect five additions for `synthetic-version` before scheduling it and stable addresses for `synthetic-db`. Investigate any unexpected replacement, deletion or foundation change before proceeding.

For jobs and schedules, review the applicable items below.

- Check the shared image digest, separate role pairs, per-job log groups, logging key and retention. Verify each execution policy scopes log delivery to its own group and any GuardDuty agent pull grant to the supplied repository.
- For `synthetic-version`, expect `entryPoint = ["psql"]` and `command = ["--version"]`. Check that it has no database environment, injected credentials, secret read permission or database secret key grant. Logging still needs its own KMS access.
- For `synthetic-db`, expect both overrides to be omitted. Check the TLS settings, two secret selectors and execution-role access to only the intended credential and its key. Neither application task role needs attached policies.
- For each `module.ecs_schedule["<job>"]`, check the expression, initial `DISABLED` state and dedicated group. The [Scheduler role](../../../modules/ecs_schedule/main.tf) trusts `scheduler.amazonaws.com` only for the workload account and that group's ARN. Keep other schedules out of the group.
- Check `ecs:RunTask` on the job's exact revision with `ecs:cluster` restricted to the selected cluster, `iam:PassRole` on just its execution and task roles to `ecs-tasks.amazonaws.com`, and `sqs:SendMessage` on only its own DLQ. The Scheduler role needs no credential reads. When a revision changes, verify both the target and the policy follow it before reactivation.

After approval, apply that exact plan and verify the state object's encryption. For a service deployment, continue with [running service verification](SERVICE.md#verify-the-running-service).

```bash
terraform -chdir="$app" apply "$plans/deploy.tfplan"
aws s3api head-object --region us-east-1 --bucket "$bucket" \
  --key applications/synthetic.tfstate --output json |
  jq -e --arg key "$state_cmk" '
    .ServerSideEncryption == "aws:kms" and .SSEKMSKeyId == $key
  '
```

## Review and launch one task

Read the [application outputs](outputs.tf) after the approved apply. Set `JOB_NAME` to one deployed key, `synthetic-version` or `synthetic-db`. Keep the deployment inputs unchanged. Use the matching entry from the handoff you deployed.

```bash
JOB_NAME=synthetic-version
launches=$(terraform -chdir="$app" output -json ecs_job_launches)
job=$(jq -ec --arg name "$JOB_NAME" '.[$name] | select(.container_name == $name)' <<<"$launches")
foundation=$(jq -ec --arg name "$JOB_NAME" '.[$name] | select(.job_name == $name)' <<<"$foundations")
jq . <<<"$job"
```

`ecs_job_launches` contains every registered job, including a job deployed with the singular input. The compatibility output `ecs_job_launch` refers only to the database job. It is null and can be absent from Terraform output for a version-only deployment. If a key is missing, stop and check the deployed selection.

Pass only the selected `job` and matching `foundation` JSON to the launch operator through a trusted channel. The operator needs no state access. Use a trusted identity with `ecs:RunTask` scoped to the approved revision and cluster, `iam:PassRole` for that job's execution and task roles to `ecs-tasks.amazonaws.com`, `ecs:DescribeTasks` and log inspection permissions. [RunTask](https://docs.aws.amazon.com/AmazonECS/latest/APIReference/API_RunTask.html) permits overrides. Submit the reviewed `run_task` object unchanged.

Review the account, Region, cluster, exact task definition revision, private subnets and job security group. Linux Fargate `1.4.0` supports [JSON-key injection](https://docs.aws.amazon.com/AmazonECS/latest/developerguide/secrets-envvar-secrets-manager.html). Set `DEV_ACCOUNT_ID` and `APPROVED_TASK_DEFINITION_ARN` from the approved deployment. For a scheduled run, perform the same review below and [inspect the schedule](#inspect-a-provisioned-schedule) without submitting a manual request.

```bash
set -euo pipefail
jq -e --argjson f "$foundation" '
  .account_id == $f.account_id and .primary_region == $f.primary_region and
  .container_name == $f.job_name and
  .log_group_name == ("/aws/ecs/" + $f.name_prefix + "/jobs/" + $f.job_name) and
  (.run_task |
    .cluster == $f.cluster.arn and .launchType == "FARGATE" and
    .platformVersion == "1.4.0" and .count == 1 and .overrides == null and
    (.networkConfiguration.awsvpcConfiguration |
      .subnets == $f.network.compute_private_subnet_ids and
      .securityGroups == [$f.network.security_group_id] and .assignPublicIp == "DISABLED"))
' <<<"$job"
region=$(jq -er '.primary_region' <<<"$job")
request=$(jq -ec '.run_task' <<<"$job")
cluster=$(jq -er '.cluster' <<<"$request")
revision=$(jq -er '.taskDefinition' <<<"$request")
account=$(aws sts get-caller-identity --region "$region" --query Account --output text)
[[ "$account" == "$DEV_ACCOUNT_ID" && "$account" == "$(jq -er '.account_id' <<<"$job")" ]] || exit 1
[[ "$revision" == "${APPROVED_TASK_DEFINITION_ARN:?Set the reviewed revision ARN}" ]] || exit 1
```

### Submit one manual request

After launch approval, set `RUN_TOKEN` to a fresh UUID and retain it with the task ARN. Submit the selected request once. A manual run can overlap an enabled schedule.

```bash
run=$(aws ecs run-task --region "$region" --cli-input-json "$request" \
  --client-token "${RUN_TOKEN:?Set a unique token for this execution}" --output json)
jq '{failures, tasks: [.tasks[]?.taskArn]}' <<<"$run"
task=$(jq -er 'select(.failures == [] and (.tasks | length) == 1)
               | .tasks[0].taskArn' <<<"$run")
```

A successful API response can contain placement failures. Stop unless ECS returned exactly one task ARN and no failures. If the response is lost, investigate the original request before launching again. An [idempotent retry](https://docs.aws.amazon.com/AmazonECS/latest/developerguide/ECS_Idempotency.html) uses the same token, cluster and parameters within the token's lifetime.

### Check completion and logs

```bash
if ! aws ecs wait tasks-stopped --region "$region" --cluster "$cluster" --tasks "$task"; then
  printf 'Waiter did not confirm completion. Inspect task %s before retrying.\n' "$task" >&2
fi
result=$(aws ecs describe-tasks --region "$region" --cluster "$cluster" \
  --tasks "$task" --output json)
jq '{failures, tasks: [.tasks[] | {lastStatus, stopCode, stoppedReason,
     containers: [.containers[] | {name, imageDigest, exitCode, reason}]}]}' <<<"$result"
jq -e --arg task "$task" --arg revision "$revision" --argjson job "$job" '
  .failures == [] and (.tasks | length) == 1 and
  (.tasks[0] |
    .taskArn == $task and .taskDefinitionArn == $revision and
    .lastStatus == "STOPPED" and .stopCode == "EssentialContainerExited" and
    ([.containers[] | select(.name == $job.container_name) | .exitCode] == [0]))
' <<<"$result"
```

The [waiter](https://docs.aws.amazon.com/cli/latest/reference/ecs/wait/tasks-stopped.html) checks only for `STOPPED`. If the task is still running, check the same task again. For either job, expect `EssentialContainerExited` and exit code `0` from the container named by `job.container_name`. A GuardDuty agent may appear first. Record the application container's `imageDigest` and verify it against the reviewed image. If the pinned digest identifies an image index, check its `linux/amd64` manifest digest.

Use the task ID to read just this execution's log stream. Compare the log group's encryption key and retention with the foundation settings.

```bash
group=$(jq -er '.log_group_name' <<<"$job")
container=$(jq -er '.container_name' <<<"$job")
aws logs describe-log-groups --region "$region" --log-group-name-prefix "$group" \
  --output json | jq -e --arg group "$group" --argjson f "$foundation" '
    [.logGroups[] | select(.logGroupName == $group)] |
    length == 1 and .[0].kmsKeyId == $f.logging.kms_key_arn and
    .[0].retentionInDays == $f.logging.retention_days
  '
aws logs get-log-events --region "$region" --log-group-name "$group" \
  --log-stream-name "ecs/$container/${task##*/}" --start-from-head \
  --query 'events[].message' --output json
```

Require exit code `0` **and** the expected message in that task's stream. Record the job name, revision, task ARN, container result and log evidence separately for each run.

| Job | Required evidence | What it proves |
| --- | --- | --- |
| `synthetic-version` | A `psql (PostgreSQL) 16.` version line | The image started the client through the override. It made no database check. |
| `synthetic-db` | `synthetic: PostgreSQL query succeeded over verified TLS` | The default entry point connected to the selected database and completed the read-only check over verified TLS. |

To check the other deployed job, [repeat the launch review](#review-and-launch-one-task) with its `JOB_NAME`, approved revision and a new token. No new publication or Terraform apply is needed.

If a run fails, identify where it stopped before retrying.

- **Invocation or placement failed.** Inspect the CLI error or `failures` array. Check the approved revision, cluster, launch permissions and capacity. Resolve any uncertain request outcome before submitting another.
- **Task failed to start.** For `TaskFailedToStart`, review the stop reason, image availability, execution role, log configuration, private endpoints and S3. Check secret access, the current version and its key only for `synthetic-db`.
- **Application exited unsuccessfully.** For `synthetic-version`, check the executable, arguments and image. For `synthetic-db`, check the login, database name, listener port, security group rules and CA bundle. The script suppresses client diagnostics to protect credentials. Keep `verify-full` enabled.
- **Log stream missing.** Confirm container startup, group, container name and task ID. Check log delivery permissions and the logging key policy. A stopped task alone does not establish success.

## Inspect a provisioned schedule

After each approved apply, read `ecs_job_schedules` from application state. It contains only provisioned schedules, including disabled ones, and is `{}` for an on-demand-only deployment. Use it to check configuration. Look up individual runs in CloudTrail and ECS. If the output is missing, verify the deployed version and actual schedules before proceeding.

Use the [launch review](#review-and-launch-one-task) for the same `JOB_NAME` through the account and revision checks. Stop before the manual request. The deployer can pass just the selected `schedule`, `job` and `foundation` to an observer with `scheduler:GetSchedule` in the workload Region.

```bash
schedules=$(terraform -chdir="$app" output -json ecs_job_schedules)
schedule=$(jq -ec --arg name "$JOB_NAME" '.[$name] | select(. != null)' <<<"$schedules")
jq . <<<"$schedule"
```

Compare the [live schedule](https://docs.aws.amazon.com/scheduler/latest/APIReference/API_GetSchedule.html) with the approved expression, schedule metadata and `job.run_task`. Stop on any mismatch.

```bash
aws scheduler get-schedule --region "$region" \
  --group-name "$(jq -er '.group_name' <<<"$schedule")" \
  --name "$(jq -er '.name' <<<"$schedule")" --output json |
  jq '{Arn, State, ScheduleExpression, ScheduleExpressionTimezone, FlexibleTimeWindow,
       target: (.Target | {Arn, RoleArn, EcsParameters, RetryPolicy, DeadLetterConfig,
                           has_input: (.Input != null)})}'
```

- Match `Arn` and `State` to `arn` and `state`. Expect `DISABLED` before activation, UTC and flexible window `OFF`.
- Match the target cluster ARN, `scheduler_role_arn` and `dlq_arn`. Expect one `FARGATE` task on `1.4.0`, `TaskDefinitionArn` equal to both `task_definition_arn` and the approved revision, and no input overrides.
- Compare the private subnet IDs as a set. Require only the selected job's security group and `AssignPublicIp = DISABLED`. Check zero retries and a maximum event age of 300 seconds.

## Activate and verify one schedule

First confirm the [manual run succeeded](#check-completion-and-logs) for the same revision with the schedule disabled. Review the cadence, cost and risk of overlap. [Scheduler delivery](https://docs.aws.amazon.com/scheduler/latest/UserGuide/what-is-scheduler.html) can produce duplicates. Neither launch path waits for earlier tasks to finish.

In the deployment shell, start with the complete approved map. Set `JOB_NAME` to the inspected key. The following changes only that entry and stops if the key is missing.

```bash
next=$(jq -ec --arg name "$JOB_NAME" '
  select(has($name)) | .[$name].enabled = true
' <<<"$TF_VAR_job_schedules")
export TF_VAR_job_schedules="$next"
```

Repeat the [plan, review and approved apply](#deploy-the-application). For activation alone, expect one in-place schedule change from `DISABLED` to `ENABLED` and the corresponding output update. [Read the schedule again](#inspect-a-provisioned-schedule) and confirm `ENABLED`. Record the group, schedule ARN, role ARN, revision and expected UTC invocation window.

**Observe the scheduled invocation without submitting another `RunTask`.** An observer with `cloudtrail:LookupEvents` can [look up](https://docs.aws.amazon.com/cli/latest/reference/cloudtrail/lookup-events.html) the [ECS management event](https://docs.aws.amazon.com/AmazonECS/latest/developerguide/logging-using-cloudtrail.html) in the workload Region. Set `WINDOW_START` and `WINDOW_END` to UTC timestamps bracketing the expected invocation. This filters by the dedicated role and prints only selected fields.

```bash
unset task
role=$(jq -er '.scheduler_role_arn' <<<"$schedule")
aws cloudtrail lookup-events --region "$region" \
  --start-time "${WINDOW_START:?Set the UTC start time}" \
  --end-time "${WINDOW_END:?Set the UTC end time}" \
  --lookup-attributes AttributeKey=EventName,AttributeValue=RunTask --output json |
  jq --arg role "$role" '
    .Events[].CloudTrailEvent | fromjson |
    select(.eventSource == "ecs.amazonaws.com" and
           .userIdentity.sessionContext.sessionIssuer.arn == $role) |
    {eventTime, eventID, errorCode, cluster: .requestParameters.cluster,
     revision: .requestParameters.taskDefinition,
     failures: [.responseElements.failures[]?.reason],
     tasks: [.responseElements.tasks[]?.taskArn]}'
```

Verify the cluster and revision, check for errors and placement failures, and record the returned task ARN when available. Allow for CloudTrail delivery delay. If needed, correlate recent running and stopped tasks by family, revision and creation time. A nearby manual run can have the same revision.

Once the scheduled task is identified, set `task` to **its** ARN in the reviewed shell and repeat [completion and log checks](#check-completion-and-logs) with the matching `job`, `foundation`, `region`, `cluster` and `revision`. Never reuse the manual task ARN. Record each distinct task separately. If attribution or delivery is uncertain, investigate before retrying.

### Diagnose a missed or failed run

Use the [`AWS/Scheduler` metrics](https://docs.aws.amazon.com/scheduler/latest/UserGuide/monitoring-cloudwatch.html) for the dedicated `ScheduleGroup` and the expected time window. An invocation attempt or an empty queue alone cannot establish success.

| Observation | Next check |
| --- | --- |
| No `InvocationAttemptCount` | Confirm live state, group, UTC expression, observation window and metric availability. |
| `TargetErrorCount` or `InvocationDroppedCount` | Check role trust, `RunTask` and `PassRole` grants, cluster and revision. Compare `InvocationsSentToDeadLetterCount` with `InvocationsFailedToBeSentToDeadLetterCount`. For failed delivery to SQS, check the queue ARN and send permission. |
| ECS API response but no task | Check [`RunTask` failures](https://docs.aws.amazon.com/AmazonECS/latest/APIReference/API_RunTask.html) and capacity. An HTTP 200 can include placement failures. Do not rely on a DLQ message for this case. |
| Task ARN returned | Inspect ECS startup, stop reason, the named container's exit code and its log stream. Scheduler does not monitor the task after launch. |

The 300-second event age applies to delivery. It imposes no task runtime limit. Automatic invocation retries are off. The [dead-letter queue](https://docs.aws.amazon.com/scheduler/latest/UserGuide/configuring-schedule-dlq.html) can capture failed deliveries. It is a standard SQS queue with SQS-managed encryption and 14-day retention. Check [approximate queue counts](https://docs.aws.amazon.com/cli/latest/reference/sqs/get-queue-attributes.html) with `sqs:GetQueueAttributes` without consuming messages.

```bash
aws sqs get-queue-attributes --region "$region" \
  --queue-url "$(jq -er '.dlq_url' <<<"$schedule")" \
  --attribute-names ApproximateNumberOfMessages ApproximateNumberOfMessagesNotVisible \
    ApproximateNumberOfMessagesDelayed --output json
```

Counts can lag. Have an authorized operator investigate and preserve required evidence before retention expires or the queue is deleted. Keep raw events and message bodies private. Resolve the original outcome before approving any manual rerun.

## Disable schedules and drain tasks

Pause manual launches for affected jobs. Use the original application backend and default workspace. In a new shell, restore the [selected handoff](#pass-only-the-selected-foundation-references), digest, applicable secret ARN, [backend settings](#initialize-the-application-backend), complete deployed `job_schedules` map and any deployed `service` object. Check the current launch and schedule outputs before changing inputs.

To pause one schedule, set `JOB_NAME` to the affected key. Keep its expression and all other entries.

```bash
next=$(jq -ec --arg name "$JOB_NAME" '
  select(has($name)) | .[$name].enabled = false
' <<<"$TF_VAR_job_schedules")
export TF_VAR_job_schedules="$next"
```

For full shutdown, repeat for every enabled key before planning. Review and apply a [fresh plan](#deploy-the-application) with only the intended state changes, then [verify each live state](#inspect-a-provisioned-schedule) is `DISABLED`. Skip the state change for jobs without an enabled schedule.

Disabling a schedule leaves its queue and on-demand launch path available. It does not cancel in-flight requests or running tasks. Check recent invocations and let outstanding work finish. An operator with `ecs:ListTasks` can check each deployed family across revisions. The example checks all jobs for a full shutdown. For a single job, set `JOB_NAME` to its key and replace the `names=` line with `names=$JOB_NAME`.

```bash
set -euo pipefail
launches=$(terraform -chdir="$app" output -json ecs_job_launches)
jq -e 'length > 0' <<<"$launches"
names=$(jq -r 'keys[]' <<<"$launches")
while IFS= read -r name; do
  job=$(jq -ec --arg name "$name" '.[$name]' <<<"$launches")
  region=$(jq -er '.primary_region' <<<"$job")
  cluster=$(jq -er '.run_task.cluster' <<<"$job")
  revision=$(jq -er '.run_task.taskDefinition' <<<"$job")
  family=${revision##*/}
  family=${family%:*}
  account=$(aws sts get-caller-identity --region "$region" --query Account --output text)
  [[ "$account" == "$DEV_ACCOUNT_ID" && "$account" == "$(jq -er '.account_id' <<<"$job")" ]] || exit 1
  printf 'Checking %s on %s\n' "$family" "$cluster"
  aws ecs list-tasks --region "$region" --cluster "$cluster" --family "$family" \
    --desired-status RUNNING --output json | jq -e '.taskArns == []'
done <<<"$names"
```

If the plural output is missing on a pre-upgrade deployment, verify the original `ecs_job_launch` and check its family before removal. Never interpret a missing output as an empty cluster. [ListTasks](https://docs.aws.amazon.com/cli/latest/reference/ecs/list-tasks.html) filters on desired status. Confirm that recently submitted and stopping tasks have actually reached `STOPPED` with `describe-tasks`. Wait for outstanding runs and repeat the check before proceeding.

For an upgrade, keep affected schedules disabled during the change. Verify the new target, invocation permissions and manual run before [restoring previously enabled schedules](#activate-and-verify-one-schedule).

## Remove only the application

Choose the resources to retire. Preserve all inputs for retained workloads and keep the foundation available throughout.

- For affected jobs, [disable schedules and drain tasks](#disable-schedules-and-drain-tasks). Preserve required logs and [review each affected DLQ](#diagnose-a-missed-or-failed-run).
- For the HTTP service, [scale down and verify drainage](SERVICE.md#retire-the-service) before removal.

**Removing a schedule deletes its queue and remaining messages. Removing a job or service deletes its application log group and streams.**

### Retire a schedule and keep the job

Remove only that disabled key from `TF_VAR_job_schedules`. Keep all job inputs and any other schedule entries. Review a [normal application plan](#deploy-the-application) for exactly five deletions under the selected `module.ecs_schedule` instance. After the approved apply, confirm the key is absent from `ecs_job_schedules` and still present in `ecs_job_launches`.

### Retire one of two jobs

[Select only the job to keep](#pass-only-the-selected-foundation-references) in `TF_VAR_foundations`. Remove the retired job's schedule key in the same plan if it still exists. Terraform rejects a schedule for an unselected job. Preserve the other schedule, image digest and, if keeping `synthetic-db`, `TF_VAR_database_secret_arn`.

Follow the [normal application plan and approval process](#deploy-the-application). Expect five deletions for the job plus five if retiring its schedule with it. Require no changes to retained resources. After applying, check both output maps for the intended keys. Keep the shared image and foundation available.

### Retire all jobs and retain the service

First disable and drain every affected job. Confirm that `TF_VAR_service` contains the complete reviewed service configuration. Clear any competing job assignments in variable files or command-line arguments.

```bash
: "${TF_VAR_service:?Restore the service configuration to retain}"
export TF_VAR_service
unset TF_VAR_foundation TF_VAR_foundations
unset TF_VAR_image_digest TF_VAR_database_secret_arn
export TF_VAR_job_schedules='{}'
```

Review a [normal application plan](#deploy-the-application). Expect five deletions per job plus five per remaining schedule. Require all service resources to remain unchanged. After the approved apply, check that `ecs_job_launches` and `ecs_job_schedules` are empty. [Verify the retained service](SERVICE.md#verify-the-running-service) at its approved capacity.

### Remove the complete application

**A destroy plan removes every workload in this application state.** To keep any jobs, follow [service-only removal](SERVICE.md#remove-the-service-and-retain-jobs). To keep the service, use [job-only removal](#retire-all-jobs-and-retain-the-service).

For complete removal, disable and drain all jobs and [drain the service](SERVICE.md#retire-the-service) where applicable. Retain the deployed inputs, including disabled schedule entries and the service configuration at zero desired capacity. The input contract requires at least one workload selection. Keep the service metadata for verification. Create a fresh private plans directory with `plans=$(mktemp -d)` if needed.

```bash
terraform -chdir="$app" plan -destroy -input=false -out="$plans/remove.tfplan"
terraform -chdir="$app" show "$plans/remove.tfplan"
```

Expect five deletions per deployed job, five per remaining schedule and twelve for the HTTP service if configured. Review every affected task definition, log group, role, policy, schedule, group, queue, service, security group, connectivity rule and readiness resource. Stop if the plan includes anything outside the application inventory. After separate removal approval, apply the reviewed plan.

```bash
terraform -chdir="$app" apply "$plans/remove.tfplan"
terraform -chdir="$app" state list
```

Expect an empty application resource list. The foundation still owns the cluster, repository, job networks, keys and database. These resources can continue to incur charges. Leave the bootstrap backend intact.

If the service was present, complete [post-removal verification](SERVICE.md#verify-service-removal) with the retained metadata before closing the shell. Remove its ARN from the approved application inventory only after confirming retirement.

Dispose of saved plans securely and close the dedicated shell. If you plan to redeploy, keep the images and any required login and secret available. Refresh the selected foundation references before planning again.

## Retire the dev foundation separately

Confirm all dependent workloads have been removed. Have the image, login and secret owners review other consumers before removing any published image, revoking the login or scheduling secret deletion. Application Terraform manages none of these.

Before approving a [dev foundation destroy](../../../docs/quickstart.md#development-and-minimal-profiles), move any secret you need to retain to a key that will remain available and verify access. For a disposable secret, schedule deletion with a recovery window and confirm `DeletedDate` using `describe-secret`. A [KMS key pending deletion](https://docs.aws.amazon.com/kms/latest/developerguide/deleting-keys.html) cannot decrypt the secret, even during the secret's recovery window. Preserve required database data and images before approving the foundation plan.

Removing the synthetic application alone leaves the foundation deployed. For a separate dev foundation Destroy, select `reconcile_workload_account=true` if you want to review [IAM cleanup](../../../scripts/bootstrap/README.md#after-a-foundation-destroy) after it succeeds. If cleanup was deferred, use standalone `destroyed` reconciliation while the foundation is still absent.
