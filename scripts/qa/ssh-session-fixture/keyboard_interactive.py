"""Loopback-only keyboard-interactive + native-PTY shell fixture; no real shell or credentials."""
import argparse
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

        def check_channel_pty_request(
            self, channel, term, width, height, pixelwidth, pixelheight, modes
        ):
            return True

        def check_channel_shell_request(self, channel):
            def run_single():
                try:
                    channel.sendall(b'KBD_INTERACTIVE_OK\n')
                    channel.send_exit_status(0)
                except OSError:
                    pass
                finally:
                    channel.close()

            def run_pty_shell():
                cwd = '/home/fixture'
                env = {}
                buf = ''
                waiting_input = False
                waiting_sudo = False
                sleeping = False
                active_nonce = None
                active_sudo_prompt = None
                active_sudo_cmd = None
                last_exit = 0

                def send(text):
                    channel.sendall(text.encode('utf-8'))

                try:
                    send('Minimal POSIX Shell (no Python)\r\n$ ')
                    while not stop.is_set() and not channel.closed:
                        chunk = channel.recv(4096)
                        if not chunk:
                            break
                        # Handle Ctrl+C (0x03)
                        if b'\x03' in chunk:
                            if sleeping or waiting_input or waiting_sudo:
                                sleeping = False
                                waiting_input = False
                                waiting_sudo = False
                                last_exit = 130
                                send('^C\r\n')
                            chunk = chunk.replace(b'\x03', b'')
                            if not chunk:
                                continue
                        # Handle EOF (0x04)
                        if b'\x04' in chunk:
                            if waiting_sudo:
                                waiting_sudo = False
                                last_exit = 1
                                send('\r\nsudo: no password was provided\r\n')
                                send(f'__CHIYO_END_{active_nonce}:1__\r\n')
                                active_nonce = None
                                active_sudo_prompt = None
                            chunk = chunk.replace(b'\x04', b'')
                            if not chunk:
                                continue

                        buf += chunk.decode('utf-8', errors='replace')

                        if waiting_sudo:
                            nl = buf.find('\n')
                            if nl < 0:
                                continue
                            candidate = buf[:nl].replace('\r', '')
                            buf = buf[nl + 1:]
                            if candidate == 'synthetic-sudo-password':
                                waiting_sudo = False
                                last_exit = 0
                                send(f'uid=0(root) cmd={active_sudo_cmd}\r\n')
                                send(f'__CHIYO_END_{active_nonce}:0__\r\n')
                                active_nonce = None
                                active_sudo_prompt = None
                            else:
                                send(f'Sorry, try again.\r\n{active_sudo_prompt}')
                            continue

                        if waiting_input:
                            nl = buf.find('\n')
                            if nl < 0:
                                continue
                            ans = buf[:nl].replace('\r', '')
                            buf = buf[nl + 1:]
                            waiting_input = False
                            last_exit = 0
                            send(f'answered:{ans}\r\n')
                            send(f'__CHIYO_END_{active_nonce}:0__\r\n')
                            active_nonce = None
                            continue

                        ready_match = re.search(
                            r"'__CHIYO_READY_'\s+'([0-9a-f]+)'", buf
                        )
                        if ready_match and '\n' in buf:
                            nonce = ready_match.group(1)
                            buf = ''
                            send(f'\r\n__CHIYO_READY_{nonce}__\r\n')
                            continue

                        probe_match = re.search(
                            r"__chiyo_ec=\$\?; printf '%s%s:%d__\\n' '__CHIYO_END_' '([0-9a-f]+)'",
                            buf,
                        )
                        if probe_match and not buf.lstrip().startswith('{'):
                            nonce = probe_match.group(1)
                            buf = ''
                            send(f'__CHIYO_END_{nonce}:{last_exit}__\r\n')
                            active_nonce = None
                            continue

                        if buf.strip() == 'exit':
                            channel.send_exit_status(0)
                            return

                        stripped_buf = buf.lstrip()
                        if stripped_buf.startswith('{\n') and stripped_buf.endswith('}\n'):
                            script = stripped_buf
                            buf = ''
                            start_match = re.search(
                                r"'__CHIYO_START_'\s+'([0-9a-f]+)'", script
                            )
                            if not start_match:
                                continue
                            nonce = start_match.group(1)
                            active_nonce = nonce
                            send(f'__CHIYO_START_{nonce}__\r\n')

                            sudo_match = re.search(
                                r"__chiyo_sp='__CHIYO_SUDO_''([0-9a-f]+)__'", script
                            )
                            if sudo_match:
                                sp = f'__CHIYO_SUDO_{sudo_match.group(1)}__'
                                cmd_match = re.search(
                                    r'sudo -S -p "\$__chiyo_sp" (.+)', script
                                )
                                cmd = (cmd_match.group(1) if cmd_match else '').strip()
                                active_sudo_prompt = sp
                                active_sudo_cmd = cmd
                                if cmd == 'nopasswd-id':
                                    last_exit = 0
                                    send('uid=0(root) cached=true\r\n')
                                    send(f'__CHIYO_END_{nonce}:0__\r\n')
                                    active_nonce = None
                                else:
                                    waiting_sudo = True
                                    send(sp)
                                continue

                            # Extract command line(s) between START printf and __chiyo_ec=$?
                            lines = script.splitlines()
                            body_lines = []
                            in_body = False
                            for line in lines:
                                if "'__CHIYO_START_'" in line:
                                    in_body = True
                                    continue
                                if line.strip() == '__chiyo_ec=$?':
                                    break
                                if in_body:
                                    body_lines.append(line)
                            cmd = '\n'.join(body_lines).strip()

                            if cmd == 'ask-interactive':
                                waiting_input = True
                                send('proceed?')
                                continue
                            if cmd == 'sleep 30':
                                sleeping = True
                                send('sleeping\r\n')
                                continue

                            # Simple stateful POSIX evaluation for cd/export/pwd/echo/uname
                            parts = [p.strip() for p in cmd.split('&&')]
                            out_parts = []
                            last_exit = 0
                            for part in parts:
                                if part.startswith('cd '):
                                    cwd = part[3:].strip()
                                elif part.startswith('export '):
                                    kv = part[7:].strip()
                                    if '=' in kv:
                                        k, v = kv.split('=', 1)
                                        env[k.strip()] = v.strip()
                                elif part == 'pwd':
                                    out_parts.append(cwd)
                                elif part.startswith('echo '):
                                    val = part[5:].strip()
                                    for k, v in env.items():
                                        val = val.replace(f'${k}', v)
                                    out_parts.append(val)
                                elif part.startswith('uname'):
                                    out_parts.append('KBD_INTERACTIVE_SESSION_OK')
                                else:
                                    out_parts.append(f'ran:{part}')
                            if out_parts:
                                send('\r\n'.join(out_parts) + '\r\n')
                            send(f'__CHIYO_END_{nonce}:{last_exit}__\r\n')
                            active_nonce = None
                except (EOFError, OSError, ValueError):
                    pass
                finally:
                    try:
                        channel.close()
                    except OSError:
                        pass

            target = run_pty_shell if mode == 'session-password' else run_single
            threading.Thread(target=target, daemon=True).start()
            return True

        def check_channel_exec_request(self, channel, command):
            def run():
                try:
                    channel.sendall(b'KBD_INTERACTIVE_OK\n')
                    channel.send_exit_status(0)
                except OSError:
                    pass
                finally:
                    channel.close()

            threading.Thread(target=run, daemon=True).start()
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
