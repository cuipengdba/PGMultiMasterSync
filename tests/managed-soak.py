"""Timed phase of network.sh --soak, after a verified outage and restart."""

import json
import os
from pathlib import Path
import shutil
import subprocess
import sys
from time import gmtime, monotonic, sleep, strftime, time


def require(condition, reason):
    if not condition:
        raise SystemExit(f"FAIL: {reason}")


def sql(node, statement):
    # Pass SQL on stdin and keep server error details out of the log.
    result = subprocess.run(
        ["psql", "-XqAtw", "-v", "ON_ERROR_STOP=1", "-d", "service=" + node],
        input=statement, text=True, capture_output=True, timeout=90, check=False)
    require(result.returncode == 0, f"database check failed on {node}")
    return result.stdout.strip()


def stamp():
    return strftime("%Y-%m-%dT%H:%M:%SZ", gmtime())


def alive(pid):
    fields = Path(f"/proc/{pid}/stat").read_text().split()
    require(fields[1] == "(bash)" and fields[2] != "Z" and int(fields[3]) == os.getppid(),
            "original managed controller exited")
    require(Path("relays/state").read_text().strip() == "pgmms-v1 active 1" and
            not Path("relays/g2").exists(), "unexpected generation")
    require(not Path("soak-worker.log").stat().st_size, "review controller diagnostics")


def next_round(stream, pid, deadline, nodes):
    while True:
        alive(pid)
        require(monotonic() < deadline, "controller report deadline")
        start = stream.tell()
        line = stream.readline()
        if line.endswith("\n"):
            break
        stream.seek(start)
        sleep(1)
    report = json.loads(line)
    pairs = [("a", "b"), ("a", "c"), ("b", "c")]
    require(len(report) == len(pairs), "missing business pair")
    delivered = set()
    for (a, b), pair in zip(pairs, report):
        require((pair["left"], pair["right"]) == ("@" + a, "@" + b) and
                pair["state"] == "ok" and pair["result"]["ok"], "unhealthy business pair")
        links = pair["result"]["links"]
        require(len(links) == 2, "missing direction")
        for (source, target), link in zip(((a, b), (b, a)), links):
            require((link["source"], link["target"]) == (nodes[source], nodes[target]),
                    "changed membership")
            if link["transactions"] != 0:
                require(link["transactions"] == 1 and link["path"] == "pgactive" and
                        link["archived"] == 1, "unexpected count, route or archive")
                delivered.add(source + target)
    return delivered


def write(node, site, step):
    key = 1000000 + step * 10 + site
    sql(node, f"""
        BEGIN;
        INSERT INTO items VALUES ({key},0,'first'), (-{key},0,'temporary');
        UPDATE items SET qty={step}, note=md5(id::text) WHERE id={key};
        DELETE FROM items WHERE id=-{key};
        COMMIT;
    """)


