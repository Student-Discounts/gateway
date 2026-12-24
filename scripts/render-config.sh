#!/usr/bin/env bash
set -euo pipefail

usage() {
  printf 'Usage: %s --target compose|kubernetes --profile dev|prod [--otlp-endpoint URL] [--origin ORIGIN] --output FILE\n' "${0##*/}"
}

fail() { printf '%s\n' "$*" >&2; exit 1; }

target= profile= origin= endpoint= output=
while (($#)); do
  case $1 in
    -h|--help) usage; exit 0 ;;
    --target|--profile|--otlp-endpoint|--origin|--output)
      (($# >= 2)) || fail "Missing value for $1"
      case $1 in
        --target) target=$2 ;;
        --profile) profile=$2 ;;
        --otlp-endpoint) endpoint=$2 ;;
        --origin) origin=$2 ;;
        --output) output=$2 ;;
      esac
      shift 2 ;;
    *) usage >&2; fail "Unknown option: $1" ;;
  esac
done

[[ $target == compose || $target == kubernetes ]] || fail 'Specify --target compose or kubernetes'
[[ $profile == dev || $profile == prod ]] || fail 'Specify --profile dev or prod'
[[ -n $output ]] || fail 'Specify --output FILE'
if [[ $profile == prod ]]; then
  [[ $origin == https://* ]] || fail 'Production requires an explicit HTTPS --origin'
  [[ -n $endpoint ]] || fail 'Production requires --otlp-endpoint URL'
  rate=0.1
else
  origin=${origin:-http://localhost:5173}
  rate=1
fi
origin_pattern='^https?://([A-Za-z0-9.-]+|\[[0-9A-Fa-f:]+\])(:[0-9]+)?$'
endpoint_pattern='^https?://([A-Za-z0-9.-]+|\[[0-9A-Fa-f:]+\])(:[0-9]+)?(/[^?#[:space:]]*)?$'
[[ $origin =~ $origin_pattern ]] || fail 'Origin must be an HTTP(S) origin without a path'
[[ -z $endpoint || $endpoint =~ $endpoint_pattern ]] || fail 'OTLP endpoint must be an HTTP(S) URL without credentials, query, or fragment'
while [[ $endpoint == */ ]]; do endpoint=${endpoint%/}; done

[[ $(yq --version 2>/dev/null) == *' version v4.'* ]] || fail 'Mike Farah yq v4 is required'
source_config=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)/kong.yml
[[ ! $output -ef $source_config ]] || fail 'Output cannot replace the source kong.yml'

# Verify the inventory before rewriting: a renamed, duplicated or already rewritten upstream is an error.
upstreams='antifraud,auth,catalog,media,moderation,search,submission'
if [[ $target == kubernetes ]]; then
  yq -e "(([.services[].name] | sort | join(\",\")) == \"$upstreams\") and
    (([.services[] | select(.url | test(\"^http://host[.]docker[.]internal:[0-9]+$\"))] | length) == 7)" \
    "$source_config" >/dev/null || fail 'Expected exactly the seven host.docker.internal application upstreams'
fi

export SD_KONG_ORIGIN="$origin" SD_KONG_OTLP="$endpoint" SD_KONG_SAMPLE_RATE="$rate" SD_KONG_PROFILE="$profile"
render='explode(.) | (.plugins[] | select(.name == "cors") | .config.origins) = [strenv(SD_KONG_ORIGIN)]'
if [[ $target == kubernetes ]]; then
  render+=' | .services[] |= (.url = ("http://" + .name + ":" + (.url | split(":") | .[-1])))'
fi
if [[ $profile == prod ]]; then
  rate_limits='.services[] | select(.name == "auth") | .routes[] |
    select((.name == "auth-login") or (.name == "auth-register")) | .plugins[] |
    select((.name == "rate-limiting") and (.config.policy == "local"))'
  yq -e "explode(.) | ([$rate_limits] | length) == 2" "$source_config" >/dev/null || fail 'Expected two local auth rate limiters'
  render+=" | ($rate_limits | .config) |= "'(.policy = "redis" | .sync_rate = -1 | .fault_tolerant = false |
    .redis = {"host": "sd-rate-limit", "port": 6379, "password": "{vault://env/sd-rate-limit-password}"})'
fi
if [[ -n $endpoint ]]; then
  render+=' | (.plugins[] | select(.name == "cors") | .config.exposed_headers) += ["X-Trace-ID"] |
    .plugins += [
      {"name": "prometheus", "config": {"status_code_metrics": true, "latency_metrics": true, "per_consumer": false}},
      {"name": "opentelemetry", "config": {
        "traces_endpoint": (strenv(SD_KONG_OTLP) + "/v1/traces"),
        "logs_endpoint": (strenv(SD_KONG_OTLP) + "/v1/logs"),
        "resource_attributes": {"service.name": "gateway", "deployment.environment.name": strenv(SD_KONG_PROFILE)},
        "sampling_rate": env(SD_KONG_SAMPLE_RATE), "http_response_header_for_traceid": "X-Trace-ID",
        "propagation": {"extract": [], "clear": ["traceparent", "tracestate", "baggage", "b3", "x-b3-traceid", "x-b3-spanid",
          "x-b3-parentspanid", "x-b3-sampled", "x-b3-flags"], "inject": ["w3c"], "default_format": "w3c"},
        "queue": {"max_entries": 1024, "max_batch_size": 128, "max_retry_time": 5},
        "connect_timeout": 1000, "read_timeout": 1000, "send_timeout": 1000
      }}
    ]'
fi

tmp=$(mktemp "${output}.XXXXXX")
trap 'rm -f -- "$tmp"' EXIT
yq "$render" "$source_config" > "$tmp"
chmod 644 "$tmp"
mv -f -- "$tmp" "$output"
