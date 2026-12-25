#!/usr/bin/env python3
"""Static smoke checks for release WinPE and Windows MSI build guards."""

from pathlib import Path
import hashlib
import sys
import xml.etree.ElementTree as ET


ROOT = Path(__file__).resolve().parents[1]


def fail(message: str) -> None:
    print(f"[FAIL] {message}", file=sys.stderr)
    raise SystemExit(1)


def read_utf8(relative_path: str) -> str:
    path = ROOT / relative_path
    try:
        text = path.read_text(encoding="utf-8")
    except UnicodeDecodeError as exc:
        fail(f"{relative_path} is not valid UTF-8: {exc}")
    if "\ufffd" in text:
        fail(f"{relative_path} contains a Unicode replacement character")
    return text


product_file = "windows/msi/Product.wxs"
try:
    product = ET.fromstring(read_utf8(product_file))
except ET.ParseError as exc:
    fail(f"{product_file} is not valid XML: {exc}")

wix_namespace = {"wix": "http://wixtoolset.org/schemas/v4/wxs"}
media_template = product.find("wix:Package/wix:MediaTemplate", wix_namespace)
if media_template is None or media_template.get("EmbedCab") != "yes":
    fail("Windows Tools MSI must embed its cabinet for ISO distribution")

cloudbase_msi = "windows/cloudbase-init/CloudbaseInitSetup_x64.msi"
cloudbase_component = product.find("wix:Fragment/wix:Component[@Id='cmpAssets']", wix_namespace)
if cloudbase_component is None:
    fail("Windows MSI is missing the Cloudbase-Init component")
cloudbase_sources = {
    file.get("Id"): file.get("Source")
    for file in cloudbase_component.findall("wix:File", wix_namespace)
}
cloudbase_files = {
    "filCloudbaseMsi": "CloudbaseInitSetup_x64.msi",
    "filCloudbaseMsiChecksum": "CloudbaseInitSetup_x64.msi.sha256",
    "filCloudbaseMsiVerifier": "Verify-CloudbaseInitMsi.ps1",
}
for file_id, filename in cloudbase_files.items():
    source = rf"$(var.CloudbaseInitDir)\{filename}"
    if cloudbase_sources.get(file_id) != source:
        fail(f"Windows MSI must package the verified Cloudbase-Init input: {file_id}")

expected_hash = read_utf8(f"{cloudbase_msi}.sha256").strip()
with (ROOT / cloudbase_msi).open("rb") as installer:
    if installer.read(8) != bytes.fromhex("d0cf11e0a1b11ae1"):
        fail("Cloudbase-Init input is not an MSI compound document")
    installer.seek(0)
    digest = hashlib.sha256()
    for block in iter(lambda: installer.read(1024 * 1024), b""):
        digest.update(block)
if digest.hexdigest() != expected_hash:
    fail("Cloudbase-Init MSI input does not match its SHA-256")

build_script = read_utf8("windows/msi/build-msi.ps1")
for required in (
    "if ($LASTEXITCODE -ne 0)",
    "Test-Path -LiteralPath $outMsi",
    "Remove-Item -LiteralPath $outMsi",
):
    if required not in build_script:
        fail(f"build-msi.ps1 is missing failure guard: {required}")

makefile = read_utf8("Makefile")
windows_target = makefile.split("\nwindows:\n", 1)[1].split("\n\n", 1)[0]
if "|| echo" in windows_target:
    fail("Makefile windows target still masks a missing MSI")
if "windows/msi/out/*.msi" not in windows_target:
    fail("Makefile windows target does not require an MSI output")

workflow = read_utf8(".github/workflows/build.yml")
for required in (
    "workflow_call:",
    "source_ref:",
    "use_prebuilt_winpe:",
    "winpe_artifact_name:",
    "build-winpe:",
    "uses: ./.github/workflows/build-winpe-core.yml",
    "artifact_name: ${{ inputs.winpe_artifact_name }}",
    "needs: [build-winpe]",
    "inputs.use_prebuilt_winpe || needs.build-winpe.result == 'success'",
    "Stage generated WinPE ISO into V2K RPM source",
    "Expected exactly one staged WinPE ISO",
    'EXPECTED_NAME="winpe-ablestack-v2k-${WINPE_SUFFIX}-amd64.iso"',
    "if-no-files-found: error",
    "No MSI artifacts found in the msi-package workflow artifact.",
    "Stage required WinPE ISO into release tree",
    "SHA256SUMS was not found beside the WinPE ISO.",
    "sha256sum -c SHA256SUMS",
    "Required WinPE artifact directory was not found",
    "RPM-installed WinPE ISO metadata/link/checksum validation failed.",
    "from scripts.process_guest_iso_manifest import TARGETS; print(len(TARGETS))",
    "expected_assets=$((23 + family_count))",
    'if [[ "${asset_count}" -ne "${expected_assets}" ]]; then',
    "Expected exactly ${expected_assets} GitHub Release assets",
    'link_plain "$guest_dir/manifest.json"',
    'cat "$guest_dir/SHA256SUMS" release/winpe/SHA256SUMS',
    'cd "$OUT_DIR" && sha256sum -c SHA256SUMS',
    "python3 scripts/process_guest_iso_manifest.py",
    '''test "$(find "$guest_dir" -name '*.iso' | wc -l)" -eq "$family_count"''',
    'for iso in "$guest_dir"/*.iso release/winpe/*.iso; do',
    "GitHub Release asset must be smaller than 2 GiB",
    "-size +2147483647c",
):
    if required not in workflow:
        fail(f"build.yml is missing release guard: {required}")
if "ABLESTACK-Tools-rocky${ver}-${VERSION}.iso" in workflow:
    fail("build.yml still publishes per-version Rocky ISOs")
