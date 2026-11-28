"""Build the final-QC laundry claim migration for the verified Enteng Uji predecessor."""
from argparse import ArgumentParser
from pathlib import Path
import sys

HERE = Path(__file__).resolve().parent
sys.path.insert(0, str(HERE.parent / "piutang-laundry"))
from guarded_business_release import render


def migration(profile):
    return render(
        profile=profile,
        prior="enteng_uji_status_penerimaan_belum_ditagih",
        name="enteng_uji_klaim_laundry_dari_qc",
        previous_source="772ce99abb4d75a84baaafdde27c2311c00153bb480c5ca3daaaac89084f3020",
        migrations=167,
        profiles=15,
        counts_delta={"columns": 2, "constraints": 2, "functions": 3, "indexes": 1,
                      "relations": 1, "triggers": 6},
        statements=(HERE / "klaim-qc.sql").read_text(encoding="utf-8"),
    )


if __name__ == "__main__":
    parser = ArgumentParser(description=__doc__)
    parser.add_argument("--profile", required=True, help="Verified Global profile of Enteng Uji")
    print(migration(parser.parse_args().profile), end="")
