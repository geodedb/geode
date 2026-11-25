#!/usr/bin/env python3
# SPDX-License-Identifier: Apache-2.0
"""Password policy over real QUIC/gRPC, offline CLI, and encoded DSN login."""

import argparse
import json
import os
import secrets
import signal
import socket
import subprocess
import tempfile
import time
from pathlib import Path
from urllib.parse import quote


def port(kind):
    with socket.socket(socket.AF_INET, kind) as sock:
        sock.bind(("127.0.0.1", 0))
        return sock.getsockname()[1]


def qualify(binary, include_grpc):
    with tempfile.TemporaryDirectory(prefix="geode-password-policy-") as temporary:
        root = Path(temporary)
        root.chmod(0o700)
        data = root / "live"
        data.mkdir(mode=0o700)
        password = "Policy Admin Correct Horse Battery Staple " + secrets.token_hex(8)
        user_password = "Policy User Correct Horse Battery Staple " + secrets.token_hex(8)
        next_password = "Policy Changed Correct Horse Battery Staple " + secrets.token_hex(8)
        environment = {
            "PATH": os.environ.get("PATH", ""),
            "XDG_STATE_HOME": str(root / "state"),
            "GEODE_ADMIN_PASSWORD": password,
            "GEODE_PASSWORD_MIN_LENGTH": "40",
            "GEODE_PASSWORD_MIN_WORDS": "5",
            # The gRPC CLI uses plaintext HTTP/2. Limit this explicitly enabled
            # Debug-only fixture to loopback; QUIC verifies the private CA.
            "GEODE_ALLOW_TEST_AUDIT_KEYS": "1",
            "OTEL_SDK_DISABLED": "true",
        }
        if include_grpc:
            environment["GEODE_GRPC_ALLOW_PLAINTEXT_FALLBACK"] = "1"
        transports = ["quic", "grpc"] if include_grpc else ["quic"]
        subprocess.run(
            [
                "openssl",
                "req",
                "-x509",
                "-newkey",
                "ec",
                "-pkeyopt",
                "ec_paramgen_curve:prime256v1",
                "-nodes",
                "-days",
                "1",
                "-subj",
                "/CN=localhost",
                "-addext",
                "subjectAltName=DNS:localhost,IP:127.0.0.1",
                "-keyout",
                str(data / "server.key"),
                "-out",
                str(data / "server.crt"),
            ],
            check=True,
            stdout=subprocess.DEVNULL,
            stderr=subprocess.DEVNULL,
        )
        (data / "server.key").chmod(0o600)
        qport, gport = port(socket.SOCK_DGRAM), port(socket.SOCK_STREAM)
        log = root / "server.log"
        with log.open("wb") as stream:
            server = subprocess.Popen(
                [
                    str(binary),
                    "serve",
                    "--listen",
                    f"127.0.0.1:{qport}",
                    "--listen-grpc",
                    f"127.0.0.1:{gport}",
                    "--data-dir",
                    str(data),
                ],
                cwd=root,
                env=environment,
                stdout=stream,
                stderr=stream,
                start_new_session=True,
            )
        checks = []

        def execute(args):
            return subprocess.run(
                [str(binary), *args], cwd=root, env=environment, capture_output=True, text=True, timeout=60
            )

        def query(transport, text, username="geode", credential=password, dsn=False):
            options = ["--ca-cert", str(data / "server.crt")] if transport == "quic" else ["--grpc"]
            endpoint = f"127.0.0.1:{qport if transport == 'quic' else gport}"
            if dsn:
                options += [
                    "--dsn",
                    transport + "://" + quote(username, safe="") + ":" + quote(credential, safe="") + "@" + endpoint,
                ]
            else:
                options += ["--server", endpoint, "--user", username, "--password", credential]
            return execute(["query", text, "--format", "json", *options])

        def passed(result, case):
            # Do not include raw CLI output: successful generated-password
            # responses intentionally contain credentials.
            assert result.returncode == 0, case + " failed (exit " + str(result.returncode) + ")"
            if not case.startswith("offline-"):
                payload = json.loads(result.stdout)
                assert not payload.get("error") and payload.get("rows"), case + " did not return a successful result"
            checks.append(case)
            print(json.dumps({"case": case, "passed": True}), flush=True)

        def refused(result, candidate, expected, case):
            output = result.stdout + result.stderr
            assert expected in output, case + " returned the wrong configured policy diagnostic"
            assert candidate not in output, case + " echoed the rejected password"
            if case.startswith("offline-"):
                assert result.returncode != 0, case + " was accepted"
            checks.append(case)
            print(json.dumps({"case": case, "passed": True}), flush=True)

        try:
            deadline = time.monotonic() + 60
            while time.monotonic() < deadline:
                assert server.poll() is None, "owned real server exited during startup"
                if b"[startup] server ready" in log.read_bytes():
                    break
                time.sleep(0.1)
            else:
                raise RuntimeError("owned real server startup deadline expired")
            for transport in transports:
                username = "policy_" + transport
                weak = "RejectedCandidate9!"
                refused(
                    query(transport, "CREATE USER " + username + " SET PASSWORD '" + weak + "' ROLE readonly"),
                    weak,
                    "minimum 40 characters",
                    transport + "-create-length",
                )
                words = "LongEnoughButOnly ThreeWords ThatExceedFortyCharacters"
                refused(
                    query(transport, "CREATE USER " + username + " SET PASSWORD '" + words + "' ROLE readonly"),
                    words,
                    "at least 5 words",
                    transport + "-create-words",
                )
                passed(
                    query(transport, "CREATE USER " + username + " SET PASSWORD '" + user_password + "' ROLE readonly"),
                    transport + "-create-strong",
                )
                refused(
                    query(
                        transport, "ALTER USER " + username + " SET PASSWORD '" + weak + "'", username, user_password
                    ),
                    weak,
                    "minimum 40 characters",
                    transport + "-alter-length",
                )
                refused(
                    query(
                        transport,
                        "CALL geode.auth.user_change_password('"
                        + username
                        + "', '"
                        + user_password
                        + "', '"
                        + weak
                        + "')",
                    ),
                    weak,
                    "minimum 40 characters",
                    transport + "-change-length",
                )
                passed(
                    query(
                        transport,
                        "CALL geode.auth.user_change_password('"
                        + username
                        + "', '"
                        + user_password
                        + "', '"
                        + next_password
                        + "')",
                    ),
                    transport + "-change-strong",
                )
                passed(
                    query(transport, "RETURN 1 AS authenticated", username, next_password), transport + "-login-changed"
                )
                generated = query(
                    transport,
                    "CALL geode.auth.user_create('generated_"
                    + transport
                    + "', 'auto_generated_password_placeholder', '', 'user')",
                )
                passed(generated, transport + "-generate-strong")
                value = json.loads(generated.stdout)["rows"][0]["generated_password"]
                assert (
                    len(value) >= 40
                    and len(value.split()) >= 5
                    and any(c.isupper() for c in value)
                    and any(c.islower() for c in value)
                )
            weak = "OfflineRejected9!"
            (root / "offline-weak").mkdir(mode=0o700)
            (root / "offline-generated").mkdir(mode=0o700)
            refused(
                execute(
                    [
                        "user",
                        "create",
                        "offline_weak",
                        "weak@example.test",
                        "--password",
                        weak,
                        "--data-dir",
                        str(root / "offline-weak"),
                    ]
                ),
                weak,
                "minimum 40 characters",
                "offline-create-length",
            )
            passed(
                execute(
                    [
                        "user",
                        "create",
                        "offline_generated",
                        "generated@example.test",
                        "--generate-password",
                        "--data-dir",
                        str(root / "offline-generated"),
                    ]
                ),
                "offline-generate-strong",
            )
            for transport in transports:
                passed(
                    query(transport, "RETURN 1 AS authenticated", "policy_" + transport, next_password, dsn=True),
                    transport + "-encoded-dsn-login",
                )
            print(json.dumps({"schema": "geode.password-policy-qualification/v1", "checks": checks}), flush=True)
        finally:
            if server.poll() is None:
                os.killpg(server.pid, signal.SIGTERM)
                try:
                    server.wait(timeout=15)
                except subprocess.TimeoutExpired:
                    os.killpg(server.pid, signal.SIGKILL)
                    server.wait()


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--binary", type=Path, default=Path("zig-out/bin/geode"))
    parser.add_argument(
        "--grpc-plaintext",
        action="store_true",
        help="include the existing Debug-only plaintext gRPC CLI lane on loopback",
    )
    args = parser.parse_args()
    qualify(args.binary.resolve(strict=True), args.grpc_plaintext)
