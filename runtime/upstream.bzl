"""Pinned upstream Bun ARM64 Linux release and license notices.

Exact binary, tag, LICENSE.md URLs, and SHA-256 digests match
gizlet/os//third_party/bun:repositories.bzl.
"""

BUN_TAG = "bun-v1.4.5"
BUN_VERSION = "1.4.5"
BUN_BINARY_ARCHIVE = "bun-linux-aarch64.zip"
BUN_BINARY_URL = "https://github.com/oven-sh/bun/releases/download/" + BUN_TAG + "/" + BUN_BINARY_ARCHIVE
BUN_BINARY_SHA256 = "18656a3bf0ea5641f5796ae4213b75255579a70a0fded2f337933785568cdf84"

BUN_LICENSE_URL = "https://raw.githubusercontent.com/oven-sh/bun/" + BUN_TAG + "/LICENSE.md"
BUN_LICENSE_SHA256 = "362fe32c954ec829240bd7429c53d705eef08c6bfa45ffc2d02005f857cba4dd"

# Upstream source archives referenced for NOTICE.md and dist/sources/-source.tar.
BUN_SOURCE_ARCHIVE = BUN_TAG + ".tar.gz"
BUN_SOURCE_URL = "https://github.com/oven-sh/bun/archive/refs/tags/" + BUN_TAG + ".tar.gz"
BUN_SOURCE_SHA256 = "118dc25c12ec4ef3d95b597866a477079e170a071c79ccebca90954e05b0215e"

BUN_WEBKIT_REPO = "https://github.com/oven-sh/WebKit.git"
BUN_WEBKIT_COMMIT = "d6375c72affe0f70222cdcb45012b10f0bf3a9d5"
BUN_WEBKIT_TREE = "26b64acb953715409b4b484443baec30789eee75"
BUN_WEBKIT_ARCHIVE = "webkit-" + BUN_WEBKIT_COMMIT[:12] + ".tar.gz"
BUN_WEBKIT_TAR_SHA256 = "6ea68770a37ec64faa9dae36e5e194a4849322efaabeb73e6af5b49a5bbcfc79"

BUN_TINYCC_COMMIT = "05f0fafaa3be31e31d7b4b5c17dc60f62c991171"
BUN_TINYCC_ARCHIVE = "tinycc-" + BUN_TINYCC_COMMIT[:12] + ".tar.gz"
BUN_TINYCC_URL = "https://github.com/oven-sh/tinycc/archive/" + BUN_TINYCC_COMMIT + ".tar.gz"
BUN_TINYCC_SHA256 = "50750680312923a59fdd36ae41f7091d8e35e51909d0e0b25b0b33ea9534bc08"

def _bun_impl(ctx):
    ctx.download_and_extract(
        url = BUN_BINARY_URL,
        sha256 = BUN_BINARY_SHA256,
        strip_prefix = "bun-linux-aarch64",
    )
    ctx.download(
        url = BUN_LICENSE_URL,
        output = "LICENSE.md",
        sha256 = BUN_LICENSE_SHA256,
    )
    ctx.file("BUILD.bazel", 'exports_files(["bun", "LICENSE.md"], visibility = ["//visibility:public"])\n')

_bun_repository = repository_rule(implementation = _bun_impl)

def _upstream_impl(module_ctx):
    _bun_repository(name = "bun")
    return module_ctx.extension_metadata(reproducible = True)

upstream = module_extension(implementation = _upstream_impl)
