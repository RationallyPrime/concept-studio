"""Offline publish preparation checks. Run on macOS after resolving the Sparkle artifact."""

import os
import plistlib
import shutil
import subprocess
import tempfile
import unittest
from pathlib import Path
from xml.etree import ElementTree

REPO = Path(__file__).resolve().parents[2]
TOOLS = Path(
    os.environ.get("SPARKLE_TEST_TOOLS", REPO / "app/.build/artifacts/sparkle/Sparkle/bin")
)
FEED = "https://github.com/RationallyPrime/concept-studio/releases/latest/download/appcast.xml"
SPARKLE = "{http://www.andymatuschak.org/xml-namespaces/sparkle}"


def executable(path, script):
    path.parent.mkdir(parents=True, exist_ok=True)
    path.write_text("#!/bin/sh\n" + script + "\n")
    path.chmod(0o755)


class ReleasePreparation(unittest.TestCase):
    def setUp(self):
        temp = tempfile.TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        self.root = Path(temp.name)
        self.script = self.root / "scripts/publish-release.sh"
        self.script.parent.mkdir()
        shutil.copy2(REPO / "scripts/publish-release.sh", self.script)
        self.app = self.root / "ConceptStudio.app"
        self.plist = self.app / "Contents/Info.plist"
        self.plist.parent.mkdir(parents=True)
        self.info = {
            "CFBundleVersion": "120",
            "CFBundleShortVersionString": "0.9",
            "CFBundleIdentifier": "is.conceptstudio.app",
            "CFBundlePackageType": "APPL",
            "CFBundleExecutable": "ConceptStudio",
            "SUFeedURL": FEED,
        }
        executable(self.app / "Contents/MacOS/ConceptStudio", "exit 0")
        self.notes = self.root / "notes.html"
        self.notes.write_text("<!DOCTYPE html><html><body>Fixed export.</body></html>")
        self.output = self.root / "prepared release"
        mocks = self.root / "mock-bin"
        # Only Apple's identity and notarisation checks need stand-ins in a private fixture.
        executable(mocks / "codesign", "exit 0")
        executable(
            mocks / "xcrun",
            '[ "$1 $2" = "stapler validate" ] && exit "${TICKET_STATUS:-0}"; exit 99',
        )
        executable(mocks / "gh", 'touch "$NETWORK_ATTEMPT"; exit 99')
        self.env = {
            **os.environ,
            "PATH": str(mocks) + ":" + os.environ["PATH"],
            "NETWORK_ATTEMPT": str(self.root / "attempted-upload"),
            "CFFIXED_USER_HOME": str(self.root),
        }
        self.key = self.root / "temporary-seed"
        # Give Sparkle an ephemeral seed file on every invocation. Its default Keychain
        # path is never used, even by the negative tests.
        self.generator = self.root / "app/.build/artifacts/sparkle/Sparkle/bin/generate_appcast"
        executable(self.generator, 'exec "$TEST_GENERATOR" --ed-key-file "$TEST_KEY_FILE" "$@"')
        self.env.update(TEST_GENERATOR=str(TOOLS / "generate_appcast"), TEST_KEY_FILE=str(self.key))

    def prepare(self):
        self.plist.write_bytes(plistlib.dumps(self.info))
        result = subprocess.run(
            [self.script, "prepare", self.app, self.notes, "v0.9-b120", self.output],
            env=self.env,
            capture_output=True,
            text=True,
        )
        self.assertFalse(Path(self.env["NETWORK_ATTEMPT"]).exists())
        return result

    def make_test_key(self):
        if not (TOOLS / "generate_appcast").exists():
            self.skipTest(
                "Resolve the Sparkle SwiftPM artifact or set SPARKLE_TEST_TOOLS to its bin directory."
            )
        code = """
        import Foundation
        import CryptoKit
        let key = Curve25519.Signing.PrivateKey()
        try key.rawRepresentation.base64EncodedData().write(to: URL(fileURLWithPath: CommandLine.arguments[1]))
        print(key.publicKey.rawRepresentation.base64EncodedString())
        """
        public = subprocess.check_output(
            ["swift", "-module-cache-path", str(self.root / "modules"), "-e", code, str(self.key)],
            text=True,
        )
        self.info["SUPublicEDKey"] = public.strip()

    def test_unstapled_app_leaves_no_assets(self):
        self.env["TICKET_STATUS"] = "1"
        result = self.prepare()
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("stapled notarisation ticket", result.stderr)
        self.assertFalse(self.output.exists())

    def test_unsigned_enclosure_is_rejected_after_archiving(self):
        # Sparkle can successfully write an enclosure without a signature if the
        # private key differs from the app's valid public key.
        executable(
            self.generator,
            """
for stage in "$@"; do :; done
echo '<rss><channel><item><enclosure/></item></channel></rss>' > "$stage/appcast.xml"
""",
        )
        result = self.prepare()
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("no valid EdDSA signature", result.stderr)
        self.assertFalse(self.output.exists())

    def test_promotes_signed_assets_and_rejects_another_tag_before_upload(self):
        self.make_test_key()
        # Simulate only the feed writer, using Sparkle to sign the actual archive.
        self.env["TEST_SIGNER"] = str(TOOLS / "sign_update")
        executable(
            self.generator,
            """
set -eu
while [ "$1" != "--download-url-prefix" ]; do shift; done
prefix=$2
for stage in "$@"; do :; done
sig=$("$TEST_SIGNER" --ed-key-file "$TEST_KEY_FILE" "$stage/ConceptStudio.zip")
cat > "$stage/appcast.xml" <<XML
<rss xmlns:sparkle="http://www.andymatuschak.org/xml-namespaces/sparkle"><channel><item>
<sparkle:version>120</sparkle:version><description><![CDATA[$(cat "$stage/ConceptStudio.html")]]></description>
<enclosure url="${prefix}ConceptStudio.zip" $sig/>
</item></channel></rss>
XML
""",
        )
        (self.app / "Contents/file").write_bytes(b"fixture bundle contents")
        (self.app / "Contents/link").symlink_to("file")
        result = self.prepare()
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertEqual(
            {asset.name for asset in self.output.iterdir()},
            {"ConceptStudio.zip", "ConceptStudio.html", "appcast.xml"},
        )
        self.assertEqual((self.output / "ConceptStudio.html").read_bytes(), self.notes.read_bytes())
        archive = self.output / "ConceptStudio.zip"
        unpacked = self.root / "unpacked"
        subprocess.run(["ditto", "-x", "-k", archive, unpacked], check=True)
        link = unpacked / "ConceptStudio.app/Contents/link"
        self.assertTrue(link.is_symlink())
        self.assertEqual(link.read_bytes(), b"fixture bundle contents")
        mismatch = subprocess.run(
            [self.script, "upload", "wrong-release", self.output],
            capture_output=True,
            text=True,
            env=self.env,
        )
        self.assertNotEqual(mismatch.returncode, 0)
        self.assertIn("URL or size does not match", mismatch.stderr)
        self.assertFalse(Path(self.env["NETWORK_ATTEMPT"]).exists())
        self.assert_signature_covers_archive()

    def test_prepared_signature_notes_and_archive_contents(self):
        self.make_test_key()
        result = self.prepare()
        if result.returncode and "No supported items" in result.stdout:
            # Only skip when Launch Services cannot classify even a system app.
            probe = """
            import Foundation
            import UniformTypeIdentifiers
            let app = URL(fileURLWithPath: "/System/Applications/Notes.app")
            do { _ = try app.resourceValues(forKeys: [.contentTypeKey]) }
            catch {
                let cause = (error as NSError).userInfo[NSUnderlyingErrorKey] as? NSError
                if cause?.domain == NSOSStatusErrorDomain && cause?.code == -10813 { exit(77) }
                throw error
            }
            """
            availability = subprocess.run(
                ["swift", "-module-cache-path", str(self.root / "modules"), "-e", probe],
                env=self.env,
            )
            if availability.returncode == 77:
                self.skipTest(
                    "Launch Services cannot classify system app bundles in this sandbox (-10813)."
                )
            availability.check_returncode()
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        item = ElementTree.parse(self.output / "appcast.xml").find("./channel/item")
        self.assertEqual(item.findtext(SPARKLE + "version"), self.info["CFBundleVersion"])
        self.assertEqual(
            item.findtext(SPARKLE + "shortVersionString"), self.info["CFBundleShortVersionString"]
        )
        prefix = "https://github.com/RationallyPrime/concept-studio/releases/download/v0.9-b120/"
        archive = self.output / "ConceptStudio.zip"
        enclosure = item.find("enclosure")
        self.assertEqual(enclosure.get("url"), prefix + archive.name)
        self.assertEqual(int(enclosure.get("length")), archive.stat().st_size)
        self.assertIn("Fixed export.", item.findtext("description"))
        self.assertEqual((self.output / "ConceptStudio.html").read_bytes(), self.notes.read_bytes())
        self.assert_signature_covers_archive()

    def assert_signature_covers_archive(self):
        archive = self.output / "ConceptStudio.zip"
        enclosure = ElementTree.parse(self.output / "appcast.xml").find("./channel/item/enclosure")
        signature = enclosure.get(SPARKLE + "edSignature")
        verify = [TOOLS / "sign_update", "--verify", "--ed-key-file", self.key, archive, signature]
        subprocess.run(verify, check=True, capture_output=True)
        with archive.open("ab") as handle:
            handle.write(b"tamper")
        self.assertNotEqual(subprocess.run(verify, capture_output=True).returncode, 0)


if __name__ == "__main__":
    unittest.main()