if workflow.count('host_os_minor: ["9.6", "9.7", "9.8", "9.9"]') != 5:
    fail("build.yml does not build core, HANGCTL, FTCTL, V2K, and N2K for every Rocky minor")
if workflow.count('9.6|9.7|9.8) REPO_ROOT="https://dl.rockylinux.org/vault/rocky/${ROCKY_MINOR}"') != 6:
    fail("build.yml does not route every Rocky 9.6, 9.7 and 9.8 package repo setup to the vault")
if workflow.count('9.9) REPO_ROOT="https://dl.rockylinux.org/pub/rocky/${ROCKY_MINOR}"') != 6:
    fail("build.yml does not route every Rocky 9.9 package repo setup to the public mirror")
if workflow.count("for ver in 9.6 9.7 9.8 9.9; do") != 5:
    fail("build.yml does not collect all five Rocky RPM families for every host minor")
for artifact_pattern in (
    "rpm-package-${{ matrix.host_os_minor }}",
    "hangctl-rpm-package-rocky${{ matrix.host_os_minor }}",
    "ftctl-rpm-package-rocky${{ matrix.host_os_minor }}",
):
    if artifact_pattern not in workflow:
        fail(f"build.yml is missing versioned Rocky artifact: {artifact_pattern}")
for required_path in (
    "v2k/v2k-rpm-rocky9.8",
    "n2k/n2k-rpm-rocky9.8",
    "v2k/v2k-rpm-rocky9.9",
    "n2k/n2k-rpm-rocky9.9",
):
    if required_path not in workflow:
        fail(f"build.yml is missing Rocky release path: {required_path}")
if "os_version: [22.04, 24.04, 26.04]" not in workflow:
    fail("build.yml does not build DEB packages on the Ubuntu 26.04 runner")
if "for ver in 22.04 24.04 26.04; do" not in workflow:
    fail("build.yml does not collect the Ubuntu 26.04 DEB repository")
if workflow.count("deb/deb-ubuntu26.04") != 1:
    fail("build.yml does not document Ubuntu 26.04 in the release manifest")
if "No DEB repo found for Ubuntu ${ver} in workflow artifacts." not in workflow:
    fail("build.yml does not fail closed when an Ubuntu DEB repository is missing")
if "workflow_run:" in workflow:
    fail("build.yml still uses the obsolete cross-run release trigger")
if "github.event.workflow_run" in workflow:
    fail("build.yml still depends on workflow_run event metadata")

release_job = workflow.split("\n  release:\n", 1)[1]
for dependency in (
    "build-rpm",
    "build-hangctl-rpm",
    "build-ftctl-rpm",
    "build-deb",
    "build-windows",
    "build-v2k-rpm",
    "build-n2k-rpm",
    "build-guest-isos",
):
    result_guard = f"needs['{dependency}'].result == 'success'"
    if result_guard not in release_job:
        fail(f"release job is missing dependency result guard: {result_guard}")
if "always() &&" not in release_job:
    fail("release job does not bypass the skipped build-winpe ancestor")

winpe_workflow = read_utf8(".github/workflows/build-winpe-core.yml")
for required in (
    "source_ref:",
    "ref: ${{ inputs.source_ref != '' && inputs.source_ref || github.ref }}",
    "[System.IO.File]::WriteAllText(",
    '"$hash  $file`n"',
    "[System.Text.Encoding]::ASCII",
):
    if required not in winpe_workflow:
        fail(f"build-winpe-core.yml is missing portable checksum output: {required}")
if 'Out-File -Encoding ascii -Force $sum' in winpe_workflow:
    fail("build-winpe-core.yml still writes SHA256SUMS with a Windows newline")

tag_workflow = read_utf8(".github/workflows/build-winpe-release.yml")
for required in (
    "tags:",
    '- "v*"',
    "contents: write",
    "actions: read",
    "source_ref: ${{ github.sha }}",
    "iso_suffix: ${{ github.ref_name }}",
    "needs: [build]",
    "uses: ./.github/workflows/build.yml",
    "release_tag: ${{ github.ref_name }}",
    "publish_release: true",
    "use_prebuilt_winpe: true",
    "winpe_artifact_name: ${{ needs.build.outputs.artifact_name }}",
):
    if required not in tag_workflow:
        fail(f"build-winpe-release.yml is missing unified tag release wiring: {required}")
if "\n  attach:\n" in tag_workflow:
    fail("tag workflow still creates a partial WinPE-only GitHub Release")
if "softprops/action-gh-release" in tag_workflow:
    fail("tag workflow must delegate the single final publication to build.yml")
if 'iso_suffix: ""' in tag_workflow:
    fail("tag workflow still creates an unversioned WinPE ISO")
if 'WINPE_ISO_FILE="$(ls -1 "${WINPE_SRC_DIR}"/*.iso' in workflow:
    fail("Tools ISO installer still selects and copies a second WinPE payload")

v2k_spec = read_utf8("rpm/ablestack_v2k.spec")
for required in (
    "with_winpe=1 requires exactly one staged WinPE ISO",
    "winpe/SHA256SUMS",
    "current.json",
    'ln -s "winpe/${winpe_name}"',
    "%posttrans",
    "Installed WinPE ISO, metadata, checksum, and compatibility link are inconsistent.",
    "/usr/share/ablestack/v2k/winpe.iso",
):
    if required not in v2k_spec:
        fail(f"ablestack_v2k.spec is missing WinPE ownership guard: {required}")
if "find /usr/share/ablestack/v2k/winpe" in v2k_spec:
    fail("ablestack_v2k.spec still selects the first installed WinPE ISO dynamically")

print("[OK] release WinPE generation and MSI failure guards")
