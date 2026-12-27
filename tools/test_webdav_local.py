"""Run the WebDAV backup/restore integration test on a disposable macOS Apache."""

import os
from pathlib import Path
import socket
import subprocess
import tempfile
import time

APP = Path(__file__).resolve().parents[1] / "app"


def main():
    with tempfile.TemporaryDirectory(prefix="ledger_dav_") as tmp:
        root = Path(tmp)
        (root / "data").mkdir()
        with socket.socket() as sock:
            sock.bind(("127.0.0.1", 0))
            port = sock.getsockname()[1]
        config = root / "server.conf"
        config.write_text(f"""ServerRoot "{root}"
Listen 127.0.0.1:{port}
ServerName 127.0.0.1
PidFile "{root}/pid"
ErrorLog /dev/stderr
LoadModule mpm_prefork_module /usr/libexec/apache2/mod_mpm_prefork.so
LoadModule unixd_module /usr/libexec/apache2/mod_unixd.so
LoadModule authz_core_module /usr/libexec/apache2/mod_authz_core.so
LoadModule dav_module /usr/libexec/apache2/mod_dav.so
LoadModule dav_fs_module /usr/libexec/apache2/mod_dav_fs.so
DavLockDB "{root}/locks"
DocumentRoot "{root}/data"
<Directory "{root}/data">
    Dav On
    Require all granted
</Directory>
""", encoding="utf-8")
        with subprocess.Popen(["/usr/sbin/httpd", "-X", "-f", str(config)]) as server:
            try:
                for _ in range(100):
                    if server.poll() is not None:
                        raise RuntimeError("Apache 启动失败")
                    if (root / "pid").exists():
                        break
                    time.sleep(0.05)
                else:
                    raise TimeoutError("等待本机 WebDAV 服务超时")
                env = dict(os.environ, CLOUD_BACKUP_DAV=f"http://127.0.0.1:{port}/",
                           CLOUD_BACKUP_DAV_USER="demo", CLOUD_BACKUP_DAV_PASSWORD="demo")
                return subprocess.call(
                    ["flutter", "test", "--no-pub", "--reporter", "expanded",
                     "test/cloud_backup_test.dart", "scenarios/backup_test.dart"],
                    cwd=APP, env=env,
                )
            finally:
                server.terminate()


if __name__ == "__main__":
    raise SystemExit(main())
