"""The runner-tag lint recognises every way a job can name the docker images."""

import importlib.util
import unittest
from pathlib import Path

_SPEC = importlib.util.spec_from_file_location(
    "lint_runner_tags", Path(__file__).resolve().parents[1] / "lint_ci_yaml_runner_tags.py"
)
lint = importlib.util.module_from_spec(_SPEC)
_SPEC.loader.exec_module(lint)

DIGEST = "sha256:" + "0" * 64
IMAGES = (
    "docker:latest",
    "docker:29.10.2",
    f"docker:29.10.2@{DIGEST}",
    f"docker@{DIGEST}",
    "docker",
    "docker.io/library/docker:29",
    f"registry.example:5000/mirror/docker@{DIGEST}",
)
SERVICES = (
    "docker:dind",
    f"docker:29.10.2-dind@{DIGEST}",
    f"docker@{DIGEST}",
    "docker.io/library/docker:dind",
    "registry.example:5000/mirror/docker:29-dind",
)
OTHERS = (
    "alpine:3.24",
    f"dockerfile-linter@{DIGEST}",
    "docker-gc:1",
    "registry.example/docker/tool:1",
    "registry.example/mydocker:dind",
)


class DockerReferenceTests(unittest.TestCase):
    def test_images(self):
        for ref in IMAGES:
            for body in ({"image": ref}, {"image": {"name": ref}}, f"  image: {ref}\n"):
                with self.subTest(body=body):
                    self.assertTrue(lint.uses_docker(body))

    def test_services(self):
        for ref in SERVICES:
            for body in (
                {"services": [ref]},
                {"services": [{"name": ref, "alias": "docker"}]},
                f"  services:\n    - {ref}\n",
                f"  services:\n    - name: {ref}\n      alias: docker\n",
            ):
                with self.subTest(body=body):
                    self.assertTrue(lint.uses_docker(body))

    def test_other_images(self):
        for ref in OTHERS:
            for body in ({"image": ref}, {"services": [ref]}, f"  image: {ref}\n  services:\n    - {ref}\n"):
                with self.subTest(body=body):
                    self.assertFalse(lint.uses_docker(body))


if __name__ == "__main__":
    unittest.main()
