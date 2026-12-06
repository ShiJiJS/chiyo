"""Loopback-only keyboard-interactive authentication fixture; no shell or real credentials."""
import argparse
import base64
import json
from pathlib import Path
import re
import socket
import sys
import threading

import paramiko


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument('directory', type=Path)
    parser.add_argument(
        '--mode',
        default='single-password',
        choices=(
            'single-password',
            'session-password',
            'mfa-second-round',
            'repeat-password',
            'verification-first',
            'new-password',
            'passphrase',
        ),
    )
    args = parser.parse_args()
    root = args.directory
    mode = args.mode
    host = paramiko.RSAKey.generate(2048)
    stop = threading.Event()
    transports = []
    attempts = 0
    audit = root / 'attempts.json'
    audit.write_text('0')

    class Server(paramiko.ServerInterface):
        def __init__(self):
            self.round = 0

        def get_allowed_auths(self, username):
            return 'keyboard-interactive'

        def check_auth_interactive(self, username, submethods):
            nonlocal attempts
            attempts += 1
            audit.write_text(json.dumps(attempts))
            self.round = 1
            if mode == 'verification-first':
                return paramiko.InteractiveQuery('', '', ('Verification code: ', False))
            if mode == 'new-password':
                return paramiko.InteractiveQuery('', '', ('New password: ', False))
            if mode == 'passphrase':
                return paramiko.InteractiveQuery('', '', ('Enter passphrase for key: ', False))
            return paramiko.InteractiveQuery('', '', ('Password: ', False))

        def check_auth_interactive_response(self, responses):
            if mode in ('verification-first', 'new-password', 'passphrase'):
                return paramiko.AUTH_FAILED
            if self.round == 1:
                if len(responses) != 1 or responses[0] != 'synthetic-login-password':
                    return paramiko.AUTH_FAILED
                if mode in ('single-password', 'session-password'):
                    return paramiko.AUTH_SUCCESSFUL
                self.round = 2
                if mode == 'mfa-second-round':
                    return paramiko.InteractiveQuery('', '', ('Verification code: ', False))
                if mode == 'repeat-password':
                    return paramiko.InteractiveQuery('', '', ('Password: ', False))
            return paramiko.AUTH_FAILED

        def check_channel_request(self, kind, chanid):
            return (
                paramiko.OPEN_SUCCEEDED
                if kind == 'session'
                else paramiko.OPEN_FAILED_ADMINISTRATIVELY_PROHIBITED
            )

        def check_channel_exec_request(self, channel, command):
            cmd_text = command.decode('utf-8', errors='replace')
            match = re.search(r'(\d+)\s*$', cmd_text)
            expected_len = int(match.group(1)) if match else 0

            def run_single():
                try:
                    channel.sendall(b'KBD_INTERACTIVE_OK\n')
                    channel.send_exit_status(0)
                except OSError:
                    pass
                finally:
                    channel.close()

            def run_session():
                try:
                    received = 0
                    while received < expected_len and not stop.is_set():
                        chunk = channel.recv(min(32768, expected_len - received))
                        if not chunk:
                            return
                        received += len(chunk)
                    ready = json.dumps({
                        'type': 'ready',
                        'protocol': 1,
                        'capabilities': {
                            'controllingTerminal': True,
                            'keyboardInteractive': True,
                        },
                    }) + '\n'
                    channel.sendall(ready.encode('utf-8'))

                    buf = b''
                    while not stop.is_set() and not channel.closed:
                        chunk = channel.recv(4096)
                        if not chunk:
                            break
                        buf += chunk
                        while b'\n' in buf:
                            line, buf = buf.split(b'\n', 1)
                            if not line.strip():
                                continue
                            msg = json.loads(line.decode('utf-8'))
                            op = msg.get('op')
                            req_id = msg.get('id')
                            if op == 'run':
                                run_id = msg['runId']
                                channel.sendall(
                                    (json.dumps({'type': 'reply', 'id': req_id, 'status': 'accepted'}) + '\n').encode('utf-8')
                                )
                                out_b64 = base64.b64encode(b'KBD_INTERACTIVE_SESSION_OK\n').decode('ascii')
                                channel.sendall(
                                    (json.dumps({'type': 'output', 'runId': run_id, 'data': out_b64}) + '\n').encode('utf-8')
                                )
                                channel.sendall(
                                    (json.dumps({'type': 'exited', 'runId': run_id, 'exitCode': 0, 'reusable': True}) + '\n').encode('utf-8')
                                )
                            elif op == 'close':
                                channel.sendall(
                                    (json.dumps({'type': 'reply', 'id': req_id, 'status': 'closed'}) + '\n').encode('utf-8')
                                )
                                channel.sendall(
                                    (json.dumps({'type': 'closed'}) + '\n').encode('utf-8')
                                )
                                channel.send_exit_status(0)
                                return
                except (EOFError, OSError, ValueError):
                    pass
                finally:
                    try:
                        channel.close()
                    except OSError:
                        pass

            target = run_session if mode == 'session-password' else run_single
            threading.Thread(target=target, daemon=True).start()
            return True

    def connection(client):
        transport = paramiko.Transport(client)
        transports.append(transport)
        try:
            transport.add_server_key(host)
            transport.start_server(server=Server())
            channels = []
            while transport.is_active() and not stop.is_set():
                channel = transport.accept(timeout=0.1)
                if channel is not None:
                    channels.append(channel)
                channels = [ch for ch in channels if not ch.closed]
        except (EOFError, OSError, paramiko.SSHException):
            pass
        finally:
            transport.close()

    with socket.socket() as listener:
        listener.bind(('127.0.0.1', 0))
        listener.listen(4)
        listener.settimeout(0.1)
        port = listener.getsockname()[1]
        known = root / 'known_hosts'
        known.write_text(
            f'[127.0.0.1]:{port} {host.get_name()} {host.get_base64()}\n')

        def accept():
            while not stop.is_set():
                try:
                    client, _ = listener.accept()
                except socket.timeout:
                    continue
                except OSError:
                    break
                threading.Thread(target=connection, args=(client,), daemon=True).start()

        thread = threading.Thread(target=accept, daemon=True)
        thread.start()
        print(json.dumps({'port': port, 'knownHosts': str(known)}), flush=True)
        sys.stdin.buffer.read()
        stop.set()
        thread.join(timeout=1)
        for transport in transports:
            transport.close()


if __name__ == '__main__':
    main()
