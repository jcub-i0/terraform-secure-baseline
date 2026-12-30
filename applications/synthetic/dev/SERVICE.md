# Run the private HTTP service in dev

`synthetic-http` runs one Fargate task by default and checks `/health` on port `8080` inside the container. It shares application state and an ECR repository with the [synthetic jobs](README.md), but has its own image digest, roles, log group and task security group.

- **Deploy** — [Select foundation references](#obtain-the-foundation-references), [publish the image](#publish-the-http-image), [configure the service](#configure-the-application) and [review the plan](#review-the-service-plan).
- **Verify** — Check the [running service](#verify-the-running-service) and [shared cluster inventory](#verify-the-shared-cluster).
- **Retire** — [Drain and remove the service](#retire-the-service), then [verify removal](#verify-service-removal).

## Ownership and prerequisites

**Restore every workload you intend to keep before each application plan.** Omitting a deployed job, schedule or service can delete it. The [application backend](backend.tf) uses `applications/synthetic.tfstate`. The [foundation](../../../environments/dev/backend.tf) uses `foundation.tfstate` in the same bucket. They lock independently. Leave the foundation's `ecs_services` inventory unchanged.

| Operator | Responsibility |
| --- | --- |
| Foundation | Provide the selected cluster, network, repository and logging references. Keep the shared resources available through application retirement. |
| Publisher | Publish the reviewed image and retain its immutable tag, source commit and ECR digest. |
| Application | Manage service resources, verify runtime behavior and remove the service. The deployer needs application state access, ECS, IAM, logging and networking permissions. |

Scope `iam:PassRole` to the two service roles for `ecs-tasks.amazonaws.com`. Check [logging key access](../../../modules/ecs_workload_iam/README.md#encrypted-cloudwatch-logs), including `kms:DescribeKey`. The deployer must also create and revoke [one ingress rule on the shared endpoint group](service_network/README.md). Review that authority and the exact rule changes carefully.

Use a dedicated Bash shell from the repository root, Terraform `1.17.3`, AWS CLI v2, Git and `jq`. Publication also needs Docker and `docker-credential-ecr-login`. Obtain approval for live operations, [verify the caller](../../../docs/validation-checklist.md#select-one-account) whenever roles change and keep credentials, plans and state private.

## Obtain the foundation references

Follow [dev foundation setup](README.md#prepare-the-dev-foundation). The [inventory](../../../environments/dev/container-workloads.auto.tfvars.json) already registers `synthetic`. Leave `test` unreleased unless deploying it separately. Check for conflicting service, role and log group names.

The foundation operator selects the `synthetic` entry from [`ecs_service_foundations`](../../../environments/dev/outputs.tf).

```bash
set -euo pipefail
umask 077
export AWS_PAGER="" TF_WORKSPACE=default
app=applications/synthetic/dev
: "${DEV_ACCOUNT_ID:?Set the independently verified dev account ID}"

service_foundation=$(
  terraform -chdir=environments/dev output -json ecs_service_foundations |
    jq -ec --arg account "$DEV_ACCOUNT_ID" '
      .synthetic | select(.environment == "dev" and .account_id == $account)
    '
)
```

Transfer only `service_foundation` through a trusted channel. The application operator needs no foundation state access. In a separate shell, repeat the shell settings above, set `app` and the independently verified `DEV_ACCOUNT_ID`, then use the received JSON.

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

Compare the cluster, VPC, subnets, endpoint group, S3 prefix list, repository, logging and GuardDuty settings with the approved deployment. Refresh references after foundation changes. Job and service inputs must agree on shared values, including private subnet order.

## Publish the HTTP image

Use an authorized dev publisher and a clean checkout of the reviewed [HTTP image](../../../tests/fixtures/deployment/minimal-http-app/Dockerfile). The [local publisher](../../../scripts/deployment/README.md#publish-locally) uses `http-<commit>` here so the jobs can keep `sha-<commit>` in the same immutable repository. If the tag exists, verify the original publication and digest before reuse.

<details>
<summary>Publish and verify the HTTP image</summary>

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

</details>

Pass the reviewed digest to the deployer as `http_digest`. The application consumes it directly without a foundation release PR.

## Configure the application

Switch to the application deployer. [Initialize the backend](README.md#initialize-the-application-backend) with the verified dev bucket and full state key ARN. Check variable files and command-line arguments for conflicting inputs.

**Service only.** Clear job inputs only after confirming there are no jobs or schedules to retain.

```bash
unset TF_VAR_foundation TF_VAR_foundations
unset TF_VAR_image_digest TF_VAR_database_secret_arn
export TF_VAR_job_schedules='{}'
```

**Keeping jobs.** Skip the block above. Restore the [selected jobs](README.md#pass-only-the-selected-foundation-references), their shared `image_digest`, any required credential ARN and the [entire schedule map](README.md#choose-schedules-for-deployed-jobs), including disabled entries.

**Both paths.** Set the independent `service` input. The example starts one task. For an existing deployment, restore its approved digest and count. Setting a drained service to one restarts it.

```bash
TF_VAR_service=$(jq -cn --argjson foundation "$service_foundation" \
  --arg digest "$http_digest" '
    {foundation: $foundation, image_digest: $digest, desired_count: 1}
  ')
export TF_VAR_service
```

## Review the service plan

Create a [saved application plan](README.md#deploy-the-application) and stop for review. Adding this service to empty state or unchanged jobs should add **12 resources**.

| Addition | Review |
| --- | --- |
| 3 IAM resources | Execution and task roles, plus the execution policy for scoped ECR pulls, optional GuardDuty image access and encrypted logs. No application policies or database credentials. |
| 3 [network rules](service_network/README.md) | TCP 443 to the interface endpoints and S3 prefix list, plus reciprocal endpoint ingress. No task ingress, database or general internet access. |
| 4 runtime resources | Task security group, encrypted log group, task definition and fixed-count ECS service. Check the approved digest, Linux `X86_64`, 256 CPU units, 512 MiB, Fargate `1.4.0` and deployment rollback. No load balancer or autoscaling. |
| 2 Terraform dependencies | Execution policy and security rule readiness before service creation |

From empty state, both jobs plus the service add 22 resources, or 32 with both schedules. Stop on unexpected replacements, deletions or changes to retained workloads. After approval, [apply the saved plan and verify state encryption](README.md#deploy-the-application).

## Verify the running service

Read [`ecs_service_runtime`](outputs.tf) with the approved inputs, `http_digest` and foundation references in the same shell. Keep this metadata through retirement. An observer can use a trusted copy without state access.

```bash
account=$(aws sts get-caller-identity --region "$region" --query Account --output text)
[[ "$account" == "$DEV_ACCOUNT_ID" ]] || exit 1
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
```

At zero capacity, go to [drain verification](#scale-down). For the default single task, run the following three checks in order. At higher capacity, inspect every task against the approved revision and count.

### Check deployment convergence

Require one completed primary deployment, the intended revision, matching desired and running counts, zero pending tasks, private subnets and only the service security group. A stable service can be running an older revision after rollback.

<details>
<summary>Check the live service, deployment and network configuration</summary>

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

</details>

On timeout or revision mismatch, check service events, stopped tasks, image access, endpoint rules and health. The [circuit breaker](https://docs.aws.amazon.com/AmazonECS/latest/developerguide/deployment-circuit-breaker.html) needs a completed deployment to roll back to.

### Check the task definition and container

<details>
<summary>Inspect the task definition and select the single running task for the remaining checks</summary>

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

</details>

| Check | Expected result |
| --- | --- |
| Image | Registered `repository@digest` matches the approved image. Compare the running `imageDigest` with the selected `linux/amd64` manifest when publishing an [image index](https://docs.aws.amazon.com/AmazonECR/latest/userguide/docker-push-multi-architecture-image.html). |
| [IAM](../../../modules/ecs_workload_iam/main.tf) | Match the role ARNs for `<name_prefix>-synthetic-http-ecs-execution` and `<name_prefix>-synthetic-http-ecs-task`. Verify ECS task trust, the execution policy and absence of unexpected grants. |
| [Container](main.tf) | `synthetic-http` is `RUNNING` and `HEALTHY`. The `CMD` check runs `busybox wget -q -O /dev/null http://127.0.0.1:8080/health` every 30 seconds with a three-second timeout, three retries and a five-second start period. |
| [GuardDuty enabled](../../../docs/ecs-runtime-design.md#deployment-profile-policy) | Confirm the agent repository grant and one running `aws-gd-agent` or `aws-guardduty-agent-…` container. Verify [cluster coverage](https://docs.aws.amazon.com/cli/latest/reference/guardduty/list-coverage.html) is `AUTO_MANAGED` and `HEALTHY` with no unresolved issues. |
| GuardDuty disabled | The handoff's `guardduty_agent_ecr_repository_arn` is null and the agent repository grant is absent. No agent is required. Coverage may be absent or `DISABLED`. |

### Check private networking and logging

<details>
<summary>Inspect the three security group rules, log group and task stream</summary>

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

</details>

Record the [three rule IDs and peers](service_network/README.md#rules-to-expect-in-the-application-plan), including the S3 prefix list. Verify the log group's key, retention and exact task stream. A quiet stream can be normal. The loopback probe establishes HTTP liveness inside the container only. Retain the revision, digest, service and task ARNs, health and logging evidence.

## Verify the shared cluster

Give the approved service ARN to the foundation operator. With the initialized dev foundation backend and `synthetic-http` as the only application service, run the [inventory check](../../../docs/validation-checklist.md#shared-cluster-inventory).

```bash
application_arns=$(jq -cn --arg arn "$http_arn" '[$arn]')
EXPECTED_ACCOUNT_ID="$DEV_ACCOUNT_ID" \
EXPECTED_APPLICATION_ECS_SERVICE_ARNS_JSON="$application_arns" \
  ./scripts/validation/validate-ecs-runtime.sh dev
```

Include every other independently approved application service ARN if present. Exclude foundation services and standalone jobs. Never derive expected membership from live discovery. For GitHub evidence, set the array only in `dev-plan`. Keep drained services listed until removal is confirmed.

The check establishes cluster membership. The application operator verifies revision, permissions, health, instrumentation and logs.

## Retire the service

Use separate approvals for drainage and removal. Restore deployed inputs, including retained jobs and schedules. Save the [runtime metadata](#verify-the-running-service), task ARNs and required logs before removal. The service output and log group will disappear.

### Scale down

If already at zero, keep the recorded task list and go to the live checks. Otherwise capture the current tasks and change only the service count.

```bash
draining_tasks=$(aws ecs list-tasks --region "$region" --cluster "$cluster" \
  --service-name "$http_name" --desired-status RUNNING --output json |
  jq -ec '.taskArns | select(type == "array")')
jq . <<<"$draining_tasks"

next=$(jq -ec 'select(type == "object") | .desired_count = 0' \
  <<<"${TF_VAR_service:?Restore the deployed service input}")
export TF_VAR_service="$next"
```

Save `draining_tasks` with the retirement evidence. Review a [fresh plan](README.md#deploy-the-application) for an in-place count change and output update only. Stop on deletions or a new task definition. Apply the exact approved plan.

**Verify drainage before removal.** The original service and revision must remain active with zero desired, running and pending tasks.

<details>
<summary>Check the service at zero capacity and list tasks still desired to run</summary>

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

</details>

[ListTasks](https://docs.aws.amazon.com/cli/latest/reference/ecs/list-tasks.html) filters by desired status. Check for replacements or tasks still stopping. Restore `draining_tasks` if resuming and include all task ARNs involved in this drain.

```bash
aws ecs list-tasks --region "$region" --cluster "$cluster" \
  --service-name "$http_name" --desired-status STOPPED --output json |
  jq '.taskArns'
```

Confirm every recorded task reached `STOPPED`. Skip the loop only if no task ever launched.

<details>
<summary>Wait for actual task stops and verify service ownership</summary>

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

</details>

Resolve missing evidence or incomplete shutdown before removal. Keep the ARN in [cluster validation](#verify-the-shared-cluster). To resume, restore the approved positive count, review a new plan and repeat runtime verification.

### Remove the service and retain jobs

Keep at least one job selected, restore the full job and schedule inputs and remove any `service` assignment from variable files and command-line arguments.

```bash
unset TF_VAR_service
```

Review a [normal application plan](README.md#deploy-the-application). Expect 12 service-related deletions and removal of `ecs_service_runtime`. Require no changes to job definitions, schedules, queues or permissions. After approved Apply, compare `ecs_job_launches` and `ecs_job_schedules` with the prior outputs.

### Remove the final workload

If only the service remains, keep its full input at `desired_count = 0` and follow [complete application removal](README.md#remove-the-complete-application). The root requires at least one workload selection. If also retiring jobs, [disable schedules and drain jobs](README.md#disable-schedules-and-drain-tasks) first.

## Verify service removal

Use the saved service ARN. A [deleting service](https://docs.aws.amazon.com/AmazonECS/latest/APIReference/API_DeleteService.html) can disappear from `ListServices` while still `DRAINING`.

```bash
aws ecs describe-services --region "$region" --cluster "$cluster" \
  --services "$http_arn" --output json |
  jq '{failures, services: [.services[] |
    {serviceArn, status, desiredCount, runningCount, pendingCount}]}'

terraform -chdir="$app" state list
```

- Require `INACTIVE` or, after ECS purges the service, [confirmed absence](https://docs.aws.amazon.com/AmazonECS/latest/developerguide/api_failures_messages.html) in the verified account, Region and cluster. Stop on `DRAINING`, access errors or uncertain identity.
- Verify removal of service resources from application state, both roles, the log group, task security group and all three network rules. Confirm the former task revision is inactive or deleted.
- Check that the shared endpoint group and its other rules, the foundation, retained jobs and schedules remain intact. Complete application removal should leave an empty state list.

Only then remove the retired ARN from the approved inventory and `dev-plan`. Preserve other application ARNs. If none remain, the foundation operator can verify the remaining cluster explicitly.

```bash
EXPECTED_ACCOUNT_ID="$DEV_ACCOUNT_ID" \
EXPECTED_APPLICATION_ECS_SERVICE_ARNS_JSON='[]' \
  ./scripts/validation/validate-ecs-runtime.sh dev
```

## Retain or remove the image

Application removal leaves images in the foundation repository. Check consumers and recovery needs before separately approving deletion of the exact HTTP tag and digest. Preserve job images. [Retire the dev foundation](README.md#retire-the-dev-foundation-separately) only after verifying all dependent workloads are gone.
