#!/bin/bash
# Exercise release signing with a disposable app, image and key.
set -euo pipefail
root=$(cd "$(dirname "$0")/.." && pwd)
testroot=$(mktemp -d)
trap 'rm -rf "$testroot"' EXIT
mkdir -p "$testroot"/{dist,host,target,app/Underlay.app/Contents/MacOS}
cp "$root/dist/appcast.sh" "$testroot/dist/"
cp "$root/host/Package.resolved" "$testroot/host/"
cp /usr/bin/true "$testroot/app/Underlay.app/Contents/MacOS/Underlay"
swift -e '
import CryptoKit
import Foundation
let key = Curve25519.Signing.PrivateKey()
try key.rawRepresentation.base64EncodedString().write(toFile: CommandLine.arguments[1], atomically: true, encoding: .utf8)
print(key.publicKey.rawRepresentation.base64EncodedString())
' "$testroot/key" > "$testroot/public"
export SPARKLE_PRIVATE_KEY="$(<"$testroot/key")"
export SPARKLE_PUBLIC_KEY="$(<"$testroot/public")"
export GITHUB_REPOSITORY=example/underlay _APP_VERSION=0.4.5
info="$testroot/app/Underlay.app/Contents/Info.plist"
plutil -create xml1 "$info"
for pair in 'CFBundleIdentifier=io.github.test.underlay' 'CFBundleName=Underlay' 'CFBundleExecutable=Underlay' \
    'CFBundlePackageType=APPL' 'CFBundleVersion=0.4.5' 'CFBundleShortVersionString=0.4.5' \
    "SUPublicEDKey=$SPARKLE_PUBLIC_KEY" 'SUFeedURL=https://example.com/appcast.xml'; do
    /usr/libexec/PlistBuddy -c "Add :${pair%%=*} string ${pair#*=}" "$info"
done
codesign -f -s - "$testroot/app/Underlay.app"
hdiutil create -quiet -volname TestUnderlay -srcfolder "$testroot/app" -fs HFS+ -format UDRO "$testroot/target/Underlay.dmg"
bash "$testroot/dist/appcast.sh"
test -s "$testroot/target/appcast.xml"
swift -e '
import CryptoKit
import Foundation
final class Enclosure: NSObject, XMLParserDelegate {
    var attributes: [String: String] = [:]
    var version = ""
    private var readingVersion = false
    func parser(_ parser: XMLParser, didStartElement name: String, namespaceURI: String?,
                qualifiedName: String?, attributes: [String: String]) {
        if name == "enclosure" { self.attributes = attributes }
        if name == "sparkle:version" { readingVersion = true }
    }
    func parser(_ parser: XMLParser, foundCharacters string: String) {
        if readingVersion { version += string }
    }
    func parser(_ parser: XMLParser, didEndElement name: String, namespaceURI: String?, qualifiedName: String?) {
        if name == "sparkle:version" { readingVersion = false }
    }
}
let parser = XMLParser(contentsOf: URL(fileURLWithPath: CommandLine.arguments[1]))!
let enclosure = Enclosure()
parser.delegate = enclosure
guard parser.parse(),
      enclosure.version == "0.4.5",
      enclosure.attributes["url"] == "https://github.com/example/underlay/releases/download/v0.4.5/Underlay.dmg",
      let rawKey = Data(base64Encoded: ProcessInfo.processInfo.environment["SPARKLE_PUBLIC_KEY"]!),
      let key = try? Curve25519.Signing.PublicKey(rawRepresentation: rawKey),
      let encodedSignature = enclosure.attributes["sparkle:edSignature"],
      let signature = Data(base64Encoded: encodedSignature),
      let archive = try? Data(contentsOf: URL(fileURLWithPath: CommandLine.arguments[2])),
      enclosure.attributes["length"] == String(archive.count),
      key.isValidSignature(signature, for: archive) else {
    fputs("Invalid appcast enclosure or signature\n", stderr)
    exit(1)
}
' "$testroot/target/appcast.xml" "$testroot/target/Underlay.dmg"
if SPARKLE_PUBLIC_KEY=invalid bash "$testroot/dist/appcast.sh"; then
    echo "mismatched signing key was accepted" >&2
    exit 1
