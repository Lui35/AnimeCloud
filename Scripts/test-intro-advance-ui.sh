#!/usr/bin/env bash
# Usage: INTRO_FIXTURE_PYTHON=/path/to/venv/bin/python Scripts/test-intro-advance-ui.sh SIMULATOR_UDID
set -euo pipefail

cd "$(dirname "$0")/.."
simulator_id=${1:?Provide the UDID of an existing iPhone simulator}
fixture_python=${INTRO_FIXTURE_PYTHON:-python3}
test_root=$(mktemp -d "${TMPDIR:-/tmp}/animecloud-intro-ui.XXXXXX")
fixture_pid=''
cleanup() {
    if [[ -n "$fixture_pid" ]]; then
        kill -INT "$fixture_pid" 2>/dev/null || true
        wait "$fixture_pid" 2>/dev/null || true
    fi
    rm -rf -- "$test_root"
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

# Generate a throwaway UI test target and app ID so the simulator's regular app data stays separate.
git ls-files -z -- AnimeCloud AnimeCloudTests ThirdParty Companion project.yml | tar --null -T - -cf - | tar -xf - -C "$test_root"
cp Scripts/IntroAdvanceUI/IntroAdvanceFixture.swift "$test_root/AnimeCloud/"
mkdir "$test_root/IntroAdvanceUITests"
cp Scripts/IntroAdvanceUI/IntroAdvanceUITests.swift "$test_root/IntroAdvanceUITests/"
"$fixture_python" - "$test_root" <<'PY'
from pathlib import Path
import sys

root = Path(sys.argv[1])
spec = root / "project.yml"
text = spec.read_text()
text = text.replace("PRODUCT_BUNDLE_IDENTIFIER: com.animecloud.reborn\n",
                    "PRODUCT_BUNDLE_IDENTIFIER: com.animecloud.introadvance.fixture\n")
text = text.replace("        - AnimeCloudTests\n", "        - AnimeCloudTests\n        - IntroAdvanceUITests\n")
spec.write_text(text + """
  IntroAdvanceUITests:
    type: bundle.ui-testing
    platform: iOS
    sources:
      - path: IntroAdvanceUITests
    dependencies:
      - target: AnimeCloud
    settings:
      base:
        PRODUCT_BUNDLE_IDENTIFIER: com.animecloud.introadvance.uitests
        GENERATE_INFOPLIST_FILE: YES
""")
app = root / "AnimeCloud/AnimeCloudApp.swift"
source = app.read_text()
entry = "        WindowGroup {"
assert source.count(entry) == 1
app.write_text(source.replace(entry, """        WindowGroup {
            if ProcessInfo.processInfo.arguments.contains("--intro-advance-fixture") {
                IntroAdvanceFixture()
            } else {
                productionRoot
            }
        }
    }

    private var productionRoot: some View {
        Group {"""))
PY

cd "$test_root"
xcodegen generate
# A signal handler lets the background fixture remove its disposable cache.
"$fixture_python" -c 'import runpy, signal, sys; sys.path.insert(0, "Companion"); signal.signal(signal.SIGINT, signal.default_int_handler); runpy.run_path("Companion/integration_fixture.py", run_name="__main__")' --intro-ui > "$test_root/fixture.log" 2>&1 &
fixture_pid=$!
for ((attempt=0; attempt<30; attempt++)); do
    if rg -q 'Local simulator fixture ready' "$test_root/fixture.log"; then break; fi
    if ! kill -0 "$fixture_pid" 2>/dev/null; then cat "$test_root/fixture.log"; exit 1; fi
    sleep 1
done
if ! rg -q 'Local simulator fixture ready' "$test_root/fixture.log"; then cat "$test_root/fixture.log"; exit 1; fi
xcodebuild test -project AnimeCloud.xcodeproj -scheme AnimeCloud \
    -destination "platform=iOS Simulator,id=$simulator_id" -parallel-testing-enabled NO \
    -derivedDataPath "${INTRO_UI_DERIVED_DATA:-$test_root/DerivedData}" \
    COMPILER_INDEX_STORE_ENABLE=NO -only-testing:IntroAdvanceUITests
