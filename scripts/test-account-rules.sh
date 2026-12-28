#!/bin/bash
set -euo pipefail
TASK_ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$TASK_ROOT"
mkdir -p build/tests
/usr/bin/swiftc Sources/Core/Models.swift Sources/Networking/ProtocolJSON.swift Sources/Account/AccountRules.swift Tests/AccountRulesSelfTest.swift -o build/tests/account-rules
build/tests/account-rules
/usr/bin/swiftc Sources/Core/Models.swift Sources/Networking/ProtocolJSON.swift Sources/Account/AccountRules.swift Tests/AccountMetadataSelfTest.swift -o build/tests/account-metadata
build/tests/account-metadata
/usr/bin/swiftc Sources/Core/Models.swift Sources/Core/HGCrypto.swift \
    Sources/Networking/ProtocolJSON.swift Sources/Networking/ProtocolSigner.swift \
    Sources/Account/AccountRules.swift Sources/Account/AccountDeviceIdentity.swift \
    Sources/Account/InternationalSMS.swift Sources/Account/WebLogin.swift \
    Tests/WebLoginSelfTest.swift -o build/tests/web-login -lz -framework JavaScriptCore
build/tests/web-login
/usr/bin/swiftc Sources/Core/Models.swift Sources/Networking/ProtocolJSON.swift Sources/Account/AccountRules.swift \
    Sources/Account/FavoriteFolders.swift Sources/Account/FavoriteFolderCache.swift \
    Tests/FavoriteFolderCacheChecks.swift Tests/FavoriteFoldersSelfTest.swift -o build/tests/favorite-folders
build/tests/favorite-folders
/usr/bin/swiftc Sources/Core/Models.swift Sources/Networking/ProtocolJSON.swift Sources/Account/AccountFollowing.swift \
    Tests/AccountFollowingSelfTest.swift -o build/tests/account-following
build/tests/account-following
