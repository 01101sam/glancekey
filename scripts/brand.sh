# The app's name for the scripts, read from project.yml (Core/Sources/AppCore/Brand.swift explains renaming).
# Source it from the repository root.
APP_NAME=$(sed -n 's/^ *APP_NAME: *//p' project.yml)
APP_ID=$(sed -n 's/^ *APP_ID: *//p' project.yml)
BUNDLE_PREFIX=$(sed -n 's/^ *bundleIdPrefix: *//p' project.yml)
BUNDLE_ID=$BUNDLE_PREFIX.$APP_ID
WEBSITE=https://github.com/01101sam/$APP_ID
DOWNLOADS=$WEBSITE/releases/latest/download
# The release version of the apps and the Linux program.
VERSION=$(sed -n 's/^ *MARKETING_VERSION: *"\{0,1\}\([^"]*\)"\{0,1\} *$/\1/p' project.yml)