def verify(step, identities):
    expected = 37 + 3 * step
    reference = None
    for site, node in enumerate("abc"):
        proof = sql(node, f"""
            BEGIN ISOLATION LEVEL REPEATABLE READ READ ONLY;
            SELECT system_identifier,node_id,group_id,pgmms.transfer_digest(),generation,
                   owner_id IS NOT NULL,pg_postmaster_start_time()
              FROM pg_control_system(),pgmms.node,pgmms.mesh,pgmms.controller;
            SELECT pgmms.digest(jsonb_agg(to_jsonb(i) ORDER BY id)),
                   (SELECT pgmms.digest(jsonb_agg(to_jsonb(v) ORDER BY entity_id,row_key))
                    FROM pgmms.versions v HAVING count(*)={606+6*step}
                      AND count(*) FILTER(WHERE deleted)={1+3*step}),
                   (SELECT pgmms.digest(jsonb_agg(jsonb_build_array(origin,batch,digest) ORDER BY origin,batch))
                    FROM pgmms.packets HAVING count(*)={expected}
                      AND bool_and(state='applied' AND digest=pgmms.digest(body))
                      AND sum(jsonb_array_length(body->'events'))={609+12*step})
              FROM items i HAVING count(*)={605+3*step}
              AND count(*) FILTER (WHERE id>1000000 AND id%10 BETWEEN 1 AND 3
                  AND (id-1000000)/10 BETWEEN 1 AND {step} AND qty=(id-1000000)/10
                  AND note=md5(id::text))={3*step}
              AND count(*) FILTER (WHERE id=1 AND qty=7 AND note='edited')=1
              AND count(*) FILTER (WHERE id=44 AND qty=44 AND note='recovering')=1
              AND count(*) FILTER (WHERE id BETWEEN 97 AND 99 AND qty=1 AND note='after')=3
              AND count(*) FILTER (WHERE id/10000 IN (1,2,3) AND id%10000 BETWEEN 1 AND 200
                  AND qty=id AND note=md5(id::text))=600
              AND (SELECT count(*) FROM pgmms.outbox)={(204,201,204)[site]+4*step}
              AND (SELECT count(*) FROM pgmms.receipts)={expected}
              AND (SELECT count(*) FROM (SELECT origin FROM pgmms.packets GROUP BY origin
                       HAVING min(batch)=1 AND max(batch)=count(*)) AS contiguous)=3
              AND pgmms.receipts_match() AND pgmms.ledger_ok();
            COMMIT;
        """).splitlines()
        require(len(proof) == 2 and proof[0] == identities[site], f"incomplete proof on {node}")
        fields = proof[1].split("|")
        require(len(fields) == 3 and all(len(field) == 64 for field in fields), "incomplete digests")
        require(reference is None or reference == proof[1], "divergent state")
        reference = proof[1]
    require(sum(1 for _ in Path("vault").glob("*.pgmms")) == expected, "archive count")
    return reference


def monitor(pid, seconds, interval):
    identities = Path("before").read_text().splitlines()
    nodes = {name: row.split("|")[1] for name, row in zip("abc", identities)}
    require(len(set(nodes.values())) == 3, "invalid identities")
    with open("soak.jsonl", encoding="utf8") as stream:
        require(not next_round(stream, pid, monotonic() + 300, nodes), "non-idle restart")
        verify(0, identities)
        start = monotonic()
        previous = time()
        print(f"started={stamp()} seconds={seconds} interval={interval} generation=1")
        step = 0
        while True:
            now = monotonic()
            wall = time()
            require(0 <= wall - previous <= interval + 120, "sample gap or clock regression")
            previous = wall
            alive(pid)
            free = shutil.disk_usage(".").free
            require(free >= 1024**3, "less than 1 GiB free on the lab controller")
            step += 1
            deadline = now + 120
            for site, node in enumerate("abc", 1):
                write(node, site, step)
            seen = set()
            while True:
                current = next_round(stream, pid, deadline, nodes)
                require(not current.intersection(seen), "duplicate delivery")
                if not current and len(seen) == 6:
                    break
                seen.update(current)
            elapsed = monotonic() - now
            proof = verify(step, identities)
            alive(pid)
            require(monotonic() - now <= interval + 120, "verification deadline")
            duration = monotonic() - start
            print(f"utc={stamp()} sample={step} elapsed={duration:.1f} idle_s={elapsed:.1f} "
                  f"free_mib={free//2**20} rows={605+3*step} packets={37+3*step} "
                  f"tombstones={1+3*step} digests={proof}")
            if duration >= seconds:
                break
            sleep(max(0, interval - (monotonic() - now)))
    print(f"PASS: duration={duration:.1f}s samples={step} deliveries={6*step}")


if __name__ == "__main__":
    seconds = int(os.environ.get("SOAK_SECONDS", "259200"))
    interval = int(os.environ.get("SOAK_INTERVAL", "120"))
    require(seconds > 0 and 30 <= interval <= 300, "invalid duration or interval")
    require(len(sys.argv) == 2, "use tests/network.sh --soak")
    if sys.argv[1] != "--preflight":
        monitor(int(sys.argv[1]), seconds, interval)
