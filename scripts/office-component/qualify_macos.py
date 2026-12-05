"""Release-only Developer ID signing and notarization of the assembled component."""
import json
from pathlib import Path
import subprocess
import tempfile

MACH = {bytes.fromhex(hexword) for hexword in (
    "feedface", "cefaedfe", "feedfacf", "cffaedfe", "cafebabe", "bebafeca", "cafebabf", "bfbafeca"
)}


def qualify(app, identity, profile):
    if not identity.startswith("Developer ID Application:"):
        raise ValueError("expected a Developer ID Application identity")
    sign = ["/usr/bin/codesign", "--force", "--options", "runtime", "--timestamp", "--sign", identity]
    native = []
    for p in sorted(app.rglob("*")):
        if p.is_file():
            with p.open("rb") as f:
                if f.read(4) in MACH:
                    native.append(p)
    for p in native:
        subprocess.run([*sign, str(p)], check=True)
    subprocess.run([*sign, str(app)], check=True)
    for p in [*native, app]:
        subprocess.run(["/usr/bin/codesign", "--verify", "--strict", str(p)], check=True)
    with tempfile.TemporaryDirectory() as tmp:
        submission = str(Path(tmp) / "OfficePython.zip")
        subprocess.run(["/usr/bin/ditto", "-c", "-k", "--keepParent", str(app), submission], check=True)
        result = subprocess.check_output(["xcrun", "notarytool", "submit", submission,
                                         "--keychain-profile", profile, "--wait", "--output-format", "json"])
        response = json.loads(result)
        if response.get("status") != "Accepted":
            raise RuntimeError(f"notarization {response.get('id')}: {response.get('status')}")
        print("Apple notarization accepted", response["id"])
    subprocess.run(["xcrun", "stapler", "staple", str(app)], check=True)
    subprocess.run(["xcrun", "stapler", "validate", str(app)], check=True)


def qualify_archive(source, output, identity, profile):
    from build import write_package
    from test_package import unpack, verify
    # Start with the exact artifact that passed the native CI smoke.
    verify(source)
    record = json.loads(source.read_text())
    if not record["target"].startswith("macos-") or record["notarized"]:
        raise ValueError("expected an unsigned macOS CI assembly")
    package = source.parent / record["url"].rsplit("/", 1)[1]
    output.mkdir(parents=True, exist_ok=True)
    with tempfile.TemporaryDirectory(dir=output) as tmp:
        stage = Path(tmp)
        unpack(package, stage)
        (stage / "inventory.json").unlink()
        qualify(stage / "OfficePython.app", identity, profile)
        with tempfile.TemporaryDirectory(dir=output) as checked:
            checked = Path(checked)
            write_package(stage, checked, record["version"], record["target"],
                          stage / record["executable"], True)
            verify(checked / source.name)
            (checked / package.name).replace(output / package.name)
            (checked / source.name).replace(output / source.name)



if __name__ == "__main__":
    import argparse
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("record", type=Path)
    parser.add_argument("--output", type=Path, required=True)
    parser.add_argument("--identity", required=True)
    parser.add_argument("--notary-profile", required=True)
    args = parser.parse_args()
    qualify_archive(args.record, args.output, args.identity, args.notary_profile)
