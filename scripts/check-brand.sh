#!/bin/zsh
# Checks that the app's name is the same everywhere it's defined and spelled out nowhere else, so renaming the app
# stays a matter of the places Core/Sources/AppCore/Brand.swift lists. Docs (*.md), the website (site/) and the App
# Store pictures (appstore/) may use the name freely.
set -euo pipefail
cd "${0:A:h}/.."
source scripts/brand.sh

team=$(sed -n 's/^ *DEVELOPMENT_TEAM: *//p' project.yml)
relay_host=$(sed -n 's#.*static let relay = URL(string: "https://\([^"]*\)").*#\1#p' Core/Sources/AppCore/Brand.swift)
if [[ -z $APP_NAME || -z $APP_ID || -z $BUNDLE_PREFIX || -z $team || -z $relay_host ]]; then
  echo "Missing brand, bundle prefix, development team or relay host" >&2
  exit 1
fi

problems=()
needs() { grep -qF -- "$2" "$1" || problems+=("$1 should contain: $2") }
needs project.yml "name: $APP_NAME"
for suffix in "" .mac .widgets; do
  grep -qxF "        PRODUCT_BUNDLE_IDENTIFIER: $BUNDLE_PREFIX.\$(APP_ID)$suffix" project.yml ||
    problems+=("Missing bundle ID for $BUNDLE_ID$suffix")
done
needs project.yml 'CFBundleURLSchemes: [$(PRODUCT_BUNDLE_IDENTIFIER)]'
needs Core/Sources/AppCore/Brand.swift "static let name = \"$APP_NAME\""
needs Core/Sources/AppCore/Brand.swift "static let id = \"$APP_ID\""
needs Core/Sources/AppCore/Brand.swift "static let bundleID = \"$BUNDLE_PREFIX.\(id)\""
needs Core/Sources/AppCore/Brand.swift "static let urlScheme = bundleID"
needs linux/brand.go "appName      = \"$APP_NAME\""
needs linux/brand.go "appID        = \"$APP_ID\""
needs linux/brand.go "defaultRelay = \"https://$relay_host\""
needs linux/brand.go "urlScheme    = \"$BUNDLE_PREFIX.\" + appID"
needs relay/src/index.ts "const APP_NAME = \"$APP_NAME\";"
needs relay/wrangler.jsonc "\"name\": \"$APP_ID-relay\""
needs relay/wrangler.jsonc "\"pattern\": \"$relay_host\""
needs relay/wrangler.jsonc "\"APNS_TOPIC\": \"$BUNDLE_ID\""
needs iOS/Unlimited.storekit "\"_developerTeamID\" : \"$team\""
needs iOS/Unlimited.storekit "\"_applicationInternalID\" : \"$BUNDLE_ID\""
for duration in monthly yearly; do
  needs iOS/Unlimited.storekit "\"productID\" : \"$BUNDLE_ID.unlimited.$duration\""
done

definitions=(project.yml Core/Sources/AppCore/Brand.swift linux/brand.go relay/wrangler.jsonc iOS/Unlimited.storekit .gitignore)
# 仅在仓库自动化和部署入口允许固定的仓库名，其他源文件仍须引用品牌定义。
stray=$(git grep --untracked -In -i -e "$APP_ID" -- . ':!*.md' ':!site' ':!appstore' ${definitions/#/:!} |
  grep -v '^relay/src/index.ts:[0-9]*:const APP_NAME = ' |
  grep -Ev "^(\.github/[^:]+|scripts/(deploy-relay|selfhost[^:]*|relay-admin)|Makefile):[0-9]+:.*(01101sam|dinkelburg)/$APP_ID([^[:alnum:]_-]|$)" || true)
if (( ${#problems} )) || [[ -n $stray ]]; then
  for problem in $problems; do echo "$problem" >&2; done
  [[ -z $stray ]] || echo "Use the name from Brand.swift, brand.go or project.yml instead of spelling it out:\n$stray" >&2
  exit 1
fi
echo "$APP_NAME ($APP_ID) is defined consistently"
