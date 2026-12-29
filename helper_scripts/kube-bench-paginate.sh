#!/bin/sh

# Apply a jq filter to API lists in pages of 50 objects. Count matching
# results, or print filtered values without collecting full resource lists.
set -eu

if [ "$#" -lt 3 ]; then
  echo "Usage: kube-bench-paginate.sh count|values FILTER RESOURCE..." >&2
  exit 1
fi

mode=$1
filter=$2
shift 2
case "$mode" in
  count|values) ;;
  *) echo "Expected count or values" >&2; exit 1 ;;
esac

resolve_resource() (
  resource=${1%%\?*}
  query=${1#"$resource"}
  qualified=$(printf '%s\n' "$catalog" | jq -Rrs --arg resource "$resource" '
    split("\n") | map(select(length > 0))
    | if index($resource) != null then $resource
      else map(select(startswith($resource + ".")))
        | if length == 1 then .[0]
          else error("Unknown or ambiguous resource: " + $resource)
          end
      end')
  case "$qualified" in
    *.*)
      resource=${qualified%%.*}
      group=${qualified#*.}
      discovery=$(kubectl get --raw "/apis/$group")
      versions=$(printf '%s' "$discovery" | jq -r '
        .preferredVersion.groupVersion as $preferred
        | $preferred, (.versions[].groupVersion | select(. != $preferred))')
      for version in $versions; do
        discovery=$(kubectl get --raw "/apis/$version")
        available=$(printf '%s' "$discovery" | jq -r --arg resource "$resource" '
          any(.resources[]; .name == $resource and (.verbs | index("list") != null))')
        if [ "$available" = "true" ]; then
          printf '/apis/%s%s/%s%s\n' "$version" "$namespace" "$resource" "$query"
          exit 0
        fi
      done
      echo "No served list endpoint for $qualified" >&2
      exit 1
      ;;
    *) printf '/api/v1%s/%s%s\n' "$namespace" "$qualified" "$query" ;;
  esac
)

# Resolve the same namespaced resource category used by kubectl get all.
namespace=""
catalog=""
if [ "$*" = "all" ] || [ "$*" = "all/default" ]; then
  if [ "$*" = "all/default" ]; then
    namespace="/namespaces/default"
  fi
  catalog=$(kubectl api-resources --categories=all --namespaced=true --verbs=list -o name)
  set -- $catalog
fi

total=0
for resource do
  case "$resource" in
    /*) endpoint=$resource ;;
    *)
      if [ -z "$catalog" ]; then
        catalog=$(kubectl api-resources --verbs=list -o name)
      fi
      endpoint=$(resolve_resource "$resource")
      ;;
  esac
  token=""
  case "$endpoint" in
    *\?*) separator='&' ;;
    *) separator='?' ;;
  esac
  while :; do
    page=$(kubectl get --raw "${endpoint}${separator}limit=50&continue=$token")
    # Typed API lists may omit kind on individual objects.
    normalize='if (.items | type) != "array" then error("Expected an API list") else . end
      | (.kind | sub("List$"; "")) as $kind
      | .items |= map(.kind //= $kind)'
    if [ "$mode" = "count" ]; then
      count=$(printf '%s' "$page" | jq -r "$normalize | [$filter] | length")
      total=$((total + count))
    else
      printf '%s' "$page" | jq -r "$normalize | $filter"
    fi
    token=$(printf '%s' "$page" | jq -r '(.metadata.continue // "") | @uri')
    [ -n "$token" ] || break
  done
done

if [ "$mode" = "count" ]; then
  echo "$total"
fi
