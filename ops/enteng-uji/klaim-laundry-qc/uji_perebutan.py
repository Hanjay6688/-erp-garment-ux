"""Exercise the release's real PostgreSQL row locks on an empty local PG17 database."""
import os
from pathlib import Path
import subprocess
import time
from uuid import UUID

HERE = Path(__file__).resolve().parent
ARGS = ["psql", "-X", "-A", "-t", "-q", "-v", "ON_ERROR_STOP=1"]
ENV = dict(os.environ, PGHOST="127.0.0.1", PGPORT="54329", PGDATABASE="qa_enteng_qc", PGUSER="postgres")


def command(statement, *, name="qc_observer", ok=True):
    result = subprocess.run(ARGS, input=statement, capture_output=True, text=True,
                            env=dict(ENV, PGAPPNAME=name), timeout=25)
    if ok and result.returncode:
        raise RuntimeError(result.stderr)
    return result


def value(sql):
    return command(sql).stdout.strip()


def refused(statement, reason):
    result = command(statement, ok=False)
    if not result.returncode or reason not in result.stderr:
        raise AssertionError((result.returncode, result.stderr, reason))


def uid(integer):
    return "'" + str(UUID(int=integer)) + "'"


def claim(kind, quantity, case=None, receipt=True):
    return f"""insert into erp.laundry_claims
      (claim_type, vendor_id, delivery_id, receipt_line_id, opened_at, qty_claimed, status, source_qc_bs_case_id)
      values ('{kind}',{uid(1)},{uid(4)},{uid(7) if receipt else 'null'},
              '2026-11-26 11:00+00',{quantity},'OPEN',{uid(case) if case else 'null'});"""


def prepare():
    assert value("select current_database() || '/' || current_setting('server_version_num')::int / 10000;") == "qa_enteng_qc/17"
    assert value("select to_regnamespace('erp') is null;") == "t"
    command((HERE / "uji-sumber-167.sql").read_text())
    release = (HERE / "klaim-qc.sql").read_text()
    sections = release.split("do $native_patch$")
    native_claim = [piece.split("end $native_patch$;", 1)[0] for piece in sections[1:]
                    if "'erp.validate_laundry_claim_lineage()'::regprocedure" in piece]
    assert len(native_claim) == 1
    trigger = release[release.index("drop trigger trg_validate_laundry_claim_lineage"):]
    command("set search_path='';" + sections[0] + "do $native_patch$" + native_claim[0]
            + "end $native_patch$;" + trigger)
    command(f"""
      insert into erp.laundry_vendors values ({uid(1)},'Laundry contoh');
      insert into erp.production_orders values ({uid(2)},'PO-UJI');
      insert into erp.products values ({uid(3)},'SKU-UJI');
      insert into erp.laundry_deliveries values ({uid(4)},{uid(1)},{uid(2)},'KIRIM-UJI','2026-08-20','PARTIAL_RETURN');
      insert into erp.laundry_delivery_lines values ({uid(5)},{uid(4)},11);
      insert into erp.laundry_receipts values ({uid(6)},{uid(4)},'TERIMA-UJI','2026-08-21','POSTED');
      insert into erp.laundry_receipt_lines values ({uid(7)},{uid(6)},9,1);
      insert into erp.qc_inspections values ({uid(8)},{uid(2)},'QC-UJI','2026-11-26 10:00+00','POSTED');
      insert into erp.qc_inspection_items values ({uid(9)},{uid(8)},{uid(7)},{uid(3)},2);
      insert into erp.bs_cases values ({uid(10)},'BS-QC-QC-UJI-00000000',{uid(9)},{uid(2)},{uid(3)},2,'QC','LAUNDRY',{uid(1)},'OPEN');
    """)
    assert value("select count(*) from erp.laundry_qc_damage_sources_v1(null);") == "1"


def contend(commit_first):
    payload = claim("DAMAGE", 2, case=10)
    options = dict(stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True)
    with subprocess.Popen(ARGS, env=dict(ENV, PGAPPNAME="qc_first"), **options) as first:
        first.stdin.write("begin;\n" + payload + "\n\\echo first_holds\n")
        first.stdin.flush()
        if first.stdout.readline().strip() != "first_holds":
            raise AssertionError("The first claim was not staged")
        with subprocess.Popen(ARGS, env=dict(ENV, PGAPPNAME="qc_second"), **options) as second:
            second.stdin.write(payload + "\n")
            second.stdin.flush()
            waiting = False
            for _ in range(100):
                waiting = value("""select exists(select from pg_stat_activity where datname=current_database()
                  and application_name='qc_second' and wait_event_type='Lock');""") == "t"
                if waiting:
                    break
                time.sleep(0.05)
            first.stdin.write(("commit;" if commit_first else "rollback;") + "\n")
            first.stdin.flush()
            first.communicate(timeout=15)
            _, error = second.communicate(timeout=15)
            if not waiting or first.returncode != 0:
                raise AssertionError("The second connection did not wait for the first transaction")
            if commit_first:
                if not second.returncode or "Klaim melebihi BS QC" not in error:
                    raise AssertionError(error)
            elif second.returncode:
                raise AssertionError(error)
    rows = value("select count(*) || '/' || sum(qty_claimed) from erp.laundry_claims where source_qc_bs_case_id is not null and status='OPEN';")
    assert rows == "1/2", rows


if __name__ == "__main__":
    prepare()
    contend(commit_first=True)
    print("PASS dua koneksi: transaksi kedua menunggu, klaim di atas dua BS ditolak", flush=True)
    command("update erp.laundry_claims set status='REJECTED' where status='OPEN';")
    contend(commit_first=False)
    print("PASS rollback: transaksi kedua menunggu, lalu bisa mengambil dua BS", flush=True)
    command(claim("DAMAGE", 1))
    command(claim("STUCK", 1, receipt=False))
    refused(claim("DAMAGE", 1), "DAMAGE conservation failed")
    refused(claim("DAMAGE", 1, case=10), "Klaim melebihi BS QC")
    refused(claim("MISSING", 1, receipt=False), "MISSING/STUCK conservation failed")
    totals = value("""select sum(qty_claimed) filter(where source_qc_bs_case_id is not null),
        sum(qty_claimed) filter(where claim_type='DAMAGE' and source_qc_bs_case_id is null),
        sum(qty_claimed) filter(where claim_type='STUCK') from erp.laundry_claims where status='OPEN';""")
    assert totals == "2|1|1", totals
    print("PASS batas terpisah: dua BS QC, satu BS saat terima, satu potong tertahan", flush=True)
