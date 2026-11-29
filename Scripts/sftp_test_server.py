"""Run an isolated localhost-only SFTP fixture for the simulator integration test."""
import asyncio
import os
from pathlib import Path
import asyncssh


class TestServer(asyncssh.SSHServer):
    def begin_auth(self, username):
        return True

    def password_auth_supported(self):
        return True

    def validate_password(self, username, password):
        return username == "fixture" and password == "simulator-only"


async def main():
    root = Path(os.environ["RUNNER_TEMP"]) / "newexplorer-sftp"
    root.mkdir()
    key = asyncssh.generate_private_key("ssh-ed25519")
    server = await asyncssh.create_server(
        TestServer, "127.0.0.1", 0, server_host_keys=[key],
        sftp_factory=lambda channel: asyncssh.SFTPServer(channel, chroot=str(root)),
    )
    with open(os.environ["GITHUB_ENV"], "a") as env:
        print("TEST_RUNNER_NX_SFTP_PORT=" + str(server.get_port()), file=env)
        print("TEST_RUNNER_NX_SFTP_KEY=" + key.export_public_key().decode().strip(), file=env)
    (root / ".ready").touch()
    await server.wait_closed()


asyncio.run(main())