fi
if _APP_VERSION=0.4.6 bash "$testroot/dist/appcast.sh"; then
    echo "mismatched DMG version was accepted" >&2
    exit 1
fi
cp "$root/dist/release.sh" "$testroot/dist/"
printf 'version = "0.4.5"\n' > "$testroot/Cargo.toml"
git() {
    case "$*" in
        'status --porcelain') ;;
        'rev-parse --short HEAD') echo 1234567 ;;
        *) echo "unexpected git command: $*" >&2; return 1 ;;
    esac
}
gh() {
    local found=0 notes_file=
    while [ "$#" -gt 0 ]; do
        if [ "$1" = --repo ]; then
            [ "$2" = "$GITHUB_REPOSITORY" ] || return 1
            found=1
            shift
        elif [ "$1" = --notes-file ]; then
            notes_file=$2
            shift
        fi
        shift
    done
    [ "$found" = 1 ] && [ -n "$notes_file" ] || return 1
    if [ "$UNDERLAY_ADHOC_RELEASE" = true ]; then
        grep -Fq '**Ad-hoc signed build.**' "$notes_file"
    else
        ! grep -Fq '**Ad-hoc signed build.**' "$notes_file"
    fi
}
export -f git gh
for repository in seg6/underlay example/underlay; do
    GITHUB_ACTIONS=true GITHUB_REPOSITORY="$repository" UNDERLAY_ADHOC_RELEASE=true \
        bash "$testroot/dist/release.sh" -d
done
GITHUB_ACTIONS=true GITHUB_REPOSITORY=example/underlay UNDERLAY_ADHOC_RELEASE=false \
    bash "$testroot/dist/release.sh" -d

(
    script=$(ruby -ryaml -e '
      workflow = YAML.load_file(ARGV[0])
      step = workflow.fetch("jobs").fetch("package").fetch("steps").find { |item| item["name"] == "Signing certificate" }
      puts step.fetch("run")
    ' "$root/.github/workflows/build.yml")
    export GITHUB_OUTPUT="$testroot/output" GITHUB_ENV="$testroot/env" RUNNER_TEMP="$testroot"
    : > "$GITHUB_OUTPUT"
    output=$(SIGN_P12= SIGN_P12_PASSWORD= bash -eo pipefail -c "$script")
    [[ $output == *'::warning::'* ]]
    grep -Fxq 'signed=false' "$GITHUB_OUTPUT"
    if SIGN_P12= SIGN_P12_PASSWORD=unexpected bash -eo pipefail -c "$script"; then
        echo "accepted a signing password without a certificate" >&2
        exit 1
    fi

    openssl() { echo test-password; }
    base64() { cat; }
    security() {
        case "$1" in
            import) [ "${FAIL_IMPORT:-false}" != true ] ;;
            find-identity) echo '  1) ABCDEF0123456789 "test identity"' ;;
        esac
    }
    export -f openssl base64 security
    : > "$GITHUB_OUTPUT"
    : > "$GITHUB_ENV"
    SIGN_P12=test SIGN_P12_PASSWORD=test bash -eo pipefail -c "$script"
    grep -Fxq 'signed=true' "$GITHUB_OUTPUT"
    grep -Fxq 'SIGN_IDENTITY=ABCDEF0123456789' "$GITHUB_ENV"
    : > "$GITHUB_OUTPUT"
    if SIGN_P12=test SIGN_P12_PASSWORD=test FAIL_IMPORT=true bash -eo pipefail -c "$script"; then
        echo "accepted a failed certificate import" >&2
        exit 1
    fi
    [ ! -s "$GITHUB_OUTPUT" ]
)
echo "Appcast generation and mismatch checks passed"
