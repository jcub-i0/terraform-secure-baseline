# Deploy and retire the application-owned HTTP service in dev

Use `synthetic-http` to run a private HTTP server on the existing dev ECS cluster. By default, ECS maintains one Fargate task. Its health check requests `/health` from inside the container on port `8080`.

The service can run alone or alongside the [synthetic jobs](README.md). They share application state and an ECR repository. The service has its own image digest, roles, log group and task security group. Leave the foundation's `ecs_services` map and release workflow unchanged.

1. [Obtain the foundation references](#obtain-the-foundation-references) and [publish the HTTP image](#publish-the-http-image).
2. [Configure the application](#configure-the-application) and [review the service plan](#review-the-service-plan).
3. [Verify the running service](#verify-the-running-service) and [check the shared cluster](#verify-the-shared-cluster).
4. [Drain and retire the service](#retire-the-service), then [verify removal](#verify-service-removal).

## Ownership and prerequisites

| Owner | Responsibilities |
| --- | --- |
| Bootstrap | State bucket, state encryption key and platform identities |
| Foundation | Cluster, VPC, private subnets, interface endpoints and their security group, S3 gateway endpoint, ECR repository, logging key and retention settings |
| Application | ECS service, task definition, role pair, execution policy, log group, task security group and three connectivity rules |
| Image publisher | Reviewed HTTP image and immutable ECR publication |
| Application operator | Deployment review, runtime verification, retirement and image retention decisions |

The [application backend](backend.tf) uses `applications/synthetic.tfstate`. The [dev foundation](../../../environments/dev/backend.tf) uses `foundation.tfstate` in the same bucket. Each root has its own lock. IAM, S3 and KMS permissions determine access to each state object. **Restore every workload you intend to keep before each plan.** Omitting an existing service, job or schedule can delete it.

Use a trusted dev deployer with application backend access and permission to manage the listed ECS, IAM, CloudWatch Logs and security group resources. Scope `iam:PassRole` to the two service roles for `ecs-tasks.amazonaws.com`. The deployer needs permission to associate the logging key, including [KMS key description](../../../modules/ecs_workload_iam/README.md#encrypted-cloudwatch-logs).

The deployer must be able to create and revoke one ingress rule on the shared interface endpoint security group. That authority can affect other workloads. Review the identity and the exact rule changes before deployment and removal. The foundation retains the group and all its other rules.

Obtain approval for each live operation. Use a dedicated Bash shell from the repository root, Terraform `1.17.3`, AWS CLI v2, `jq` and Git. Publication also requires Docker and `docker-credential-ecr-login`. Keep credentials, state and saved plans private. Stop on errors and confirm the intended identity whenever switching roles.

## Obtain the foundation references

Follow the [dev foundation prerequisites](README.md#prepare-the-dev-foundation). The shipped [inventory](../../../environments/dev/container-workloads.auto.tfvars.json) already declares `synthetic` as an explicit repository. The foundation's `test` service can stay unreleased. Check that no other workload owns the intended service name, role names or log group.

After the approved foundation deployment, the foundation operator selects one [service handoff](../../../environments/dev/outputs.tf) from the initialized dev backend.

```bash
set -euo pipefail
export AWS_PAGER=""
export TF_WORKSPACE=default
app=applications/synthetic/dev
: "${DEV_ACCOUNT_ID:?Set the independently verified dev account ID}"

service_foundation=$(
  terraform -chdir=environments/dev output -json ecs_service_foundations |
    jq -ec --arg account "$DEV_ACCOUNT_ID" '
      .synthetic | select(.environment == "dev" and .account_id == $account)
    '
)
```

If operators differ, transfer only `service_foundation` through a trusted channel. The application operator sets the same shell options, workspace, `app` and independently verified `DEV_ACCOUNT_ID`, then uses the received JSON. The application needs no foundation state access.

```bash
jq -e --arg account "$DEV_ACCOUNT_ID" '
  .account_id == $account and .environment == "dev" and
  (.network.compute_private_subnet_ids | length) > 0
' <<<"$service_foundation"

region=$(jq -er '.primary_region' <<<"$service_foundation")
prefix=$(jq -er '.name_prefix' <<<"$service_foundation")
repository=$(jq -er '.repository.repository_url' <<<"$service_foundation")
cluster=$(jq -er '.cluster.arn' <<<"$service_foundation")
[[ "$prefix" == *-dev && "${repository##*/}" == "$prefix-synthetic" ]] || exit 1
```

Compare the cluster, VPC, private subnets, endpoint security group, S3 prefix list, repository, logging settings and optional GuardDuty agent repository with the approved foundation. Refresh the handoff after foundation changes. When retaining jobs, both handoffs must agree on the shared values, including the ordered private subnets and repository.

## Publish the HTTP image

The existing [HTTP Dockerfile](../../../tests/fixtures/deployment/minimal-http-app/Dockerfile) runs BusyBox as a non-root user. The [publisher](../../../scripts/deployment/deploy-application.sh) normally tags images with `sha-<commit>`. Use `http-<commit>` for this image so both builds can use the same commit and immutable repository.

Use a clean checkout of the reviewed source and an authorized dev image publisher. If the tag already exists, verify the original publication and its ECR digest before reusing it. Preserve the job image and its tag.

```bash
commit=$(git rev-parse HEAD)
[[ "$commit" == "${APPROVED_COMMIT:?Set the reviewed source commit}" ]] || exit 1
changes=$(git status --porcelain --untracked-files=all)
[[ -z "$changes" ]] || exit 1

publication=$(mktemp -d)
http_tag="http-$commit"
scripts/deployment/deploy-application.sh publish \
  --environment dev --service synthetic-http --repository-name synthetic \
  --cloud-name "${prefix%-dev}" --region "$region" \
  --expected-account-id "$DEV_ACCOUNT_ID" \
  --build-context tests/fixtures/deployment/minimal-http-app \
  --platform linux/amd64 --image-tag "$http_tag" \
  --metadata-file "$publication/http.json"

http_digest=$(jq -er --arg uri "$repository" --arg commit "$commit" \
  --arg tag "$http_tag" '
    select(.repository_uri == $uri and .source_commit == $commit and
           .source_dirty == false and .image_tag == $tag and
           .platform == "linux/amd64") |
    .image_digest | select(test("^sha256:[0-9a-f]{64}$"))
  ' "$publication/http.json")
printf 'Review HTTP image %s@%s\n' "$repository" "$http_digest"
```

Record the commit, repository, tag and ECR digest. If operators differ, pass the reviewed digest to the deployer as `http_digest`. The application uses the digest directly. No foundation release PR is needed.

## Configure the application

Switch to the approved application deployment identity. Check variable files and command-line inputs for conflicting assignments.

**New service-only deployment.** Confirm that no deployed jobs or schedules need to be retained before clearing job inputs.

```bash
unset TF_VAR_foundation TF_VAR_foundations
unset TF_VAR_image_digest TF_VAR_database_secret_arn
export TF_VAR_job_schedules='{}'
```

**Service with jobs.** Skip the preceding block. Restore the complete [job selection](README.md#pass-only-the-selected-foundation-references), job digest, applicable credential ARN and [schedule map](README.md#choose-schedules-for-deployed-jobs). Keep disabled schedule entries too.

For either deployment, set the independent service input. The top-level `image_digest` applies only to jobs.

```bash
TF_VAR_service=$(jq -cn --argjson foundation "$service_foundation" \
  --arg digest "$http_digest" '
    {foundation: $foundation, image_digest: $digest, desired_count: 1}
  ')
export TF_VAR_service
```

[Initialize the shared application backend](README.md#initialize-the-application-backend) with the verified dev bucket and full state CMK ARN. In a fresh shell, restore the approved digest and current desired count before planning. Reusing the example count of one would restart a drained service.

## Review the service plan

Create a [saved application plan](README.md#deploy-the-application). Stop before applying it. Adding the service to empty state or unchanged jobs should add twelve managed resources.

| Module | Resources | Count |
| --- | --- | ---: |
| `module.ecs_service_iam` | Execution role, task role and inline execution policy | 3 |
| `module.service_network[0]` | Two task egress rules and one endpoint ingress rule | 3 |
| `module.ecs_service[0]` | Task security group, log group, task definition and ECS service | 4 |
| `module.ecs_service[0]` | Terraform execution-policy and security-policy readiness resources | 2 |

From empty state, two jobs plus the service contribute 22 additions. Two schedules bring the total to 32. Check the following against the approved inputs.

- The HTTP image uses the approved repository and digest. Expect Linux `X86_64`, Fargate `1.4.0`, 256 CPU units and 512 MiB.
- The execution role can pull from the selected repository and optional GuardDuty agent repository, write to its own log group and use the logging key through CloudWatch Logs. The task role has no application policies. Neither role needs database credentials.
- The service uses the selected private subnets and its own security group with public IP assignment disabled. The [three rules](service_network/main.tf) allow TCP 443 to the interface endpoint group, matching ingress on that group and TCP 443 to the S3 prefix list. Expect no task ingress, database rule or general internet egress.
- The log group is `/aws/ecs/<name_prefix>/synthetic-http` with the supplied logging key and retention. The task checks `http://127.0.0.1:8080/health` using BusyBox `wget`.
- Terraform owns the fixed desired count. The deployment circuit breaker and rollback are enabled. Expect no load balancer or autoscaling resources.

Stop on unexpected replacements, deletions or changes to retained workloads or shared resources. After approval, [apply the exact plan and verify state encryption](README.md#deploy-the-application).

## Verify the running service

Read the [application output](outputs.tf) after the approved apply. The first block also recovers service metadata in a fresh shell. Restore the approved `TF_VAR_service`, `http_digest`, foundation references and [backend settings](README.md#initialize-the-application-backend) first.

```bash
runtime=$(terraform -chdir="$app" output -json ecs_service_runtime)
jq -e --arg account "$DEV_ACCOUNT_ID" --arg region "$region" \
  --arg cluster "$cluster" --arg digest "$http_digest" \
  --arg name "$prefix-synthetic-http" --arg group "/aws/ecs/$prefix/synthetic-http" \
  --argjson requested "$TF_VAR_service" '
    .account_id == $account and .primary_region == $region and
    .cluster_arn == $cluster and .service_name == $name and
    .container_name == "synthetic-http" and .container_port == 8080 and
    .log_group_name == $group and .image_digest == $digest and
    .desired_count == ($requested.desired_count // 1)
  ' <<<"$runtime"

http_arn=$(jq -er '.service_arn' <<<"$runtime")
http_name=$(jq -er '.service_name' <<<"$runtime")
http_revision=$(jq -er '.task_definition_arn' <<<"$runtime")
http_sg=$(jq -er '.security_group_id' <<<"$runtime")
http_group=$(jq -er '.log_group_name' <<<"$runtime")
account=$(aws sts get-caller-identity --region "$region" --query Account --output text)
[[ "$account" == "$DEV_ACCOUNT_ID" ]] || exit 1
```

Retain the service metadata through retirement. A separate observer can use the reviewed runtime metadata, image digest and selected foundation references without state access. Recheck the account and Region under the observer identity.

At zero capacity, continue with the [drain checks](#scale-down). The following examples verify one running task. For larger deployments, verify every task against the approved count and revision.

### Check deployment convergence

The [ECS waiter](https://docs.aws.amazon.com/cli/latest/reference/ecs/wait/services-stable.html) checks deployment and task counts. A rollback can leave an older revision stable. Verify the exact revision that reached steady state.

```bash
aws ecs wait services-stable \
  --region "$region" --cluster "$cluster" --services "$http_arn"

service_result=$(aws ecs describe-services \
  --region "$region" --cluster "$cluster" --services "$http_arn" --output json)

jq -e --argjson r "$runtime" --argjson f "$service_foundation" '
  .failures == [] and (.services | length) == 1 and
  (.services[0] |
    .serviceArn == $r.service_arn and .clusterArn == $r.cluster_arn and
    .status == "ACTIVE" and .taskDefinition == $r.task_definition_arn and
    .desiredCount == $r.desired_count and .runningCount == $r.desired_count and
    .pendingCount == 0 and (.deployments | length) == 1 and
    .deployments[0].status == "PRIMARY" and
    .deployments[0].rolloutState == "COMPLETED" and
    .deployments[0].taskDefinition == $r.task_definition_arn and
    .networkConfiguration.awsvpcConfiguration.assignPublicIp == "DISABLED" and
    .networkConfiguration.awsvpcConfiguration.securityGroups == [$r.security_group_id] and
    (.networkConfiguration.awsvpcConfiguration.subnets | sort) ==
      ($f.network.compute_private_subnet_ids | sort) and
    .loadBalancers == [])
' <<<"$service_result"
```

If the waiter times out or the revision differs, inspect service events, rollout reasons and recently stopped tasks. The [deployment circuit breaker](https://docs.aws.amazon.com/AmazonECS/latest/developerguide/deployment-circuit-breaker.html) needs a completed deployment to roll back to. A first deployment can stall. Check the image, execution permissions, endpoint rules and health command before approving a corrective plan.

### Check the task definition and container

```bash
aws ecs describe-task-definition \
  --region "$region" --task-definition "$http_revision" --output json |
  jq '.taskDefinition | {
    taskDefinitionArn, executionRoleArn, taskRoleArn, cpu, memory, runtimePlatform,
    containers: [.containerDefinitions[] |
      {name, image, portMappings, healthCheck, logConfiguration}]
  }'

http_task=$(aws ecs list-tasks \
  --region "$region" --cluster "$cluster" \
  --service-name "$http_name" --desired-status RUNNING --output json |
  jq -er '.taskArns | select(length == 1) | .[0]')

http_result=$(aws ecs describe-tasks \
  --region "$region" --cluster "$cluster" --tasks "$http_task" --output json)

jq -e --arg task "$http_task" --argjson r "$runtime" '
  .failures == [] and (.tasks | length) == 1 and
  (.tasks[0] |
    .taskArn == $task and .clusterArn == $r.cluster_arn and
    .group == ("service:" + $r.service_name) and
    .taskDefinitionArn == $r.task_definition_arn and
    .launchType == "FARGATE" and .platformVersion == "1.4.0" and
    .lastStatus == "RUNNING" and .desiredStatus == "RUNNING" and
    .healthStatus == "HEALTHY" and
    ([.containers[] | select(.name == $r.container_name) |
      {lastStatus, healthStatus}] ==
      [{lastStatus:"RUNNING", healthStatus:"HEALTHY"}]))
' <<<"$http_result"

jq '.tasks[0].containers |
  map({name, image, imageDigest, lastStatus, healthStatus})' <<<"$http_result"
```

Match the registered `repository@digest` and both role ARNs to the reviewed deployment. Check the live [execution and task roles](../../../modules/ecs_workload_iam/main.tf) named `<name_prefix>-synthetic-http-ecs-execution` and `<name_prefix>-synthetic-http-ecs-task`. Verify ECS task trust, the scoped execution policy and the absence of unexpected inline or attached policies on either role.

Compare the running `synthetic-http` container's `imageDigest` with the approved digest. For an [image index](https://docs.aws.amazon.com/AmazonECR/latest/userguide/docker-push-multi-architecture-image.html), resolve the selected `linux/amd64` manifest and verify its digest.

Compare the [health check](https://docs.aws.amazon.com/AmazonECS/latest/developerguide/healthcheck.html) with [main.tf](main.tf). Expect `CMD` followed by `busybox wget -q -O /dev/null http://127.0.0.1:8080/health`, a 30-second interval, three-second timeout, three retries and a five-second start period. Require `HEALTHY` after startup. Investigate `UNKNOWN` or `UNHEALTHY` before acceptance.

Use the [cluster's effective Fargate Runtime Monitoring setting](../../../docs/ecs-runtime-design.md#deployment-profile-policy). The refreshed service handoff supplies `guardduty_agent_ecr_repository_arn` when enabled and `null` when disabled.

- **Enabled.** Verify exactly one running GuardDuty agent alongside the application. Its name is `aws-gd-agent` or starts with `aws-guardduty-agent-`. Check [GuardDuty coverage](https://docs.aws.amazon.com/cli/latest/reference/guardduty/list-coverage.html) for the same account, Region and cluster. Require `AUTO_MANAGED`, `HEALTHY` and no unresolved issues.
- **Disabled.** Verify the execution role has no GuardDuty agent repository grant. No injected agent is required. The coverage record may be absent or show Fargate management type `DISABLED`.

### Check private networking and logging

```bash
endpoint_sg=$(jq -er '.network.interface_endpoints_sg_id' <<<"$service_foundation")
aws ec2 describe-security-group-rules --region "$region" \
  --filters "Name=group-id,Values=$http_sg,$endpoint_sg" --output json |
  jq --arg sg "$http_sg" '
    [.SecurityGroupRules[] |
      select(.GroupId == $sg or .ReferencedGroupInfo.GroupId == $sg) |
      {SecurityGroupRuleId, GroupId, IsEgress, IpProtocol, FromPort, ToPort,
       PrefixListId, ReferencedGroupInfo, CidrIpv4, CidrIpv6}]'

aws logs describe-log-groups --region "$region" \
  --log-group-name-prefix "$http_group" --output json |
  jq -e --arg group "$http_group" --argjson f "$service_foundation" '
    [.logGroups[] | select(.logGroupName == $group)] |
    length == 1 and .[0].kmsKeyId == $f.logging.kms_key_arn and
    .[0].retentionInDays == $f.logging.retention_days
  '

stream="ecs/synthetic-http/${http_task##*/}"
aws logs describe-log-streams --region "$region" --log-group-name "$http_group" \
  --log-stream-name-prefix "$stream" --output json |
  jq -e --arg stream "$stream" '
    [.logStreams[] | select(.logStreamName == $stream)] | length == 1
  '
```

Verify exactly the three planned TCP 443 relationships, including the selected S3 prefix list. Record their rule IDs. Confirm the task group has no inbound, database or unrestricted internet rules.

The server can be quiet. A stream establishes stream creation. The loopback check establishes HTTP liveness inside the container. Neither demonstrates external reachability or a business transaction. Retain the approved revision, digest, service and task ARNs, health results, rule IDs and logging evidence.

## Verify the shared cluster

Pass the reviewed service ARN to the foundation operator. The [baseline validator](../../../scripts/validation/README.md#ecs-runtime-and-iam-validation) checks membership against the union of foundation services and independently approved application ARNs. Never infer the expected inventory from live service discovery.

For a cluster whose only application-owned service is `synthetic-http`, the authorized foundation operator runs the following with the initialized dev foundation backend. If other application services exist, include every approved application ARN in the array. Exclude foundation-managed services.

```bash
application_arns=$(jq -cn --arg arn "$http_arn" '[$arn]')
EXPECTED_ACCOUNT_ID="$DEV_ACCOUNT_ID" \
EXPECTED_APPLICATION_ECS_SERVICE_ARNS_JSON="$application_arns" \
  ./scripts/validation/validate-ecs-runtime.sh dev
```

The full validation and evidence export runners accept the same variable. For GitHub evidence, have the authorized operator set it in `dev-plan` only. Keep it absent at repository and organization scope. Retain the ARN at zero capacity until retirement is confirmed.

Missing, unexpected or overlapping service identities fail validation. A successful inventory comparison establishes membership. The application operator remains responsible for checking the service's revision, IAM, health, GuardDuty instrumentation and logs.

## Retire the service

Use two separately reviewed changes. First set desired capacity to zero and verify drainage. Then remove the service resources. Preserve required logs before removing the log group.

Restore the deployed inputs, original application backend and default workspace. Retain all desired jobs and schedules. If starting a new shell, recover the [service metadata](#verify-the-running-service) before removal. Confirm the account, Region, cluster, service ARN and current revision. Keep the metadata available even after the output disappears.

### Scale down

If capacity is already zero, keep the saved task list and skip to the live checks below. Otherwise record the current task ARNs, including replacements since the last health check. Keep the list with the retirement evidence so it remains available if the shell closes.

```bash
draining_tasks=$(aws ecs list-tasks --region "$region" --cluster "$cluster" \
  --service-name "$http_name" --desired-status RUNNING --output json |
  jq -ec '.taskArns | select(type == "array")')
jq . <<<"$draining_tasks"

next=$(jq -ec 'select(type == "object") | .desired_count = 0' \
  <<<"${TF_VAR_service:?Restore the deployed service input}")
export TF_VAR_service="$next"
```

Review a [fresh application plan](README.md#deploy-the-application). Expect an in-place desired-count change and the corresponding output update. Require no deletions, task definition replacements or unrelated changes. After approval, apply that exact plan.

**Live checks at zero capacity.** Confirm that the original service and revision remain active with no running or pending tasks.

```bash
aws ecs wait services-stable \
  --region "$region" --cluster "$cluster" --services "$http_arn"

aws ecs describe-services --region "$region" --cluster "$cluster" \
  --services "$http_arn" --output json |
  jq -e --arg arn "$http_arn" --arg revision "$http_revision" --arg cluster "$cluster" '
    .failures == [] and (.services | length) == 1 and
    (.services[0] |
      .serviceArn == $arn and .status == "ACTIVE" and
      .clusterArn == $cluster and .taskDefinition == $revision and
      .desiredCount == 0 and .runningCount == 0 and .pendingCount == 0)
  '

aws ecs list-tasks --region "$region" --cluster "$cluster" \
  --service-name "$http_name" --desired-status RUNNING --output json |
  jq -e '.taskArns == []'
```

[ListTasks](https://docs.aws.amazon.com/cli/latest/reference/ecs/list-tasks.html) filters on desired status. Review the recent `STOPPED` list for replacements and tasks still stopping. Combine any additional ARNs involved in this drain with the saved pre-drain list. If resuming at zero, restore that list as `draining_tasks` before verifying actual task status.

```bash
aws ecs list-tasks --region "$region" --cluster "$cluster" \
  --service-name "$http_name" --desired-status STOPPED --output json |
  jq '.taskArns'
```

Verify each recorded task. Skip this loop only if you confirmed that no tasks were launched.

```bash
task_arns=$(jq -er 'select(type == "array" and length > 0) | .[]' <<<"$draining_tasks")
while IFS= read -r retiring_task; do
  aws ecs wait tasks-stopped \
    --region "$region" --cluster "$cluster" --tasks "$retiring_task"

  aws ecs describe-tasks --region "$region" --cluster "$cluster" \
    --tasks "$retiring_task" --output json |
    jq -e --arg task "$retiring_task" --arg name "$http_name" '
      .failures == [] and (.tasks | length) == 1 and
      .tasks[0].taskArn == $task and .tasks[0].group == ("service:" + $name) and
      .tasks[0].lastStatus == "STOPPED"
    '
done <<<"$task_arns"
```

Resolve any missing task evidence or incomplete shutdown before approving removal. The service, roles, task definition, security group, rules and logs remain deployed. [Verify cluster membership](#verify-the-shared-cluster) with the same approved ARN list. To resume service, restore the approved positive count, review a fresh plan and repeat running service verification.

### Remove the service and retain jobs

Use this path when at least one job remains selected. Restore the complete job inputs and all retained schedule entries. Remove any service assignment from variable files or command-line inputs.

```bash
unset TF_VAR_service
```

Review a [normal application plan](README.md#deploy-the-application). Expect exactly twelve service-related deletions and removal of `ecs_service_runtime`. Require no changes to retained job definitions, schedules, queues or permissions. After separate approval, apply the reviewed plan and compare `ecs_job_launches` and `ecs_job_schedules` with the preceding deployment.

### Remove the final workload

If only the HTTP service remains, keep its complete input with `desired_count = 0` and follow [complete application removal](README.md#remove-the-complete-application). The input contract requires at least one configured workload. If retiring jobs as well, disable and drain them first and review the entire application inventory.

## Verify service removal

Use the metadata saved before removal. A [deleting service](https://docs.aws.amazon.com/AmazonECS/latest/APIReference/API_DeleteService.html) can disappear from `ListServices` while still `DRAINING`.

```bash
aws ecs describe-services --region "$region" --cluster "$cluster" \
  --services "$http_arn" --output json |
  jq '{failures, services: [.services[] |
    {serviceArn, status, desiredCount, runningCount, pendingCount}]}'

terraform -chdir="$app" state list
```

Require the exact service to be `INACTIVE` or, after ECS purges it, [reported as missing](https://docs.aws.amazon.com/AmazonECS/latest/developerguide/api_failures_messages.html) in the verified account, Region and cluster. Stop on `DRAINING`, permission failures or uncertain identity.

- Check that no managed service, service IAM or service network resources remain in application state. Complete application removal leaves an empty resource list.
- Check that the task security group and all three recorded rules are gone, including the ingress rule on the shared endpoint group. Confirm that the group and its other rules remain intact.
- Confirm removal of both roles and the log group. The former task definition revision should be inactive or deleted.
- Verify retained jobs and schedules, the foundation cluster, private networking, repository, shared keys and foundation-managed services against their recorded identities.

After confirming retirement, remove only the retired ARN from the approved application inventory, including `dev-plan` if configured. Preserve all other application ARNs. If none remain, the foundation operator can check the original foundation inventory explicitly.

```bash
EXPECTED_ACCOUNT_ID="$DEV_ACCOUNT_ID" \
EXPECTED_APPLICATION_ECS_SERVICE_ARNS_JSON='[]' \
  ./scripts/validation/validate-ecs-runtime.sh dev
```

Require the shared cluster and retained foundation service checks to pass. Preserve the results with the deployment and retirement evidence.

## Retain or remove the image

Application Terraform leaves published ECR images in the foundation repository. Review remaining consumers and recovery needs before separately approving image removal. Identify the HTTP publication by its recorded repository, tag and digest. Preserve job images and other required releases.

Keep the foundation available until all dependent workloads have been retired. Follow the [separate dev foundation retirement procedure](README.md#retire-the-dev-foundation-separately) only after verifying application removal.
