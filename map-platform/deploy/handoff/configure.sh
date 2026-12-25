#!/bin/bash
# Configure only the selected app's pre-deploy fields. Never enqueue a deployment.
set -euo pipefail
channel=$1
project=$2
action=$3
case "$channel" in
    production) manifest=/map-platform/deploy/compose.yaml ;;
    development) manifest=/map-platform/deploy/compose.development.yaml ;;
    *) exit 2 ;;
esac
[[ $project =~ ^[a-z0-9]{24}$ ]]
[[ $action == enable || $action == disable ]]
grep -Fxq "PROJECT=$project" "/etc/bicino-handoff/$channel"
if [[ $action == enable ]]; then
    systemctl is-active --quiet "bicino-handoff@$channel.path"
fi
command64=$(base64 -w0 "/opt/bicino-map-handoff/$channel/pre-deploy.sh")
docker exec coolify php artisan tinker --execute='
DB::transaction(function () {
    $a=App\Models\Application::where("uuid","'"$project"'")->lockForUpdate()->firstOrFail();
    if ($a->git_repository !== "seichris/open-bike-computer" || $a->git_branch !== "main" ||
        $a->docker_compose_location !== "'"$manifest"'") throw new Exception("Wrong deployment");
    if (App\Models\ApplicationDeploymentQueue::where("application_id",$a->id)
        ->whereIn("status",["queued","in_progress"])->exists()) throw new Exception("Deployment busy");
    $hook=trim(base64_decode("'"$command64"'"));
    $service="map-platform-api";
    if ((filled($a->pre_deployment_command) || filled($a->pre_deployment_command_container)) &&
        ($a->pre_deployment_command !== $hook || $a->pre_deployment_command_container !== $service))
        throw new Exception("Existing hook differs");
    $enable="'"$action"'" === "enable";
    $a->pre_deployment_command=$enable ? $hook : null;
    $a->pre_deployment_command_container=$enable ? $service : null;
    $a->saveOrFail();
    $a->refresh();
    if ($a->pre_deployment_command !== ($enable ? $hook : null) ||
        $a->pre_deployment_command_container !== ($enable ? $service : null))
        throw new Exception("Hook readback failed");
});
echo "hook verified";
' | grep -Fx 'hook verified'
