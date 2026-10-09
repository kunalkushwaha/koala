#!/usr/bin/env python3
"""B01A2a: the production koala-net binary, App-Sandboxed in KoalaNet.app,
given an activation with and without broker grants.

  b01a2a_helper_probe.py KOALA_NET_IN_APP OUT_DIR

Checks: brokers plus an inherited AF_UNIX datagram FD 5 -> ready; brokers
without FD 5 -> a `closed` start failure, never a crash (FD 5 may then belong
to the Go runtime); no brokers -> ready, as before. Prints one line per case
and writes OUT_DIR/helper-probe.json."""
import ctypes
import json
import os
import socket
import sys
import time

helper, OUT = sys.argv[1], sys.argv[2]
results = []
lib = ctypes.CDLL(None)
lib.sandbox_check.restype = ctypes.c_int
lib.sandbox_check.argtypes = [ctypes.c_int, ctypes.c_char_p, ctypes.c_int]
def activation(with_brokers):
    a = {"schemaVersion":2,"policySchemaVersion":2,"vmId":"vm-a2a","runId":"run-a2a","specGeneration":1,"routeRevision":1,
         "policyDigest":"sha256:"+"3"*64,"internet":False,
         "guest":{"ipv4":"192.168.127.2","mac":"5a:94:ef:e4:0c:ee"},"gateway":{"ipv4":"192.168.127.1","mac":"5a:94:ef:e4:0c:dd"},
         "prohibitedPrefixes":[],"protectedPrefixes":["198.19.0.0/16"],"hostPrefixes":[],"grants":[],
         "dns":{"maxAnswers":4,"queryTimeoutMilliseconds":3000,"maxConcurrentLookups":4},"aliases":[],
         "quotas":{"maxFlows":8,"maxPendingDials":2},
         "descriptors":{"packet-socket":3,"network-lifecycle":4}}
    if with_brokers:
        a["brokers"] = [{"name":"anthropic","guestAddress":"198.19.0.1"}]
        a["descriptors"]["broker-channel"] = 5
    return a
def run(label, with_brokers, give_fd5):
    packet, packet_child = socket.socketpair(socket.AF_UNIX, socket.SOCK_DGRAM)
    life, life_child = socket.socketpair(socket.AF_UNIX, socket.SOCK_STREAM)
    broker, broker_child = socket.socketpair(socket.AF_UNIX, socket.SOCK_DGRAM)
    actions = [(os.POSIX_SPAWN_DUP2, packet_child.fileno(), 3), (os.POSIX_SPAWN_DUP2, life_child.fileno(), 4)]
    if give_fd5: actions.append((os.POSIX_SPAWN_DUP2, broker_child.fileno(), 5))
    errfd = os.open(os.path.join(OUT, f"helper-{label.split()[0]}-{int(give_fd5)}.stderr"), os.O_WRONLY|os.O_CREAT|os.O_TRUNC, 0o600)
    actions.append((os.POSIX_SPAWN_DUP2, errfd, 2))
    pid = os.posix_spawn(helper, [helper, "--production", "--packet-fd", "3", "--lifecycle-fd", "4"], {}, file_actions=actions)
    os.close(errfd)
    for c in (packet_child, life_child, broker_child): c.close()
    err_path = os.path.join(OUT, f"helper-{label.split()[0]}-{int(give_fd5)}.stderr")
    life.sendall((json.dumps(activation(with_brokers)) + "\n").encode())
    life.settimeout(5); data = b""
    try:
        while b"\n" not in data:
            chunk = life.recv(4096)
            if not chunk: break
            data += chunk
    except socket.timeout: pass
    sandboxed = lib.sandbox_check(pid, None, 0)
    first = data.split(b"\n")[0].decode()
    kind = json.loads(first).get("kind") if first else None
    detail = json.loads(first) if first else {}
    life.close(); time.sleep(0.5)
    done, status = os.waitpid(pid, os.WNOHANG)
    if not done:
        os.kill(pid, 15); _, status = os.waitpid(pid, 0); how = "killed after test"
    else:
        how = f"exit={os.waitstatus_to_exitcode(status)}"
    crashed = "fatal error" in open(err_path).read()
    results.append({"case": label, "sandboxed": sandboxed, "firstEvent": kind, "event": detail, "exit": how, "crashed": crashed})
    print(f"{label}: sandbox_check={sandboxed} first_event={kind} {detail.get('reason','')} {str(detail.get('error',''))[:90]} | {how} crashed={crashed}")
run("brokers + FD 5", True, True)
run("brokers, FD 5 missing", True, False)
run("no brokers (unchanged path)", False, False)
json.dump(results, open(os.path.join(OUT, "helper-probe.json"), "w"), indent=1)
