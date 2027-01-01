"""Check runner selection after the gitlab.devnw.com migration.

The shared Linux pool runs ordinary jobs. The container-build pool is
runs the privileged jobs. The ARM64 dev build needs a larger worker.
"""

import re
import unittest
from pathlib import Path

CI = Path(__file__).resolve().parents[2] / ".gitlab-ci.yml"
DEDICATED = "[company, linux, amd64]"
KVM = "[container-build, linux, amd64]"
# Zig compile/test, benchmark and image-build jobs: use the container-build runner pool.
HEAVY_JOBS = (
    "test-zig-unit",
    "test-zig-release-safe",
    "test-cross-build",
    "test-code-coverage",
    "test-gql-compliance",
    "test-perf-gates-enforced",
    "test-performance-benchmarks",
    "loadtest-regression",
    "bench-timeseries",
    "bench-query-path",
    "governance-match-ops-campaign",
    "zig-fips-test-0.16.0",
    "dev-image-build",
    "dev-image-build-fips",
)


def job_body(text, name):
    # The governance job runs this in a stock Python image without PyYAML;
    # GitLab CI lint validates the complete document.
    match = re.search(
        rf"^{re.escape(name)}:\n(.*?)(?=^[A-Za-z_.][\w.-]*:\s*$|\Z)",
        text,
        re.MULTILINE | re.DOTALL,
    )
    return match.group(1) if match else None


class RunnerTagTests(unittest.TestCase):
    def setUp(self):
        self.text = CI.read_text()

    def test_no_job_pins_the_spot_runner(self):
        requested = [
            line.strip() for line in self.text.splitlines() if not line.lstrip().startswith("#") and "aws-spot" in line
        ]
        self.assertEqual(requested, [])

    def test_anchors_name_the_dedicated_tag_sets(self):
        self.assertRegex(
            self.text,
            rf"(?m)^\.dedicated-kvm-tags: &kvm-tags {re.escape(KVM)}$",
        )
        default = job_body(self.text, "default")
        self.assertIsNotNone(default)
        self.assertRegex(default, rf"(?m)^  tags: &dedicated-tags {re.escape(DEDICATED)}$")

    def test_docker_builders_require_privileged_linux_runners(self):
        for name in ("snapshot", "dev-image", "dev-image-fips", "build-release"):
            with self.subTest(job=name):
                body = job_body(self.text, name)
                self.assertIsNotNone(body)
                self.assertRegex(body, rf"(?m)^  tags: {re.escape(KVM)}$")

    def test_arm64_dev_compiler_uses_the_larger_unprivileged_pool(self):
        arm = job_body(self.text, "dev-image-build-arm64")
        self.assertRegex(arm, r"(?m)^  tags: \[company, dedicated, linux, amd64\]$")
        self.assertNotIn("docker:dind", arm)
        self.assertNotIn("docker:dind", job_body(self.text, "dev-image-build"))

    def test_dev_image_targets_retry_independently_and_publish_together(self):
        native = job_body(self.text, "dev-image-build")
        arm = job_body(self.text, "dev-image-build-arm64")
        publisher = job_body(self.text, "dev-image")
        self.assertIn("timeout: 110m", native)
        self.assertIn("DEV_IMAGE_ARCH: amd64", native)
        self.assertIn("extends: dev-image-build", arm)
        self.assertIn("DEV_IMAGE_ARCH: arm64", arm)
        self.assertIn('ZIG_BUILD_JOBS: "2"', native)
        self.assertIn('ZIG_BUILD_JOBS: "1"', arm)
        self.assertIn("zig build -j${ZIG_BUILD_JOBS} -Doptimize=ReleaseSafe", native)
        self.assertIn("policy: pull-push", native)
        self.assertIn("- *zig-build-cache", arm)
        self.assertNotIn("policy: pull-push", arm)
        self.assertIn("dist/linux-${DEV_IMAGE_ARCH}/geode", native)
        self.assertIn("amd64) zig_target=x86_64-linux-gnu", native)
        self.assertIn("arm64) zig_target=aarch64-linux-gnu", native)
        self.assertNotIn("-Dfips=true", native)
        for builder in ("dev-image-build", "dev-image-build-arm64"):
            self.assertIn(f"- job: {builder}\n      artifacts: true", publisher)
        self.assertIn("for arch in amd64 arm64", publisher)
        self.assertLess(publisher.index('test -s "dist/linux-$arch/geode"'), publisher.index("docker buildx build"))
        self.assertIn("- job: dev-image-build-fips", job_body(self.text, "dev-image-fips"))

    def test_dev_images_can_resolve_a_release_tag_before_compilation(self):
        native = job_body(self.text, "dev-image-build")
        fips = job_body(self.text, "dev-image-build-fips")
        for body in (native, fips):
            self.assertIn("GIT_DEPTH: 0", body)
            self.assertLess(body.index("dev-image-version"), body.index("zig build "))
        self.assertIn("git describe --tags --always", native)
        self.assertIn("- *dev-image-version", fips)
        arm = job_body(self.text, "dev-image-build-arm64")
        self.assertIn("extends: dev-image-build", arm)
        self.assertNotRegex(arm, r"(?m)^  script:|^    GIT_DEPTH:")

    def test_fips_publisher_does_not_require_a_shared_docker_socket(self):
        body = job_body(self.text, "dev-image-fips")
        self.assertIsNotNone(body)
        self.assertNotIn("docker-daemon:", body)
        export = "docker image save --output /tmp/geode-fips.tar geode-fips-devimage-stage:amd64"
        self.assertLess(body.index(export), body.index("docker-archive:/tmp/geode-fips.tar"))

    def test_dev_builder_has_an_explicit_dind_context(self):
        body = job_body(self.text, "dev-image")
        self.assertIsNotNone(body)
        context = body.index("docker context create devimage-dind")
        create = body.index(
            "docker buildx create --name devimage-builder --driver docker-container \\\n"
            '        --driver-opt "image=${BUILDKIT_IMAGE}" --use devimage-dind'
        )
        build = body.index("docker buildx build --builder devimage-builder")
        self.assertLess(context, create)
        self.assertLess(create, build)

    def test_dev_publishers_use_the_project_registry_identity(self):
        for job in ("dev-image", "dev-image-fips"):
            with self.subTest(job=job):
                body = job_body(self.text, job)
                self.assertIsNotNone(body)
                self.assertIn('REG_USER="$CI_REGISTRY_USER"', body)
                self.assertIn('REG_PASS="$CI_REGISTRY_PASSWORD"', body)
                self.assertNotIn("DEV_IMAGE_REGISTRY_", body)
                # The password goes to skopeo on stdin, never on a command line.
                self.assertIn(
                    "printf '%s' \"$REG_PASS\" | skopeo login --authfile /tmp/skopeo-auth.json "
                    '--username "$REG_USER" --password-stdin "$CI_REGISTRY"',
                    body,
                )
                self.assertRegex(body, r'(?m)publish_(devimage|fips) "\$\{CI_REGISTRY_IMAGE\}"$')
                self.assertNotIn("--dest-creds", body)

    def test_heavy_jobs_require_the_container_build_pool(self):
        for name in HEAVY_JOBS:
            with self.subTest(job=name):
                body = job_body(self.text, name)
                self.assertIsNotNone(body, f"missing job {name}")
                self.assertRegex(body, r"(?m)^  tags: \*kvm-tags$")


if __name__ == "__main__":
    unittest.main()
